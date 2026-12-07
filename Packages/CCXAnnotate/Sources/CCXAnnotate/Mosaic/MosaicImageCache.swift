import CoreGraphics
import CoreImage
import Metal

/// Filtered backing surface (either an active-selection ROI crop or the full image)
/// anchored in full-image top-left pixel coordinates.
public struct MosaicFilteredSurface: Sendable {
    public let image: CGImage
    /// Origin of `image` inside the full `baseImage` in top-left `CGImage` pixel coordinates.
    public let pixelOrigin: CGPoint
    /// Full uncropped pixel dimensions of `baseImage`.
    public let fullImageSize: CGSize

    public init(image: CGImage, pixelOrigin: CGPoint, fullImageSize: CGSize) {
        self.image = image
        self.pixelOrigin = pixelOrigin
        self.fullImageSize = fullImageSize
    }
}

/// Lazy cache of full-display or active-ROI pixelated / blurred variants of the frozen screenshot.
///
/// Restricting filtering to an active selection ROI cuts retina CPU/GPU memory & latency by ~10x
/// while remaining pixel-aligned with full-image output.
@MainActor
public final class MosaicImageCache {
    private struct CacheKey: Hashable {
        let mode: MosaicMode
        let pixelStrength: Int
    }

    public static let defaultMaxCachedBytes = 192 * 1024 * 1024
    internal static let maxFullImageCachedVariants = 4
    internal static let maxROICachedVariants = 16
    internal static let maxPixelCount = 120_000_000
    internal static let maxBaseRGBACacheBytes = 96 * 1024 * 1024
    private static let maxBackingScale: CGFloat = 16
    internal static let maxBlurRadiusPixels: CGFloat = 256
    private static let roiFullCoverageThreshold: CGFloat = 0.75
    private static let rgbaBitmapInfo: UInt32 =
        CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

    internal static let frostedVeilColor = CIColor(red: 0.557, green: 0.600, blue: 0.659, alpha: 0.08)

    private static var didInitializeSharedCIContext = false
    private static var sharedCIContextStorage: CIContext?
    internal static var hasInitializedSharedCIContextForTesting: Bool { didInitializeSharedCIContext }
    internal static var sharedGPUCacheClearCountForTesting = 0

    internal static var sharedCIContext: CIContext? {
        if didInitializeSharedCIContext {
            return sharedCIContextStorage
        }
        didInitializeSharedCIContext = true
        // Prefer Metal GPU context; CPU fallbacks handle headless sandboxes where CIContext returns nil.
        let created: CIContext?
        if let device = MTLCreateSystemDefaultDevice() {
            created = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        } else {
            created = CIContext(options: [.cacheIntermediates: false])
        }
        sharedCIContextStorage = created
        return created
    }

    internal static func resetSharedCIContextForTesting() -> (didInit: Bool, context: CIContext?, clearCount: Int) {
        let previous = (didInitializeSharedCIContext, sharedCIContextStorage, sharedGPUCacheClearCountForTesting)
        didInitializeSharedCIContext = false
        sharedCIContextStorage = nil
        sharedGPUCacheClearCountForTesting = 0
        return previous
    }

    internal static func restoreSharedCIContextForTesting(_ snapshot: (didInit: Bool, context: CIContext?, clearCount: Int)) {
        didInitializeSharedCIContext = snapshot.didInit
        sharedCIContextStorage = snapshot.context
        sharedGPUCacheClearCountForTesting = snapshot.clearCount
    }

    /// Flushes CoreImage/Metal intermediate GPU caches if the shared `CIContext` was already created.
    /// Never initializes Metal or CoreImage lazily when no GPU blur has been rendered yet.
    public static func clearSharedGPUCaches() {
        guard didInitializeSharedCIContext else { return }
        sharedGPUCacheClearCountForTesting += 1
        sharedCIContextStorage?.clearCaches()
    }

