import CoreGraphics
import Foundation

/// Incremental, sticky-bar-aware vertical scroll stitcher storing only newly revealed strip slices.
public final class ScrollImageStitcher {
    /// Default total pixel-area ceiling (~320 MB uncompressed RGBA) preventing OOM on 5K/6K displays.
    public static let defaultMaxTotalPixels = 80_000_000
    /// Hard safety ceilings preventing accidental OOM even under extreme caller configuration.
    public static let hardMaxTotalHeight = 65_536
    public static let hardMaxTotalPixels = 160_000_000

    public let maxTotalHeight: Int
    public let maxTotalPixels: Int
    public let maxAllowedMAD: Double

    public private(set) var width: Int = 0
    public private(set) var scale: CGFloat
    public private(set) var stitchedFrameCount: Int = 0
    public private(set) var isAtHeightLimit: Bool = false
    public private(set) var detectedStickyTop: Int = 0
    public private(set) var detectedStickyBottom: Int = 0
    public private(set) var detectedStickyLeft: Int = 0
    public private(set) var detectedStickyRight: Int = 0

    private var initialFrame: ScrollFrameBuffer?
    private var frontierFrame: ScrollFrameBuffer?
    private var outputColorSpace: CGColorSpace?
    private var cachedFrontierProfile: ColumnProfiles?
    private var committedSlices: [CGImage] = []
    private var currentSlicesHeight: Int = 0
    private var latestBottomCap: CGImage?
    private var lockedBottomCapHeight: Int = 0
    private var leftSidebarFillStrip: CGImage?
    private var rightSidebarFillStrip: CGImage?
    private var hasLockedSidebars: Bool = false
    internal private(set) var detectedRightScrollbarSpan: ScrollRightScrollbarSpan?
    private var cumulativeScrolledHeight: Int = 0
    private var framesSinceLastDynamicProbe: Int = 0
    private static let dynamicProbeInterval = 16

    internal var isRetainingInitialFrameForTesting: Bool { initialFrame != nil }
    internal private(set) var dynamicColumnRangeProbeCountForTesting: Int = 0
    internal private(set) var columnProfileRebuildCountForTesting: Int = 0
    internal var onDidCompositeSliceForTesting: ((_ index: Int, _ remainingRetainedSlices: Int) -> Void)?

    public var effectiveMaxTotalHeight: Int {
        guard width > 0 else { return maxTotalHeight }
        return min(maxTotalHeight, max(128, maxTotalPixels / width))
    }

    public var totalStitchedHeight: Int {
        if committedSlices.isEmpty {
            return initialFrame?.height ?? 0
        }
        return currentSlicesHeight + (latestBottomCap?.height ?? 0)
    }

    public init(
        scale: CGFloat = 2.0,
        maxTotalHeight: Int = 32_000,
        maxAllowedMAD: Double = 8.5,
        maxTotalPixels: Int = ScrollImageStitcher.defaultMaxTotalPixels
    ) {
        self.scale = scale.isFinite ? max(1, scale) : 2.0
        self.maxTotalHeight = min(max(128, maxTotalHeight), Self.hardMaxTotalHeight)
        self.maxAllowedMAD = maxAllowedMAD.isFinite ? max(0.5, maxAllowedMAD) : 8.5
        self.maxTotalPixels = min(max(65_536, maxTotalPixels), Self.hardMaxTotalPixels)
    }

    /// Releases all retained frame buffers and stitched slices to free memory immediately.
    public func clear() {
        width = 0
        initialFrame = nil
        frontierFrame = nil
        outputColorSpace = nil
        cachedFrontierProfile = nil
        committedSlices.removeAll()
        currentSlicesHeight = 0
        latestBottomCap = nil
        detectedStickyTop = 0
        detectedStickyBottom = 0
        detectedStickyLeft = 0
        detectedStickyRight = 0
        lockedBottomCapHeight = 0
        leftSidebarFillStrip = nil
        rightSidebarFillStrip = nil
        hasLockedSidebars = false
        detectedRightScrollbarSpan = nil
        cumulativeScrolledHeight = 0
        framesSinceLastDynamicProbe = 0
        dynamicColumnRangeProbeCountForTesting = 0
        columnProfileRebuildCountForTesting = 0
        stitchedFrameCount = 0
        isAtHeightLimit = false
    }

