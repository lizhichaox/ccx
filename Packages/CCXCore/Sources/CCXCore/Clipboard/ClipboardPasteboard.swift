import AppKit
import Foundation
import UniformTypeIdentifiers

final class LazyTIFFDataProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var provider: (@Sendable () -> Data?)?
    private var isInvalidated = false

    init(_ provider: @escaping @Sendable () -> Data?) {
        self.provider = provider
    }

    func invalidate() {
        lock.lock()
        isInvalidated = true
        provider = nil
        lock.unlock()
    }

    var invalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isInvalidated
    }

    func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        guard type == .tiff else { return }
        lock.lock()
        let fn = isInvalidated ? nil : provider
        lock.unlock()

        guard let data = fn?() else { return }

        lock.lock()
        let stillValid = !isInvalidated
        lock.unlock()
        guard stillValid else { return }
        // AppKit's pasteboard server retains the data once set; avoid keeping a duplicate
        // multi-MB TIFF buffer cached indefinitely in CCX's process memory.
        item.setData(data, forType: .tiff)
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        invalidate()
    }
}

@MainActor
internal final class SystemClipboardPasteboard: ClipboardPasteboard {
    private let pasteboard: NSPasteboard
    private var activeDataProvider: LazyTIFFDataProvider?

    init(_ pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int { pasteboard.changeCount }

    private func releaseActiveProvider() {
        activeDataProvider?.invalidate()
        activeDataProvider = nil
    }

    internal static func applyConcealmentMarkers(to item: NSPasteboardItem) {
        for marker in ClipboardStore.concealmentPasteboardTypes {
            item.setData(Data(), forType: marker)
        }
    }

    internal static func makeLazyImagePasteboardItem(
        png: Data,
        concealed: Bool,
        provider: LazyTIFFDataProvider
    ) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        if concealed {
            applyConcealmentMarkers(to: item)
        }
        item.setDataProvider(provider, forTypes: [.tiff])
        return item
    }

    internal static func makeStringPasteboardItem(_ string: String, concealed: Bool) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(string, forType: .string)
        if concealed {
            applyConcealmentMarkers(to: item)
        }
        return item
    }

    internal static func makeFileURLPasteboardItems(_ urls: [URL], concealed: Bool) -> [NSPasteboardItem] {
        urls.map { url in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            if concealed {
                applyConcealmentMarkers(to: item)
            }
            return item
        }
    }

    func clearContents() {
        releaseActiveProvider()
        pasteboard.clearContents()
    }

    func writeData(_ items: [(NSPasteboard.PasteboardType, Data)]) {
        releaseActiveProvider()
        let item = NSPasteboardItem()
        for (type, data) in items {
            item.setData(data, forType: type)
        }
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
    }

    func writeLazyImage(png: Data, tiffProvider: @escaping @Sendable () -> Data?) {
        writeLazyImage(png: png, concealed: false, tiffProvider: tiffProvider)
    }

    func writeLazyImage(png: Data, concealed: Bool, tiffProvider: @escaping @Sendable () -> Data?) {
        releaseActiveProvider()
        let provider = LazyTIFFDataProvider(tiffProvider)
        activeDataProvider = provider
        let item = Self.makeLazyImagePasteboardItem(png: png, concealed: concealed, provider: provider)
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
    }

    func writeString(_ string: String) {
        writeString(string, concealed: false)
    }

    func writeString(_ string: String, concealed: Bool) {
        releaseActiveProvider()
        pasteboard.clearContents()
        if concealed {
            let item = Self.makeStringPasteboardItem(string, concealed: true)
            pasteboard.writeObjects([item])
        } else {
            pasteboard.setString(string, forType: .string)
        }
    }

    func writeFileURLs(_ urls: [URL]) {
        writeFileURLs(urls, concealed: false)
    }

    func writeFileURLs(_ urls: [URL], concealed: Bool) {
        releaseActiveProvider()
        pasteboard.clearContents()
        guard concealed, !urls.isEmpty else {
            pasteboard.writeObjects(urls.map { $0 as NSURL })
            return
        }
        let items = Self.makeFileURLPasteboardItems(urls, concealed: true)
        pasteboard.writeObjects(items)
    }

    func hasImageData() -> Bool {
        pasteboard.availableType(from: [.png, .tiff]) != nil
    }

    func hasAnyContent() -> Bool {
        !(pasteboard.types?.isEmpty ?? true)
    }

    func data(forType type: NSPasteboard.PasteboardType) -> Data? {
        pasteboard.data(forType: type)
    }

    func string() -> String? {
        pasteboard.string(forType: .string)
    }

    func readImageFileURLs() -> [URL] {
        guard pasteboard.availableType(from: [.fileURL]) != nil else { return [] }
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]
        return pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }
}

