import AppKit
import CoreGraphics
import Foundation

/// Content read from the pasteboard that can be turned into a pin.
public enum ClipboardPinPayload: Sendable {
    case image(CGImage, scale: CGFloat)
    case color(CCXColorSample)
    case text(String)
}

/// Lightweight badge classification for the menu bar popover without decoding clipboard images.
public enum ClipboardPinBadge: Equatable, Sendable {
    case image
    case color(CCXColorSample)
    case text
    case empty

    public var displayText: String {
        switch self {
        case .image: CCXL10n.text("Image", zh: "图片")
        case let .color(sample): sample.hexString
        case .text: CCXL10n.text("Text", zh: "文本")
        case .empty: CCXL10n.text("Empty", zh: "空")
        }
    }
}

public enum SnipHistoryRetention: String, CaseIterable, Codable, Sendable {
    case keep20
    case clearAfter24Hours
    case clearOnQuit
    case disabled

    public var localizedTitle: String {
        switch self {
        case .keep20:
            CCXL10n.text("Keep Last 20", zh: "保留最近 20 条")
        case .clearAfter24Hours:
            CCXL10n.text("Clear After 24h", zh: "24 小时后清理")
        case .clearOnQuit:
            CCXL10n.text("Clear on Quit", zh: "退出时清理")
        case .disabled:
            CCXL10n.text("Don't Save", zh: "不保存记录")
        }
    }
}

private final class LazyHistoryImageStorage: Sendable {
    let inMemoryImage: CGImage?
    let backingFileURL: URL?
    let fallbackThumbnail: CGImage

    init(inMemoryImage: CGImage?, backingFileURL: URL?, fallbackThumbnail: CGImage) {
        self.inMemoryImage = inMemoryImage
        self.backingFileURL = backingFileURL
        self.fallbackThumbnail = fallbackThumbnail
    }

    func resolveImage() -> CGImage {
        if let inMemoryImage {
            return inMemoryImage
        }
        if let backingFileURL,
           let data = SnipHistoryDiskStore.readPrivateRegularFile(at: backingFileURL, maxBytes: ClipboardStore.maxDecodeFileBytes),
           let (decoded, _) = ClipboardStore.decode(data)
        {
            return decoded
        }
        return fallbackThumbnail
    }
}

/// One captured snip kept in the recent history (disk-backed lazily, or strictly in-memory under `.clearOnQuit`).
public struct SnipHistoryEntry: Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// Pre-downsampled thumbnail (max 160px on longest side) for fast popover rendering.
    public let thumbnail: CGImage
    /// Visual fingerprint used to deduplicate clipboard copies and on-screen pins.
    public let fingerprint: ImageFingerprint
    /// Pixels per point of `image`.
    public let scale: CGFloat
    /// Captured area in AppKit global screen coordinates (points).
    public let screenRect: CGRect

    private let imageStorage: LazyHistoryImageStorage

    /// Full-resolution image, loaded lazily from the private disk cache when backed on disk.
    public var image: CGImage {
        imageStorage.resolveImage()
    }

    /// Returns `true` when the full-resolution `CGImage` is already resident in RAM (not disk-backed).
    public var hasInMemoryFullImage: Bool {
        imageStorage.inMemoryImage != nil
    }

    /// Exposed for testing lazy startup loading without decoding disk-backed full PNGs.
    public var hasInMemoryFullImageForTesting: Bool {
        hasInMemoryFullImage
    }

    /// Private disk backing URL when this entry has been compacted onto disk.
    internal var backingFileURL: URL? {
        imageStorage.backingFileURL
    }

    var estimatedMemoryBytes: Int {
        if let inMemory = imageStorage.inMemoryImage {
            return ClipboardStore.estimatedMemoryBytes(for: inMemory)
        }
        // Disk-backed entry: only thumbnail (~160px) + fingerprint (~9 KB) stay resident.
        return ClipboardStore.estimatedDiskBackedMemoryBytes(thumbnail: thumbnail)
    }

    public var pinIdentity: PinContentIdentity {
        .image(fingerprint, historyEntryID: id)
    }

    public init(id: UUID = UUID(), timestamp: Date = Date(), image: CGImage, scale: CGFloat, screenRect: CGRect) {
        let thumb = Self.makeThumbnail(from: image, maxPixelDimension: 160)
        self.id = id
        self.timestamp = timestamp
        self.pixelWidth = image.width
        self.pixelHeight = image.height
        self.thumbnail = thumb
        self.fingerprint = ImageFingerprint(image: image)
        self.scale = scale
        self.screenRect = screenRect
        self.imageStorage = LazyHistoryImageStorage(
            inMemoryImage: image,
            backingFileURL: nil,
            fallbackThumbnail: thumb
        )
    }

    internal init(
        id: UUID,
        timestamp: Date,
        pixelWidth: Int,
        pixelHeight: Int,
        thumbnail: CGImage,
        fingerprint: ImageFingerprint,
        scale: CGFloat,
        screenRect: CGRect,
        backingFileURL: URL?,
        inMemoryImage: CGImage?
    ) {
        self.id = id
        self.timestamp = timestamp
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.thumbnail = thumbnail
        self.fingerprint = fingerprint
        self.scale = scale
        self.screenRect = screenRect
        self.imageStorage = LazyHistoryImageStorage(
            inMemoryImage: inMemoryImage,
            backingFileURL: backingFileURL,
            fallbackThumbnail: thumbnail
        )
    }

    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    static func makeThumbnail(from image: CGImage, maxPixelDimension: CGFloat) -> CGImage {
        // For ultra-tall scrolling captures, crop the top portion so thumbnails show crisp header content.
        let sourceImage: CGImage
        let wasCropped: Bool
        if CGFloat(image.height) > CGFloat(image.width) * 2.5, image.width > 0 {
            let cropHeight = min(image.height, image.width * 2)
            if let cropped = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: cropHeight)) {
                sourceImage = cropped
                wasCropped = true
            } else {
                sourceImage = image
                wasCropped = false
            }
        } else {
            sourceImage = image
            wasCropped = false
        }
        let width = CGFloat(sourceImage.width)
        let height = CGFloat(sourceImage.height)
        let longest = max(width, height)
        guard width > 0, height > 0 else {
            return sourceImage
        }
        // Always render cropped slices into a fresh CGContext even when the cropped slice already
        // fits within maxPixelDimension (e.g. narrow-tall captures with width <= 80 and aspect > 2.5)
        // so the thumbnail never retains the full tall source image's CGDataProvider.
        guard wasCropped || longest > maxPixelDimension else {
            return sourceImage
        }
        let scale = longest > maxPixelDimension ? (maxPixelDimension / longest) : 1
        let targetWidth = max(1, Int((width * scale).rounded()))
        let targetHeight = max(1, Int((height * scale).rounded()))
        guard let colorSpace = sRGBColorSpace,
              let context = CGContext(
                  data: nil,
                  width: targetWidth,
                  height: targetHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return sourceImage
        }
        context.interpolationQuality = .medium
        context.draw(sourceImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return context.makeImage() ?? sourceImage
    }
}