    public let baseImage: CGImage
    public let knownOpaque: Bool
    private let maxCachedBytes: Int
    private var ciSourceStorage: CIImage?
    internal lazy var rgbColorSpace: CGColorSpace = Self.resolvedRGBColorSpace(for: baseImage)
    private var cachedBaseRGBA: [UInt8]?
    internal var cachedHasTransparency: Bool?
    internal private(set) var baseRasterizationCount = 0
    internal var cachedVariantCount: Int { cache.count + roiCache.count }
    internal var fullImageCachedVariantCount: Int { cache.count }
    internal var roiCachedVariantCount: Int { roiCache.count }
    internal var cachedByteCount: Int { totalCachedBytes + totalROICachedBytes }
    internal var residentByteCount: Int { totalCachedBytes + totalROICachedBytes + (cachedBaseRGBA?.count ?? 0) }
    internal var hasCachedBaseRGBAForTesting: Bool { cachedBaseRGBA != nil }
    private var cache: [CacheKey: CGImage] = [:]
    private var variantBytes: [CacheKey: Int] = [:]
    private var totalCachedBytes = 0
    private var accessOrder: [CacheKey] = []

    private var activeROIRect: CGRect?
    private var roiCache: [CacheKey: MosaicFilteredSurface] = [:]
    private var roiVariantBytes: [CacheKey: Int] = [:]
    private var totalROICachedBytes = 0
    private var roiAccessOrder: [CacheKey] = []

    public init(
        baseImage: CGImage,
        maxCachedBytes: Int = MosaicImageCache.defaultMaxCachedBytes,
        knownOpaque: Bool = false
    ) {
        self.baseImage = baseImage
        self.maxCachedBytes = max(1, maxCachedBytes)
        self.knownOpaque = knownOpaque
        if knownOpaque {
            self.cachedHasTransparency = false
        }
    }

    internal func ensureCISource() -> CIImage {
        if let existing = ciSourceStorage {
            return existing
        }
        let created = CIImage(cgImage: baseImage)
        ciSourceStorage = created
        return created
    }

    /// Releases all cached filtered variants and the rasterized RGBA scratch buffer for this instance.
    /// Leaves the process-wide `sharedCIContext` intact (already configured with `.cacheIntermediates: false`)
    /// so closing one pin or overlay never flushes Metal caches for other active sessions.
    public func clear() {
        clearFullImageCache()
        clearROICache()
        activeROIRect = nil
        cachedBaseRGBA = nil
        ciSourceStorage = nil
    }

    private func clearFullImageCache() {
        cache.removeAll()
        variantBytes.removeAll()
        accessOrder.removeAll()
        totalCachedBytes = 0
    }

    private func clearROICache() {
        roiCache.removeAll()
        roiVariantBytes.removeAll()
        roiAccessOrder.removeAll()
        totalROICachedBytes = 0
    }

    /// Restricts future `filteredSurface` lookups to an expanded bounding region around `localRect`
    /// (in bottom-left AppKit coordinates inside `screenSize`), dropping memory use for small snips.
    /// Keeps any already-cached ROI if it still encloses the selection with safety padding.
    public func setActiveRegion(localRect: CGRect?, screenSize: CGSize) {
        let fullW = baseImage.width
        let fullH = baseImage.height
        guard fullW > 0, fullH > 0,
              let localRect,
              !localRect.isNull, !localRect.isInfinite,
              localRect.origin.x.isFinite, localRect.origin.y.isFinite,
              localRect.width.isFinite, localRect.height.isFinite,
              screenSize.width.isFinite, screenSize.height.isFinite,
              screenSize.width > 0, screenSize.height > 0
        else {
            if activeROIRect != nil {
                activeROIRect = nil
                clearROICache()
            }
            return
        }

        let scaleX = CGFloat(fullW) / screenSize.width
        let scaleY = CGFloat(fullH) / screenSize.height
        guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0 else { return }

        let standardized = localRect.standardized
        let fullBounds = CGRect(x: 0, y: 0, width: fullW, height: fullH)
        let unpadded = CGRect(
            x: floor(standardized.minX * scaleX),
            y: floor((screenSize.height - standardized.maxY) * scaleY),
            width: ceil(standardized.maxX * scaleX) - floor(standardized.minX * scaleX),
            height: ceil((screenSize.height - standardized.minY) * scaleY) - floor((screenSize.height - standardized.maxY) * scaleY)
        ).intersection(fullBounds).integral

        guard !unpadded.isNull, unpadded.width >= 1, unpadded.height >= 1 else {
            if activeROIRect != nil {
                activeROIRect = nil
                clearROICache()
            }
            return
        }

        let minScale = min(max(scaleX, scaleY), Self.maxBackingScale)
        if let existingROI = activeROIRect, existingROI.contains(unpadded) {
            let topGap = unpadded.minY - existingROI.minY
            let leftGap = unpadded.minX - existingROI.minX
            let rightGap = existingROI.maxX - unpadded.maxX
            let bottomGap = existingROI.maxY - unpadded.maxY
            let leftOK = leftGap >= 16 || existingROI.minX <= 0
            let topOK = topGap >= 16 || existingROI.minY <= 0
            let rightOK = rightGap >= 16 || existingROI.maxX >= CGFloat(fullW)
            let bottomOK = bottomGap >= 16 || existingROI.maxY >= CGFloat(fullH)
            if leftOK && topOK && rightOK && bottomOK {
                if !cache.isEmpty || cachedBaseRGBA != nil {
                    clearFullImageCache()
                    cachedBaseRGBA = nil
                }
                return
            }
        }

        let roiPad = max(48, min(144, ceil(48 * minScale)))
        let expanded = unpadded.insetBy(dx: -roiPad, dy: -roiPad).intersection(fullBounds).integral
        let coverage = (expanded.width * expanded.height) / max(1, fullBounds.width * fullBounds.height)
        if coverage >= Self.roiFullCoverageThreshold {
            if activeROIRect != nil {
                activeROIRect = nil
                clearROICache()
            }
            return
        }

        // Entering or updating ROI mode: evict full-display filtered images and rasterized base RGBA
        // so shrinking a full-screen selection to a small ROI reclaims large display buffers promptly.
        if !cache.isEmpty {
            clearFullImageCache()
        }
        cachedBaseRGBA = nil

        guard activeROIRect != expanded else { return }
        activeROIRect = expanded
        clearROICache()
    }