    public func seed(_ frame: ScrollFrameBuffer) {
        width = frame.width
        initialFrame = frame
        frontierFrame = frame
        outputColorSpace = frame.resolvedColorSpace()
        cachedFrontierProfile = nil
        committedSlices.removeAll()
        currentSlicesHeight = 0
        latestBottomCap = nil
        detectedStickyTop = 0
        detectedStickyBottom = 0
        detectedStickyLeft = 0
        detectedStickyRight = 0
        lockedBottomCapHeight = 0
        leftSidebarFillStrip = nil
        rightSidebarFillStrip = nil
        hasLockedSidebars = false
        detectedRightScrollbarSpan = nil
        cumulativeScrolledHeight = 0
        framesSinceLastDynamicProbe = 0
        dynamicColumnRangeProbeCountForTesting = 0
        columnProfileRebuildCountForTesting = 0
        stitchedFrameCount = 1
        isAtHeightLimit = frame.height >= effectiveMaxTotalHeight
    }

    /// Minimum accumulated downward scroll (in pixels) required before locking static sidebars.
    private static func sidebarLockMinScroll(for frameHeight: Int) -> Int {
        max(48, min(140, frameHeight / 8))
    }

    /// Processes the next frame in sequence. Returns `true` when new content was appended.
    @discardableResult
    public func append(_ frame: ScrollFrameBuffer) -> Bool {
        appendWithResult(frame) == .stitched
    }

    /// Processes the next frame in sequence and reports why a frame was accepted or rejected.
    @discardableResult
    public func appendWithResult(_ frame: ScrollFrameBuffer) -> ScrollAppendResult {
        guard !isAtHeightLimit else { return .atHeightLimit }
        guard let frontier = frontierFrame else {
            seed(frame)
            return .stitched
        }
        guard frame.width == frontier.width, frame.height == frontier.height else { return .dimensionMismatch }
        let frameHeight = frame.height

        if Self.isEssentiallyIdenticalFullFrame(previous: frontier, current: frame) {
            return .unchanged
        }

        if committedSlices.isEmpty {
            return appendFirstSlice(frame: frame, frontier: frontier, frameHeight: frameHeight)
        }

        // Keep sidebars anchored at the locked column range and handle any sticky top/bottom
        // chrome during matching while anchoring slice joins at `lockedBottomCapHeight`.
        let shouldProbeDynamic = framesSinceLastDynamicProbe >= Self.dynamicProbeInterval
        var probedDynamicThisFrame = false
        var evaluated = Self.evaluateFramePair(
            previous: frontier,
            current: frame,
            cachedPrevProfile: cachedFrontierProfile,
            stickyLeft: detectedStickyLeft,
            stickyRight: detectedStickyRight,
            lockedTop: detectedStickyTop,
            lockedBottom: lockedBottomCapHeight,
            fallbackBottomCap: lockedBottomCapHeight,
            maxAllowedMAD: maxAllowedMAD,
            hasLockedSidebars: hasLockedSidebars,
            shouldProbeDynamicRange: shouldProbeDynamic,
            onDynamicRangeProbe: {
                probedDynamicThisFrame = true
                self.dynamicColumnRangeProbeCountForTesting += 1
            },
            onColumnProfileRebuild: {
                self.columnProfileRebuildCountForTesting += 1
            }
        )
        if case .matched = evaluated {
            // Keep locked-sidebar match.
        } else if detectedStickyLeft > 0 || detectedStickyRight > 0 {
            evaluated = Self.evaluateFramePair(
                previous: frontier,
                current: frame,
                cachedPrevProfile: cachedFrontierProfile,
                stickyLeft: 0,
                stickyRight: 0,
                lockedTop: detectedStickyTop,
                lockedBottom: lockedBottomCapHeight,
                fallbackBottomCap: lockedBottomCapHeight,
                maxAllowedMAD: maxAllowedMAD,
                hasLockedSidebars: hasLockedSidebars,
                shouldProbeDynamicRange: true,
                onDynamicRangeProbe: {
                    probedDynamicThisFrame = true
                    self.dynamicColumnRangeProbeCountForTesting += 1
                },
                onColumnProfileRebuild: {
                    self.columnProfileRebuildCountForTesting += 1
                }
            )
        }
        framesSinceLastDynamicProbe = probedDynamicThisFrame ? 0 : (framesSinceLastDynamicProbe + 1)
        let match: ScrollMatchResult
        let currentProfile: ColumnProfiles
        switch evaluated {
        case let .matched(_, m, prof):
            match = m
            currentProfile = prof
        case .identical:
            return .unchanged
        case .misaligned:
            return .misaligned
        }

        let commitBottom = frameHeight - lockedBottomCapHeight
        let heightCap = effectiveMaxTotalHeight
        let remaining = heightCap - currentSlicesHeight - lockedBottomCapHeight
        let allowedDy = min(match.dy, remaining)
        guard allowedDy > 0 else {
            isAtHeightLimit = true
            return .atHeightLimit
        }

        updateDetectedRightScrollbar(
            previous: frontier,
            current: frame,
            stickyTop: detectedStickyTop,
            commitBottom: commitBottom,
            dy: match.dy
        )
        let scrollbarSpan = detectedStickyRight == 0 ? detectedRightScrollbarSpan : nil

        let sliceStart = max(0, commitBottom - allowedDy)
        let sliceHeight = commitBottom - sliceStart
        guard sliceHeight > 0,
              let slice = frame.cropCGImage(
                  yStart: sliceStart,
                  height: sliceHeight,
                  cleaningRightScrollbar: scrollbarSpan
              )
        else {
            return .misaligned
        }
        committedSlices.append(slice)
        currentSlicesHeight += slice.height
        cumulativeScrolledHeight += allowedDy

        if !hasLockedSidebars,
           cumulativeScrolledHeight >= Self.sidebarLockMinScroll(for: frameHeight),
           let initial = initialFrame {
            let sidebars = Self.detectStaticSidebars(previous: initial, current: frame)
            lockSidebars(sidebars, from: initial, frameWidth: frame.width, commitBottom: commitBottom)
            initialFrame = nil
        }

        if lockedBottomCapHeight > 0,
           let cap = frame.cropCGImage(
               yStart: commitBottom,
               height: lockedBottomCapHeight,
               cleaningRightScrollbar: detectedStickyRight == 0 ? detectedRightScrollbarSpan : nil,
               cleanFrameYStart: commitBottom,
               cleanFrameYEnd: frameHeight - max(0, detectedStickyBottom - 2)
           ) {
            latestBottomCap = cap
        }

        frontierFrame = frame
        cachedFrontierProfile = currentProfile
        stitchedFrameCount += 1
        if totalStitchedHeight >= heightCap || allowedDy < match.dy {
            isAtHeightLimit = true
        }
        return .stitched
    }