public enum ClipboardStoreError: Error, Equatable, LocalizedError {
    case encodingFailed
    case writeFailed

    public var errorDescription: String? {
        switch self {
        case .encodingFailed:
            CCXL10n.text("Could not encode the image as PNG.", zh: "无法将图片编码为 PNG。")
        case .writeFailed:
            CCXL10n.text("Could not write the PNG file to disk.", zh: "无法将 PNG 文件写入磁盘。")
        }
    }
}

/// Pasteboard abstraction used by `ClipboardStore` (defaults to `NSPasteboard.general`;
/// tests can supply `InMemoryClipboardPasteboard` when the pasteboard daemon is unavailable).
@MainActor
public protocol ClipboardPasteboard: AnyObject {
    var changeCount: Int { get }
    func clearContents()
    func writeData(_ items: [(NSPasteboard.PasteboardType, Data)])
    func writeLazyImage(png: Data, tiffProvider: @escaping @Sendable () -> Data?)
    func writeLazyImage(png: Data, concealed: Bool, tiffProvider: @escaping @Sendable () -> Data?)
    func writeString(_ string: String)
    func writeString(_ string: String, concealed: Bool)
    func writeFileURLs(_ urls: [URL])
    func writeFileURLs(_ urls: [URL], concealed: Bool)
    func hasImageData() -> Bool
    func hasAnyContent() -> Bool
    func hasConcealedOrTransientContent() -> Bool
    func peekTextBadge() -> ClipboardPinBadge
    func data(forType type: NSPasteboard.PasteboardType) -> Data?
    func string() -> String?
    func readImageFileURLs() -> [URL]
}

public extension ClipboardPasteboard {
    func writeLazyImage(png: Data, tiffProvider: @escaping @Sendable () -> Data?) {
        var items: [(NSPasteboard.PasteboardType, Data)] = [(.png, png)]
        if let tiff = tiffProvider() {
            items.append((.tiff, tiff))
        }
        writeData(items)
    }

    func writeLazyImage(png: Data, concealed: Bool, tiffProvider: @escaping @Sendable () -> Data?) {
        if !concealed {
            writeLazyImage(png: png, tiffProvider: tiffProvider)
            return
        }
        var items: [(NSPasteboard.PasteboardType, Data)] = [(.png, png)]
        for marker in ClipboardStore.concealmentPasteboardTypes {
            items.append((marker, Data()))
        }
        if let tiff = tiffProvider() {
            items.append((.tiff, tiff))
        }
        writeData(items)
    }

    func writeString(_ string: String, concealed: Bool) {
        writeString(string)
    }

    func writeFileURLs(_ urls: [URL]) {}

    func writeFileURLs(_ urls: [URL], concealed: Bool) {
        writeFileURLs(urls)
    }

    func hasAnyContent() -> Bool {
        if hasImageData() || !readImageFileURLs().isEmpty { return true }
        if let text = string(), !text.allSatisfy(\.isWhitespace) { return true }
        return false
    }

    func hasConcealedOrTransientContent() -> Bool {
        for marker in ClipboardStore.concealmentPasteboardTypes {
            if data(forType: marker) != nil {
                return true
            }
        }
        return false
    }

    func peekTextBadge() -> ClipboardPinBadge {
        guard let string = string() else { return .empty }
        return ClipboardStore.classifyTextBadge(from: string)
    }
}