    public func filteredSurface(mode: MosaicMode, size: StrokeSize, backingScale: CGFloat) -> MosaicFilteredSurface? {
        let width = baseImage.width
        let height = baseImage.height
        guard width > 0, height > 0 else { return nil }
        let fullSize = CGSize(width: width, height: height)

        guard let roi = activeROIRect else {
            guard let full = filteredImage(mode: mode, size: size, backingScale: backingScale) else { return nil }
            return MosaicFilteredSurface(image: full, pixelOrigin: .zero, fullImageSize: fullSize)
        }

        let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        guard !pixelOverflow, pixelCount <= Self.maxPixelCount else { return nil }

        let rawScale = backingScale.isFinite ? backingScale : 1
        let scale = min(max(rawScale, 1), Self.maxBackingScale)
        let maxBlock = max(4, max(width, height))
        let blockPixels = min(maxBlock, max(4, Int((size.mosaicBlockSize * scale).rounded())))
        let blurRadius = min(Self.maxBlurRadiusPixels, max(1, size.blurRadius * scale))
        let pixelStrength = mode == .pixelate ? blockPixels : max(1, Int(blurRadius.rounded()))
        let key = CacheKey(mode: mode, pixelStrength: pixelStrength)

        if let cached = roiCache[key] {
            touchROICacheKey(key)
            return cached
        }

        if let fullCached = cache[key] {
            touchCacheKey(key)
            return MosaicFilteredSurface(image: fullCached, pixelOrigin: .zero, fullImageSize: fullSize)
        }

        let surface: MosaicFilteredSurface?
        switch mode {
        case .pixelate:
            surface = pixelatedROISurface(roi: roi, blockPixels: blockPixels)
        case .blur:
            surface = blurredROISurface(roi: roi, radius: blurRadius)
        }

        if let surface {
            let bytes = Self.estimatedByteSize(of: surface.image)
            roiCache[key] = surface
            roiVariantBytes[key] = bytes
            totalROICachedBytes += bytes
            touchROICacheKey(key)
            evictIfNeeded(preferEvictingROI: false)
        }
        return surface
    }