    private func appendFirstSlice(
        frame: ScrollFrameBuffer,
        frontier: ScrollFrameBuffer,
        frameHeight: Int
    ) -> ScrollAppendResult {
        let cornerCap = Self.cornerSafeCap(width: frame.width, height: frameHeight)
        let tentativeSidebars = Self.detectStaticSidebars(previous: frontier, current: frame)
        var effectiveSidebars = tentativeSidebars

        var probedDynamicThisFrame = false
        var evaluated = Self.evaluateFramePair(
            previous: frontier,
            current: frame,
            cachedPrevProfile: cachedFrontierProfile,
            stickyLeft: tentativeSidebars.stickyLeft,
            stickyRight: tentativeSidebars.stickyRight,
            lockedTop: 0,
            lockedBottom: 0,
            fallbackBottomCap: cornerCap,
            maxAllowedMAD: maxAllowedMAD,
            hasLockedSidebars: false,
            shouldProbeDynamicRange: false,
            onDynamicRangeProbe: {
                probedDynamicThisFrame = true
                self.dynamicColumnRangeProbeCountForTesting += 1
            },
            onColumnProfileRebuild: {
                self.columnProfileRebuildCountForTesting += 1
            }
        )
        if case .matched = evaluated {
            // Keep tentative sidebar match.
        } else if tentativeSidebars.stickyLeft > 0 || tentativeSidebars.stickyRight > 0 {
            effectiveSidebars = ScrollSidebarBounds(stickyLeft: 0, stickyRight: 0)
            evaluated = Self.evaluateFramePair(
                previous: frontier,
                current: frame,
                cachedPrevProfile: cachedFrontierProfile,
                stickyLeft: 0,
                stickyRight: 0,
                lockedTop: 0,
                lockedBottom: 0,
                fallbackBottomCap: cornerCap,
                maxAllowedMAD: maxAllowedMAD,
                hasLockedSidebars: false,
                shouldProbeDynamicRange: true,
                onDynamicRangeProbe: {
                    probedDynamicThisFrame = true
                    self.dynamicColumnRangeProbeCountForTesting += 1
                },
                onColumnProfileRebuild: {
                    self.columnProfileRebuildCountForTesting += 1
                }
            )
        }
        framesSinceLastDynamicProbe = probedDynamicThisFrame ? 0 : 1
        let sticky: ScrollStickyBounds
        let match: ScrollMatchResult
        let currentProfile: ColumnProfiles
        switch evaluated {
        case let .matched(s, m, prof):
            sticky = s
            match = m
            currentProfile = prof
        case .identical:
            return .unchanged
        case .misaligned:
            return .misaligned
        }

        detectedStickyTop = sticky.stickyTop
        detectedStickyBottom = sticky.stickyBottom
        lockedBottomCapHeight = max(sticky.stickyBottom, cornerCap)
        cumulativeScrolledHeight = match.dy

        let commitBottom = frameHeight - lockedBottomCapHeight
        if cumulativeScrolledHeight >= Self.sidebarLockMinScroll(for: frameHeight) {
            lockSidebars(effectiveSidebars, from: frontier, frameWidth: frame.width, commitBottom: commitBottom)
        } else {
            detectedStickyLeft = 0
            detectedStickyRight = 0
            hasLockedSidebars = false
        }

        updateDetectedRightScrollbar(
            previous: frontier,
            current: frame,
            stickyTop: detectedStickyTop,
            commitBottom: commitBottom,
            dy: match.dy
        )
        let scrollbarSpan = detectedStickyRight == 0 ? detectedRightScrollbarSpan : nil

        let heightCap = effectiveMaxTotalHeight
        let baseHeight = min(commitBottom, heightCap - lockedBottomCapHeight)
        guard baseHeight > 0,
              let baseSlice = frontier.cropCGImage(
                  yStart: 0,
                  height: baseHeight,
                  cleaningRightScrollbar: scrollbarSpan,
                  cleanFrameYStart: max(0, detectedStickyTop - 2),
                  cleanFrameYEnd: baseHeight
              )
        else {
            return .misaligned
        }
        committedSlices.append(baseSlice)
        currentSlicesHeight = baseSlice.height
        if hasLockedSidebars {
            // Once base slice and sidebar fill strips are committed, `initialFrame` is no longer needed.
            initialFrame = nil
        }

        let remaining = heightCap - currentSlicesHeight - lockedBottomCapHeight
        let allowedDy = min(match.dy, remaining)
        if allowedDy > 0,
           commitBottom - allowedDy >= detectedStickyTop,
           let nextSlice = frame.cropCGImage(
               yStart: commitBottom - allowedDy,
               height: allowedDy,
               cleaningRightScrollbar: scrollbarSpan
           ) {
            committedSlices.append(nextSlice)
            currentSlicesHeight += nextSlice.height
        }

        if lockedBottomCapHeight > 0 {
            latestBottomCap = frame.cropCGImage(
                yStart: commitBottom,
                height: lockedBottomCapHeight,
                cleaningRightScrollbar: scrollbarSpan,
                cleanFrameYStart: commitBottom,
                cleanFrameYEnd: frameHeight - max(0, detectedStickyBottom - 2)
            )
        }
        frontierFrame = frame
        cachedFrontierProfile = currentProfile
        stitchedFrameCount += 1
        if totalStitchedHeight >= heightCap || allowedDy < match.dy {
            isAtHeightLimit = true
        }
        return .stitched
    }