/// In-memory `ClipboardPasteboard` implementation for deterministic, isolated tests.
@MainActor
public final class InMemoryClipboardPasteboard: ClipboardPasteboard {
    public private(set) var changeCount: Int = 0
    private var dataByType: [NSPasteboard.PasteboardType: Data] = [:]
    private var text: String?
    private var storedImageFileURLs: [URL] = []
    private var storedAllFileURLs: [URL] = []
    /// Per-item type/data snapshots for verifying multi-item concealment in unit tests.
    internal private(set) var writtenItemsForTesting: [[NSPasteboard.PasteboardType: Data]] = []

    public var imageFileURLs: [URL] {
        get { storedImageFileURLs }
        set {
            storedImageFileURLs = newValue
            storedAllFileURLs = newValue
            writtenItemsForTesting = newValue.map { url in
                [.fileURL: Data(url.absoluteString.utf8)]
            }
            changeCount += 1
        }
    }

    public init() {}

    public func clearContents() {
        dataByType.removeAll()
        text = nil
        storedImageFileURLs = []
        storedAllFileURLs = []
        writtenItemsForTesting = []
        changeCount += 1
    }

    public func writeData(_ items: [(NSPasteboard.PasteboardType, Data)]) {
        dataByType.removeAll()
        text = nil
        storedImageFileURLs = []
        storedAllFileURLs = []
        var itemMap: [NSPasteboard.PasteboardType: Data] = [:]
        for (type, data) in items {
            dataByType[type] = data
            itemMap[type] = data
        }
        writtenItemsForTesting = itemMap.isEmpty ? [] : [itemMap]
        changeCount += 1
    }

    public func writeString(_ string: String) {
        writeString(string, concealed: false)
    }

    public func writeString(_ string: String, concealed: Bool) {
        dataByType.removeAll()
        storedImageFileURLs = []
        storedAllFileURLs = []
        text = string
        var itemMap: [NSPasteboard.PasteboardType: Data] = [.string: Data(string.utf8)]
        if concealed {
            for marker in ClipboardStore.concealmentPasteboardTypes {
                dataByType[marker] = Data()
                itemMap[marker] = Data()
            }
        }
        writtenItemsForTesting = [itemMap]
        changeCount += 1
    }

    public func writeFileURLs(_ urls: [URL]) {
        writeFileURLs(urls, concealed: false)
    }

    public func writeFileURLs(_ urls: [URL], concealed: Bool) {
        dataByType.removeAll()
        text = nil
        storedAllFileURLs = urls
        storedImageFileURLs = urls.filter(Self.isImageFileURL)
        if concealed && !urls.isEmpty {
            for marker in ClipboardStore.concealmentPasteboardTypes {
                dataByType[marker] = Data()
            }
        }
        writtenItemsForTesting = urls.map { url in
            var itemMap: [NSPasteboard.PasteboardType: Data] = [
                .fileURL: Data(url.absoluteString.utf8),
            ]
            if concealed {
                for marker in ClipboardStore.concealmentPasteboardTypes {
                    itemMap[marker] = Data()
                }
            }
            return itemMap
        }
        changeCount += 1
    }

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "tiff", "tif", "gif", "heic", "heif", "webp", "bmp", "ico",
    ]

    private static func isImageFileURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext.isEmpty { return true }
        if imageExtensions.contains(ext) { return true }
        if let utType = UTType(filenameExtension: ext), !utType.isDynamic {
            return utType.conforms(to: .image)
        }
        return false
    }

    public func hasImageData() -> Bool {
        dataByType[.png] != nil || dataByType[.tiff] != nil
    }

    public func hasAnyContent() -> Bool {
        hasImageData()
            || !storedAllFileURLs.isEmpty
            || !(text?.allSatisfy(\.isWhitespace) ?? true)
    }

    public func data(forType type: NSPasteboard.PasteboardType) -> Data? {
        dataByType[type]
    }

    public func string() -> String? {
        text
    }

    public func readImageFileURLs() -> [URL] {
        storedImageFileURLs
    }
}