    public func filteredImage(mode: MosaicMode, size: StrokeSize, backingScale: CGFloat) -> CGImage? {
        let width = baseImage.width
        let height = baseImage.height
        guard width > 0, height > 0 else { return nil }
        let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        guard !pixelOverflow, pixelCount <= Self.maxPixelCount else { return nil }

        let rawScale = backingScale.isFinite ? backingScale : 1
        let scale = min(max(rawScale, 1), Self.maxBackingScale)
        let maxBlock = max(4, max(width, height))
        let blockPixels = min(maxBlock, max(4, Int((size.mosaicBlockSize * scale).rounded())))
        let blurRadius = min(Self.maxBlurRadiusPixels, max(1, size.blurRadius * scale))
        let pixelStrength = mode == .pixelate ? blockPixels : max(1, Int(blurRadius.rounded()))
        let key = CacheKey(mode: mode, pixelStrength: pixelStrength)
        if let cached = cache[key] {
            touchCacheKey(key)
            return cached
        }

        let result: CGImage?
        switch mode {
        case .pixelate:
            result = pixelatedImage(blockPixels: blockPixels)
        case .blur:
            result = blurredImage(radius: blurRadius)
        }

        if let result {
            let bytes = Self.estimatedByteSize(of: result)
            cache[key] = result
            variantBytes[key] = bytes
            totalCachedBytes += bytes
            touchCacheKey(key)
            evictIfNeeded(preferEvictingROI: true)
        }
        return result
    }

    private func evictIfNeeded(preferEvictingROI: Bool) {
        while cache.count > Self.maxFullImageCachedVariants, let evicted = accessOrder.first {
            evictFullImageKey(evicted)
        }
        while roiCache.count > Self.maxROICachedVariants, let evictedROI = roiAccessOrder.first {
            evictROIKey(evictedROI)
        }
        while (totalCachedBytes + totalROICachedBytes + (cachedBaseRGBA?.count ?? 0)) > maxCachedBytes {
            // Drop `cachedBaseRGBA` before evicting variants below 2 so 6K full-display sessions
            // can keep at least 2 filtered variants resident simultaneously without thrashing.
            if cachedBaseRGBA != nil && (cache.count + roiCache.count) <= 2 {
                cachedBaseRGBA = nil
                continue
            }
            if cache.count + roiCache.count > 1 {
                if preferEvictingROI, let evictedROI = roiAccessOrder.first {
                    evictROIKey(evictedROI)
                } else if let evicted = accessOrder.first {
                    evictFullImageKey(evicted)
                } else if let evictedROI = roiAccessOrder.first {
                    evictROIKey(evictedROI)
                } else {
                    break
                }
            } else if cachedBaseRGBA != nil {
                cachedBaseRGBA = nil
            } else {
                break
            }
        }
    }

    private func evictFullImageKey(_ key: CacheKey) {
        if let idx = accessOrder.firstIndex(of: key) {
            accessOrder.remove(at: idx)
        }
        cache.removeValue(forKey: key)
        if let removedBytes = variantBytes.removeValue(forKey: key) {
            totalCachedBytes = max(0, totalCachedBytes - removedBytes)
        }
    }

    private func evictROIKey(_ key: CacheKey) {
        if let idx = roiAccessOrder.firstIndex(of: key) {
            roiAccessOrder.remove(at: idx)
        }
        roiCache.removeValue(forKey: key)
        if let removedBytes = roiVariantBytes.removeValue(forKey: key) {
            totalROICachedBytes = max(0, totalROICachedBytes - removedBytes)
        }
    }

    private static func estimatedByteSize(of image: CGImage) -> Int {
        let (pixels, pOverflow) = image.width.multipliedReportingOverflow(by: image.height)
        guard !pOverflow else { return Int.max / 4 }
        let (bytes, bOverflow) = pixels.multipliedReportingOverflow(by: 4)
        return bOverflow ? Int.max / 4 : bytes
    }