    private func lockSidebars(
        _ sidebars: ScrollSidebarBounds,
        from sourceFrame: ScrollFrameBuffer,
        frameWidth: Int,
        commitBottom: Int
    ) {
        detectedStickyLeft = sidebars.stickyLeft
        detectedStickyRight = sidebars.stickyRight
        hasLockedSidebars = true
        if detectedStickyLeft > 0 {
            leftSidebarFillStrip = Self.makeSidebarFillStrip(
                from: sourceFrame,
                xStart: 0,
                stripWidth: detectedStickyLeft,
                yStart: detectedStickyTop,
                yEnd: commitBottom
            )
        }
        if detectedStickyRight > 0 {
            detectedRightScrollbarSpan = nil
            rightSidebarFillStrip = Self.makeSidebarFillStrip(
                from: sourceFrame,
                xStart: frameWidth - detectedStickyRight,
                stripWidth: detectedStickyRight,
                yStart: detectedStickyTop,
                yEnd: commitBottom
            )
        }
    }

    private func updateDetectedRightScrollbar(
        previous: ScrollFrameBuffer,
        current: ScrollFrameBuffer,
        stickyTop: Int,
        commitBottom: Int,
        dy: Int
    ) {
        guard detectedStickyRight == 0 else { return }
        guard let candidate = Self.detectRightScrollbarSpan(
            previous: previous,
            current: current,
            stickyTop: stickyTop,
            commitBottom: commitBottom,
            dy: dy,
            scale: scale
        ) else { return }

        if let existing = detectedRightScrollbarSpan {
            detectedRightScrollbarSpan = existing.merged(
                with: candidate,
                maxCleanWidth: Self.maxScrollbarCleanWidth(for: scale)
            )
        } else {
            detectedRightScrollbarSpan = candidate
        }
    }