// MARK: - ClipboardStore Pasteboard Read, Write & Concealment

extension ClipboardStore {
    /// Empties the pasteboard and invalidates any cached badge, identity, or lazy TIFF provider.
    public func clearClipboard() {
        cachedBadge = nil
        cachedCopiedImageIdentity = nil
        lastOwnedPasteboardChangeCount = nil
        pasteboard.clearContents()
    }

    /// Clears both the in-memory recent snip history and the system pasteboard.
    public func clearHistoryAndClipboard() {
        clearHistory()
        clearClipboard()
    }

    /// Clears recent snip history and clears the system pasteboard only if its current contents
    /// were written by CCX (`pasteboard.changeCount == lastOwnedPasteboardChangeCount`).
    public func clearHistoryAndOwnedClipboard() {
        clearHistory()
        if ownsCurrentPasteboardContent {
            clearClipboard()
        }
    }

    /// Copies a history entry directly from its persisted PNG bytes without decoding or
    /// re-encoding on the main actor when a valid backing file exists; falls back to `copyImage`.
    public func copyHistoryEntry(_ entry: SnipHistoryEntry) {
        let currentEntry = history.first(where: { $0.id == entry.id }) ?? entry
        if let backingFileURL = currentEntry.backingFileURL ?? entry.backingFileURL,
           let png = SnipHistoryDiskStore.readPrivateRegularFile(at: backingFileURL, maxBytes: Self.maxDecodeFileBytes),
           png.count >= Self.pngSignature.count,
           png.starts(with: Self.pngSignature)
        {
            let scale = currentEntry.scale
            cachedBadge = nil
            pasteboard.writeLazyImage(png: png, concealed: concealFromClipboardManagers) {
                Self.convertImageDataToTIFF(png, scale: scale)
            }
            let changeCount = pasteboard.changeCount
            lastOwnedPasteboardChangeCount = changeCount
            cachedCopiedImageIdentity = (
                changeCount,
                .image(currentEntry.fingerprint, historyEntryID: currentEntry.id)
            )
            return
        }
        copyImage(currentEntry.image, scale: currentEntry.scale, historyEntryID: currentEntry.id)
    }

    internal nonisolated static func fallbackTIFFPasteboardItems(
        tiff: Data,
        concealed: Bool
    ) -> [(NSPasteboard.PasteboardType, Data)] {
        var items: [(NSPasteboard.PasteboardType, Data)] = [(.tiff, tiff)]
        if concealed {
            for marker in concealmentPasteboardTypes {
                items.append((marker, Data()))
            }
        }
        return items
    }

    /// Writes PNG immediately and registers a lazy LZW-compressed TIFF provider (only
    /// encoded if a receiving app explicitly requests TIFF).
    public func copyImage(_ image: CGImage, scale: CGFloat, historyEntryID: UUID? = nil) {
        let fingerprint = historyEntryID
            .flatMap { id in history.first(where: { $0.id == id })?.fingerprint }
            ?? ImageFingerprint(image: image)
        if let png = Self.encode(image, type: .png, scale: scale) {
            cachedBadge = nil
            // Capture the already-encoded PNG bytes rather than the uncompressed CGImage
            // so CCX releases the full bitmap immediately while idle.
            pasteboard.writeLazyImage(png: png, concealed: concealFromClipboardManagers) {
                Self.convertImageDataToTIFF(png, scale: scale)
            }
        } else if let tiff = Self.encode(image, type: .tiff, scale: scale) {
            cachedBadge = nil
            pasteboard.writeData(Self.fallbackTIFFPasteboardItems(tiff: tiff, concealed: concealFromClipboardManagers))
        } else {
            // Do not wipe the user's existing clipboard if image encoding fails.
            return
        }
        let changeCount = pasteboard.changeCount
        lastOwnedPasteboardChangeCount = changeCount
        cachedCopiedImageIdentity = (
            changeCount,
            .image(fingerprint, historyEntryID: historyEntryID)
        )
    }