    internal static func checkedRGBA8Dimensions(width: Int, height: Int) -> (bytesPerRow: Int, byteCount: Int)? {
        guard width > 0, height > 0 else { return nil }
        let (pixels, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        guard !pixelOverflow, pixels <= maxPixelCount else { return nil }
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow else { return nil }
        let (byteCount, countOverflow) = height.multipliedReportingOverflow(by: bytesPerRow)
        guard !countOverflow else { return nil }
        return (bytesPerRow, byteCount)
    }

    private func touchCacheKey(_ key: CacheKey) {
        if let existingIndex = accessOrder.firstIndex(of: key) {
            accessOrder.remove(at: existingIndex)
        }
        accessOrder.append(key)
    }

    private func touchROICacheKey(_ key: CacheKey) {
        if let existingIndex = roiAccessOrder.firstIndex(of: key) {
            roiAccessOrder.remove(at: existingIndex)
        }
        roiAccessOrder.append(key)
    }

    private static func resolvedRGBColorSpace(for image: CGImage) -> CGColorSpace {
        if let space = image.colorSpace, space.model == .rgb {
            if space.supportsOutput && !CGColorSpaceUsesExtendedRange(space) && !CGColorSpaceUsesITUR_2100TF(space) {
                return space
            }
            if let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) {
                return displayP3
            }
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    internal func renderRGBA8Buffer(
        from source: CGImage,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        byteCount: Int
    ) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let rendered = bytes.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = makeRGBA8Context(data: baseAddress, width: width, height: height, bytesPerRow: bytesPerRow)
            else {
                return false
            }
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return rendered ? bytes : nil
    }

    internal func makeRGBA8Context(data: UnsafeMutableRawPointer?, width: Int, height: Int, bytesPerRow: Int) -> CGContext? {
        if let ctx = CGContext(
            data: data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: rgbColorSpace,
            bitmapInfo: Self.rgbaBitmapInfo
        ) {
            return ctx
        }
        let srgbFallback = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGContext(
            data: data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: srgbFallback,
            bitmapInfo: Self.rgbaBitmapInfo
        )
    }

    internal func ensureBaseRGBABuffer() -> [UInt8]? {
        if let cachedBaseRGBA {
            return cachedBaseRGBA
        }
        let width = baseImage.width
        let height = baseImage.height
        guard let dims = Self.checkedRGBA8Dimensions(width: width, height: height) else {
            return nil
        }
        guard let rendered = renderRGBA8Buffer(
            from: baseImage,
            width: width,
            height: height,
            bytesPerRow: dims.bytesPerRow,
            byteCount: dims.byteCount
        ) else {
            return nil
        }
        baseRasterizationCount += 1
        let baseCacheLimit = min(Self.maxBaseRGBACacheBytes, maxCachedBytes / 2)
        if dims.byteCount <= baseCacheLimit,
           (totalCachedBytes + totalROICachedBytes + dims.byteCount) <= maxCachedBytes || (cache.count + roiCache.count) < 2 {
            cachedBaseRGBA = rendered
        }
        return rendered
    }

    internal static func mayHaveTransparency(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        case .premultipliedFirst, .premultipliedLast, .first, .last, .alphaOnly:
            return true
        @unknown default:
            return true
        }
    }

    internal func bufferHasTransparency(_ rgbaBytes: [UInt8]) -> Bool {
        if let cachedHasTransparency {
            return cachedHasTransparency
        }
        let found = Self.scanBufferTransparency(rgbaBytes, image: baseImage)
        cachedHasTransparency = found
        return found
    }

    internal static func scanBufferTransparency(_ rgbaBytes: [UInt8], image: CGImage) -> Bool {
        guard mayHaveTransparency(image) else {
            return false
        }
        let width = image.width
        let height = image.height
        let bytesPerRow = width * 4
        let cornerOffsets = [
            3,
            (width - 1) * 4 + 3,
            (height - 1) * bytesPerRow + 3,
            (height - 1) * bytesPerRow + (width - 1) * 4 + 3,
        ]
        for offset in cornerOffsets where offset < rgbaBytes.count {
            if rgbaBytes[offset] < 255 {
                return true
            }
        }
        return rgbaBytes.withUnsafeBytes { raw -> Bool in
            let pixelCount = raw.count / 4
            guard pixelCount > 0 else { return false }
            // Big-endian RGBA8 stores alpha in byte[3], which maps to `UInt32(bigEndian: 0x0000_00FF)` on any host endianness.
            let alphaMask = UInt32(bigEndian: 0x0000_00FF)
            let simdMask = SIMD16<UInt32>(repeating: alphaMask)
            var acc = simdMask
            let limit = pixelCount - (pixelCount % 16)
            var i = 0
            while i < limit {
                let chunk = raw.loadUnaligned(fromByteOffset: i * 4, as: SIMD16<UInt32>.self)
                acc &= chunk
                i += 16
                if (i & 1023) == 0 && acc != simdMask {
                    return true
                }
            }
            if acc != simdMask {
                return true
            }
            while i < pixelCount {
                let px = raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                if (px & alphaMask) != alphaMask {
                    return true
                }
                i += 1
            }
            return false
        }
    }
}