    private func resolvedOutputColorSpace() -> CGColorSpace {
        if let outputColorSpace { return outputColorSpace }
        if let initial = initialFrame { return initial.resolvedColorSpace() }
        if let frontier = frontierFrame { return frontier.resolvedColorSpace() }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    private static func makeOutputContext(width: Int, height: Int, colorSpace: CGColorSpace) -> CGContext? {
        if let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: ScrollFrameBuffer.canonicalBitmapInfo.rawValue
        ) {
            return ctx
        }
        let fallback = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: fallback,
            bitmapInfo: ScrollFrameBuffer.canonicalBitmapInfo.rawValue
        )
    }

    /// Composites all committed slices into a single tall `CGImage` preserving full resolution.
    public func buildFinalImage() -> CGImage? {
        if committedSlices.isEmpty {
            return initialFrame?.cropCGImage(yStart: 0, height: initialFrame?.height ?? 0)
        }

        let totalHeight = totalStitchedHeight
        guard width > 0, totalHeight > 0 else { return nil }
        let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: totalHeight)
        guard !pixelOverflow, pixelCount <= max(maxTotalPixels, width * 128) else { return nil }

        guard let context = Self.makeOutputContext(
            width: width,
            height: totalHeight,
            colorSpace: resolvedOutputColorSpace()
        ) else { return nil }
        context.interpolationQuality = .none

        // CoreGraphics origin is bottom-left (`y = 0` at bottom of stitched output).
        var cursorTopFromImageTop = 0
        for slice in committedSlices {
            let cgY = totalHeight - cursorTopFromImageTop - slice.height
            context.draw(slice, in: CGRect(x: 0, y: cgY, width: width, height: slice.height))
            cursorTopFromImageTop += slice.height
        }
        if let cap = latestBottomCap {
            context.draw(cap, in: CGRect(x: 0, y: 0, width: width, height: cap.height))
        }

        // Replace repeated sidebar slices below the initial frame with crisp median column fills
        // while keeping the top initial sidebar intact and preserving any full-width sticky footer.
        if let slice0Height = committedSlices.first?.height {
            let fillEndY = detectedStickyBottom > 0 ? (totalHeight - detectedStickyBottom) : totalHeight
            let fillHeight = fillEndY - slice0Height
            if fillHeight > 0 {
                let cgBottom = totalHeight - fillEndY
                if let leftStrip = leftSidebarFillStrip, detectedStickyLeft > 0 {
                    context.draw(leftStrip, in: CGRect(x: 0, y: cgBottom, width: detectedStickyLeft, height: fillHeight))
                }
                if let rightStrip = rightSidebarFillStrip, detectedStickyRight > 0 {
                    context.draw(
                        rightStrip,
                        in: CGRect(x: width - detectedStickyRight, y: cgBottom, width: detectedStickyRight, height: fillHeight)
                    )
                }
            }
        }

        return context.makeImage()
    }

    /// Consumes retained frame buffers and releases slices progressively inside per-slice
    /// autorelease pools as they are composited into the output context so peak RSS avoids
    /// simultaneously retaining raw frames, all slice buffers, and the final composite image.
    func consumeAndBuildFinalImage() -> CGImage? {
        defer { clear() }
        if committedSlices.isEmpty {
            guard let initial = initialFrame else { return nil }
            initialFrame = nil
            frontierFrame = nil
            cachedFrontierProfile = nil
            return initial.cropCGImage(yStart: 0, height: initial.height)
        }

        let targetWidth = width
        let totalHeight = totalStitchedHeight
        let colorSpace = resolvedOutputColorSpace()
        let stickyBottom = detectedStickyBottom
        let stickyLeft = detectedStickyLeft
        let stickyRight = detectedStickyRight
        var leftStrip = leftSidebarFillStrip
        var rightStrip = rightSidebarFillStrip
        var cap = latestBottomCap
        let slice0Height = committedSlices.first?.height
        var slices: [CGImage?] = committedSlices.map { $0 }

        // Release raw BGRA frame buffers and stitcher-owned references before allocating the large output context.
        initialFrame = nil
        frontierFrame = nil
        cachedFrontierProfile = nil
        committedSlices.removeAll(keepingCapacity: false)
        latestBottomCap = nil
        leftSidebarFillStrip = nil
        rightSidebarFillStrip = nil

        guard targetWidth > 0, totalHeight > 0 else { return nil }
        let (pixelCount, pixelOverflow) = targetWidth.multipliedReportingOverflow(by: totalHeight)
        guard !pixelOverflow, pixelCount <= max(maxTotalPixels, targetWidth * 128) else { return nil }

        guard let context = Self.makeOutputContext(
            width: targetWidth,
            height: totalHeight,
            colorSpace: colorSpace
        ) else { return nil }
        context.interpolationQuality = .none

        var cursorTopFromImageTop = 0
        var remainingSlices = slices.count
        for index in slices.indices {
            autoreleasepool {
                guard let slice = slices[index] else { return }
                // Drop the array's strong reference before drawing so `slice` and its backing
                // `CGDataProvider` buffer release immediately when this autorelease pool exits.
                slices[index] = nil
                remainingSlices -= 1
                let sliceHeight = slice.height
                let cgY = totalHeight - cursorTopFromImageTop - sliceHeight
                context.draw(slice, in: CGRect(x: 0, y: cgY, width: targetWidth, height: sliceHeight))
                cursorTopFromImageTop += sliceHeight
            }
            onDidCompositeSliceForTesting?(index, remainingSlices)
        }
        slices.removeAll(keepingCapacity: false)

        if let bottomCap = cap {
            cap = nil
            autoreleasepool {
                context.draw(bottomCap, in: CGRect(x: 0, y: 0, width: targetWidth, height: bottomCap.height))
            }
        }

        if let slice0Height {
            let fillEndY = stickyBottom > 0 ? (totalHeight - stickyBottom) : totalHeight
            let fillHeight = fillEndY - slice0Height
            if fillHeight > 0 {
                let cgBottom = totalHeight - fillEndY
                if let left = leftStrip, stickyLeft > 0 {
                    leftStrip = nil
                    autoreleasepool {
                        context.draw(left, in: CGRect(x: 0, y: cgBottom, width: stickyLeft, height: fillHeight))
                    }
                }
                if let right = rightStrip, stickyRight > 0 {
                    rightStrip = nil
                    autoreleasepool {
                        context.draw(
                            right,
                            in: CGRect(x: targetWidth - stickyRight, y: cgBottom, width: stickyRight, height: fillHeight)
                        )
                    }
                }
            }
        }
        leftStrip = nil
        rightStrip = nil

        return context.makeImage()
    }

    /// Renders a lightweight live preview showing either the whole strip (when short) or the
    /// bottom-most trailing section so scrolling progress stays sharp in the HUD rail.
    public func buildPreviewImage(maxWidth: Int = 180, maxHeight: Int = 520) -> CGImage? {
        let totalHeight = totalStitchedHeight
        guard width > 0, totalHeight > 0, maxWidth > 0, maxHeight > 0 else { return nil }
        let safeMaxWidth = min(maxWidth, 4096)
        let safeMaxHeight = min(maxHeight, 4096)

        let targetWidth = min(safeMaxWidth, width)
        let scaleFactor = CGFloat(targetWidth) / CGFloat(width)
        guard scaleFactor.isFinite, scaleFactor > 0 else { return nil }
        let scaledFullHeight = CGFloat(totalHeight) * scaleFactor

        let visibleSourceStartY: Int
        let previewHeight: Int
        if scaledFullHeight <= CGFloat(safeMaxHeight) {
            visibleSourceStartY = 0
            previewHeight = max(1, min(safeMaxHeight, Int(scaledFullHeight.rounded())))
        } else {
            let rawWindowHeight = (CGFloat(safeMaxHeight) / scaleFactor).rounded(.up)
            let clampedWindowHeight = rawWindowHeight.isFinite
                ? min(max(rawWindowHeight, 1), CGFloat(totalHeight))
                : CGFloat(totalHeight)
            let sourceWindowHeight = Int(clampedWindowHeight)
            visibleSourceStartY = max(0, totalHeight - sourceWindowHeight)
            previewHeight = safeMaxHeight
        }

        guard let context = Self.makeOutputContext(
            width: targetWidth,
            height: previewHeight,
            colorSpace: resolvedOutputColorSpace()
        ) else { return nil }
        context.interpolationQuality = .low

        if committedSlices.isEmpty {
            if let initial = initialFrame, let img = initial.cropCGImage(yStart: 0, height: initial.height) {
                let topInVisible = -visibleSourceStartY
                let cgY = CGFloat(previewHeight) - (CGFloat(topInVisible + img.height) * scaleFactor)
                context.draw(
                    img,
                    in: CGRect(x: 0, y: cgY, width: CGFloat(targetWidth), height: CGFloat(img.height) * scaleFactor)
                )
            }
            return context.makeImage()
        }

        var cursorTop = 0
        let visibleEnd = totalHeight
        for slice in committedSlices {
            let sliceEnd = cursorTop + slice.height
            if sliceEnd > visibleSourceStartY, cursorTop < visibleEnd {
                let topInVisible = cursorTop - visibleSourceStartY
                let cgY = CGFloat(previewHeight) - (CGFloat(topInVisible + slice.height) * scaleFactor)
                context.draw(
                    slice,
                    in: CGRect(x: 0, y: cgY, width: CGFloat(targetWidth), height: CGFloat(slice.height) * scaleFactor)
                )
            }
            cursorTop = sliceEnd
        }
        if let cap = latestBottomCap {
            context.draw(
                cap,
                in: CGRect(x: 0, y: 0, width: CGFloat(targetWidth), height: CGFloat(cap.height) * scaleFactor)
            )
        }

        if let slice0Height = committedSlices.first?.height {
            let fillStartY = max(slice0Height, visibleSourceStartY)
            let fillEndY = detectedStickyBottom > 0 ? (totalHeight - detectedStickyBottom) : totalHeight
            if fillEndY > fillStartY {
                let fillTopInVisible = fillStartY - visibleSourceStartY
                let fillBottomInVisible = fillEndY - visibleSourceStartY
                let cgBottom = CGFloat(previewHeight) - (CGFloat(fillBottomInVisible) * scaleFactor)
                let cgHeight = CGFloat(fillBottomInVisible - fillTopInVisible) * scaleFactor
                context.interpolationQuality = .none
                if let leftStrip = leftSidebarFillStrip, detectedStickyLeft > 0 {
                    context.draw(
                        leftStrip,
                        in: CGRect(x: 0, y: cgBottom, width: CGFloat(detectedStickyLeft) * scaleFactor, height: cgHeight)
                    )
                }
                if let rightStrip = rightSidebarFillStrip, detectedStickyRight > 0 {
                    let rightWidth = CGFloat(detectedStickyRight) * scaleFactor
                    context.draw(
                        rightStrip,
                        in: CGRect(
                            x: CGFloat(targetWidth) - rightWidth,
                            y: cgBottom,
                            width: rightWidth,
                            height: cgHeight
                        )
                    )
                }
            }
        }
        return context.makeImage()
    }
}