    public func copyText(_ text: String) {
        cachedBadge = nil
        cachedCopiedImageIdentity = nil
        pasteboard.writeString(text, concealed: concealFromClipboardManagers)
        lastOwnedPasteboardChangeCount = pasteboard.changeCount
    }

    public func copyFileURL(_ url: URL) {
        cachedBadge = nil
        cachedCopiedImageIdentity = nil
        pasteboard.writeFileURLs([url], concealed: concealFromClipboardManagers)
        lastOwnedPasteboardChangeCount = pasteboard.changeCount
    }

    /// Zero-decode clipboard identity lookup when the current pasteboard item is text, HEX color,
    /// or a previously fingerprinted image at the same `changeCount`.
    public func cachedClipboardIdentityIfKnown() -> PinContentIdentity? {
        let changeCount = pasteboard.changeCount
        if let cached = cachedCopiedImageIdentity, cached.changeCount == changeCount {
            return cached.identity
        }
        switch peekPinBadge() {
        case .image, .empty:
            return nil
        case let .color(sample):
            return .color(sample)
        case .text:
            guard let string = pasteboard.string(),
                  let trimmed = Self.trimmedPinText(from: string)
            else {
                return nil
            }
            return .text(trimmed)
        }
    }

    /// Computes or reuses the `PinContentIdentity` for a decoded `ClipboardPinPayload`.
    public func identity(for payload: ClipboardPinPayload) -> PinContentIdentity {
        let changeCount = pasteboard.changeCount
        switch payload {
        case let .image(image, _):
            if let cached = cachedCopiedImageIdentity, cached.changeCount == changeCount {
                return cached.identity
            }
            return .image(ImageFingerprint(image: image))
        case let .color(sample):
            return .color(sample)
        case let .text(string):
            return .text(string)
        }
    }

    /// Reads the pasteboard payload along with its cached or freshly computed identity.
    public func readPinPayloadWithIdentity() -> (payload: ClipboardPinPayload, identity: PinContentIdentity)? {
        let changeCount = pasteboard.changeCount
        guard let payload = readPinPayload() else { return nil }
        let resolved = identity(for: payload)
        if case .image = resolved {
            cachedCopiedImageIdentity = (changeCount, resolved)
        }
        return (payload, resolved)
    }

    /// Classifies the current pasteboard content without decoding full bitmap image payloads,
    /// caching the result against `pasteboard.changeCount`.
    public func peekPinBadge() -> ClipboardPinBadge {
        let changeCount = pasteboard.changeCount
        if let cached = cachedBadge, cached.changeCount == changeCount {
            return cached.badge
        }
        let badge: ClipboardPinBadge
        if pasteboard.hasImageData() || !pasteboard.readImageFileURLs().isEmpty {
            badge = .image
        } else if let string = pasteboard.string() {
            if let color = CCXColorSample.parseHex(string) {
                badge = .color(color)
            } else if !string.allSatisfy(\.isWhitespace) {
                badge = .text
            } else {
                badge = .empty
            }
        } else {
            badge = .empty
        }
        cachedBadge = (changeCount, badge)
        return badge
    }

    /// Reads the pasteboard in priority order: bitmap image (PNG/TIFF data or an image
    /// file URL), then a HEX color string, then trimmed non-empty text.
    public func readPinPayload() -> ClipboardPinPayload? {
        if let (image, scale) = readImage() {
            return .image(image, scale: scale)
        }
        guard let string = pasteboard.string() else { return nil }
        if let color = CCXColorSample.parseHex(string) {
            return .color(color)
        }
        guard let trimmed = Self.trimmedPinText(from: string) else { return nil }
        return .text(trimmed)
    }

    private func readImage() -> (CGImage, CGFloat)? {
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pasteboard.data(forType: type), let decoded = Self.decode(data) {
                return decoded
            }
        }
        for url in pasteboard.readImageFileURLs() {
            if let decoded = Self.decodeImageFile(at: url) {
                return decoded
            }
        }
        return nil
    }
}
