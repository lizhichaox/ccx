import CoreGraphics
import Foundation

/// Selection corners in visual screen orientation (`top` = AppKit `maxY`, `bottom` = AppKit `minY`).
public struct WindowCornerSet: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let topLeft = WindowCornerSet(rawValue: 1 << 0)
    public static let topRight = WindowCornerSet(rawValue: 1 << 1)
    public static let bottomLeft = WindowCornerSet(rawValue: 1 << 2)
    public static let bottomRight = WindowCornerSet(rawValue: 1 << 3)
    public static let all: WindowCornerSet = [.topLeft, .topRight, .bottomLeft, .bottomRight]
}

/// Measured per-corner continuous corner radii (in points) for live overlay preview rendering.
public struct AdaptiveCornerRadii: Equatable, Sendable {
    public var topLeft: CGFloat
    public var topRight: CGFloat
    public var bottomLeft: CGFloat
    public var bottomRight: CGFloat

    public static let zero = AdaptiveCornerRadii(topLeft: 0, topRight: 0, bottomLeft: 0, bottomRight: 0)

    public init(topLeft: CGFloat = 0, topRight: CGFloat = 0, bottomLeft: CGFloat = 0, bottomRight: CGFloat = 0) {
        self.topLeft = topLeft.isFinite ? max(0, topLeft) : 0
        self.topRight = topRight.isFinite ? max(0, topRight) : 0
        self.bottomLeft = bottomLeft.isFinite ? max(0, bottomLeft) : 0
        self.bottomRight = bottomRight.isFinite ? max(0, bottomRight) : 0
    }

    public var isAllZero: Bool {
        topLeft <= 0 && topRight <= 0 && bottomLeft <= 0 && bottomRight <= 0
    }

    func inset(by delta: CGFloat) -> AdaptiveCornerRadii {
        guard delta.isFinite, delta > 0 else { return self }
        return AdaptiveCornerRadii(
            topLeft: topLeft > 0 ? max(0, topLeft - delta) : 0,
            topRight: topRight > 0 ? max(0, topRight - delta) : 0,
            bottomLeft: bottomLeft > 0 ? max(0, bottomLeft - delta) : 0,
            bottomRight: bottomRight > 0 ? max(0, bottomRight - delta) : 0
        )
    }
}

/// Output of `WindowCornerMaskExtractor`: an exact per-pixel grayscale alpha mask (255 = opaque,
/// 0 = transparent exterior) plus measured approximate corner radii for live overlay preview.
public struct ExtractedWindowCornerMask: Sendable {
    /// 8-bit grayscale mask image matching `outputPixelSize` (row 0 = visual top).
    public let maskImage: CGImage
    /// Measured per-corner radii in points (0 for square or ineligible corners).
    public let cornerRadii: AdaptiveCornerRadii
    /// Subset of `eligibleCorners` that actually contained transparent exterior pixels.
    public let maskedCorners: WindowCornerSet
}

/// Isolated window silhouette captured via ScreenCaptureKit (`desktopIndependentWindow`).
struct CapturedWindowSilhouette: Sendable {
    let image: CGImage
    /// Window content size in points at the instant ScreenCaptureKit captured `image`.
    let contentSize: CGSize
    /// Backing pixel scale (`pixels / point`) of `image`.
    let pointPixelScale: CGFloat
}

/// Extracts exterior-only window corner alpha masks from an isolated ScreenCaptureKit window
/// capture and applies them onto WYSIWYG frozen display crops.
///
/// Key invariants:
/// - Never fabricates synthetic radii for square/fullscreen windows or interior sub-elements.
/// - Only pixels connected to an eligible outer corner are made transparent; all interior pixels
///   are forced opaque (`255`) so translucent Liquid Glass / Terminal windows stay 100% WYSIWYG.
/// - Preserves exact WindowServer anti-aliased boundary alpha along each rounded corner curve.
public enum WindowCornerMaskExtractor {
    /// Maximum corner patch side in points (covers radii up to ~47pt continuous / 72pt circular).
    static let maxCornerPatchPoints: CGFloat = 72
    /// Alpha threshold below which the corner pixel is treated as genuinely exterior transparent.
    static let exteriorCornerAlphaThreshold: UInt8 = 8
    /// Size mismatch tolerance (in points) guarding against windows resized mid-snip.
    static let windowSizeMatchTolerance: CGFloat = 1.0
    /// Upper bound on plausible display/content scale factors to reject malformed geometry.
    static let maxSupportedScale: CGFloat = 64
    /// Minimum point dimension for a valid window or selection rectangle.
    static let minFrameDimensionPoints: CGFloat = 4

    static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    static let grayColorSpace = CGColorSpaceCreateDeviceGray()
    static let rgbaBitmapInfo: UInt32 =
        CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

    /// Extracts an exterior-only grayscale alpha mask and per-corner radii for `selectionRect`.
    ///
    /// Returns `nil` when `eligibleCorners` is empty, when `windowImage` fails the `<= 1pt`
    /// size/aspect guard against `windowFrame`, or when every eligible corner is opaque (square).
    public nonisolated static func extractMask(
        windowImage: CGImage,
        windowFrame: CGRect,
        selectionRect: CGRect,
        eligibleCorners: WindowCornerSet,
        outputPixelSize: (width: Int, height: Int),
        displayScale: CGFloat
    ) -> ExtractedWindowCornerMask? {
        guard let extracted = extractCornerPatches(
            windowImage: windowImage,
            windowFrame: windowFrame,
            selectionRect: selectionRect,
            eligibleCorners: eligibleCorners,
            outputPixelSize: outputPixelSize,
            displayScale: displayScale
        ) else { return nil }

        let outW = outputPixelSize.width
        let outH = outputPixelSize.height
        // Build the full-size 8-bit grayscale mask initialized to opaque (255), then stamp only
        // the extracted corner patches at their exact top-down coordinates (row 0 = visual top).
        let (pixelCount, overflow) = outW.multipliedReportingOverflow(by: outH)
        guard !overflow, pixelCount > 0, pixelCount <= 150_000_000 else { return nil }

        var maskData = Data(count: pixelCount)
        maskData.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            dstBase.initialize(repeating: 255, count: pixelCount)
            for (corner, patch) in extracted.patches {
                let (originX, originY) = patchOrigin(
                    for: corner,
                    patchWidth: patch.width,
                    patchHeight: patch.height,
                    outputWidth: outW,
                    outputHeight: outH
                )
                patch.maskValues.withUnsafeBufferPointer { srcBuf in
                    guard let srcBase = srcBuf.baseAddress else { return }
                    for py in 0..<patch.height {
                        dstBase.advanced(by: (originY + py) * outW + originX)
                            .update(from: srcBase.advanced(by: py * patch.width), count: patch.width)
                    }
                }
            }
        }

        guard let maskImage = makeGrayscaleMaskImage(data: maskData, width: outW, height: outH) else {
            return nil
        }

        return ExtractedWindowCornerMask(
            maskImage: maskImage,
            cornerRadii: extracted.cornerRadii,
            maskedCorners: extracted.maskedCorners
        )
    }

    /// Fast path that extracts only the 1–4 tiny corner patches (`<= 72pt`) and modulates them
    /// in-place on a detached RGBA copy of `image`, avoiding full-resolution mask allocation and
    /// full-frame mask clipping across opaque interior pixels.
    ///
    /// Returns `nil` when no eligible corner needs masking so callers can avoid extra work.
    nonisolated static func extractAndApplyMask(
        windowImage: CGImage,
        windowFrame: CGRect,
        selectionRect: CGRect,
        eligibleCorners: WindowCornerSet,
        to image: CGImage,
        displayScale: CGFloat
    ) -> CGImage? {
        let outW = image.width
        let outH = image.height
        let (pixelCount, overflow) = outW.multipliedReportingOverflow(by: outH)
        guard !overflow, pixelCount > 0, pixelCount <= 150_000_000 else { return nil }

        guard let extracted = extractCornerPatches(
            windowImage: windowImage,
            windowFrame: windowFrame,
            selectionRect: selectionRect,
            eligibleCorners: eligibleCorners,
            outputPixelSize: (width: outW, height: outH),
            displayScale: displayScale
        ) else { return nil }

        guard let context = makeOutputRGBAContext(width: outW, height: outH, matching: image) else {
            return nil
        }

        let fullRect = CGRect(x: 0, y: 0, width: outW, height: outH)
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(image, in: fullRect)

        guard applyExtractedPatches(extracted, in: context) else {
            return nil
        }
        return context.makeImage()
    }

    /// Modulates 1–4 extracted exterior corner patches directly in-place inside an existing
    /// 8-bit 4-byte-per-pixel premultiplied RGBA `CGContext`, avoiding a second full-crop allocation.
    @discardableResult
    nonisolated static func applyExtractedPatches(
        _ extracted: ExtractedCornerPatches,
        in context: CGContext
    ) -> Bool {
        let outW = context.width
        let outH = context.height
        let bytesPerRow = context.bytesPerRow
        guard outW > 0, outH > 0,
              context.bitsPerComponent == 8,
              context.bitsPerPixel == 32,
              bytesPerRow >= outW * 4,
              let baseAddress = context.data
        else { return false }

        let dstBytes = baseAddress.assumingMemoryBound(to: UInt8.self)
        for (corner, patch) in extracted.patches {
            guard patch.width <= outW, patch.height <= outH else { return false }
            let (originX, originY) = patchOrigin(
                for: corner,
                patchWidth: patch.width,
                patchHeight: patch.height,
                outputWidth: outW,
                outputHeight: outH
            )
            patch.maskValues.withUnsafeBufferPointer { maskBuf in
                guard let maskPtr = maskBuf.baseAddress else { return }
                for py in 0..<patch.height {
                    let dstRow = (originY + py) * bytesPerRow + originX * 4
                    let srcRow = py * patch.width
                    for px in 0..<patch.width {
                        let m = maskPtr[srcRow + px]
                        if m == 255 { continue }
                        let offset = dstRow + px * 4
                        if m == 0 {
                            dstBytes[offset] = 0
                            dstBytes[offset + 1] = 0
                            dstBytes[offset + 2] = 0
                            dstBytes[offset + 3] = 0
                        } else {
                            let m32 = UInt32(m)
                            dstBytes[offset] = UInt8((UInt32(dstBytes[offset]) * m32 + 127) / 255)
                            dstBytes[offset + 1] = UInt8((UInt32(dstBytes[offset + 1]) * m32 + 127) / 255)
                            dstBytes[offset + 2] = UInt8((UInt32(dstBytes[offset + 2]) * m32 + 127) / 255)
                            dstBytes[offset + 3] = UInt8((UInt32(dstBytes[offset + 3]) * m32 + 127) / 255)
                        }
                    }
                }
            }
        }
        return true
    }

    /// Lightweight helper that extracts only the measured per-corner radii (without allocating
    /// a full-resolution mask image) for live `SnipOverlayView` preview feedback.
    public nonisolated static func extractCornerRadii(
        windowImage: CGImage,
        windowFrame: CGRect,
        selectionRect: CGRect,
        eligibleCorners: WindowCornerSet,
        displayScale: CGFloat
    ) -> AdaptiveCornerRadii {
        guard !eligibleCorners.isEmpty,
              windowImage.width >= 4, windowImage.height >= 4,
              isFinitePositiveRect(windowFrame),
              isFinitePositiveRect(selectionRect),
              windowFrame.width >= minFrameDimensionPoints, windowFrame.height >= minFrameDimensionPoints,
              selectionRect.width >= minFrameDimensionPoints, selectionRect.height >= minFrameDimensionPoints,
              displayScale.isFinite, displayScale > 0, displayScale <= maxSupportedScale
        else { return .zero }

        let imageWidthPoints = CGFloat(windowImage.width) / displayScale
        let imageHeightPoints = CGFloat(windowImage.height) / displayScale
        guard abs(imageWidthPoints - windowFrame.width) <= windowSizeMatchTolerance,
              abs(imageHeightPoints - windowFrame.height) <= windowSizeMatchTolerance
        else { return .zero }

        let expandedWindow = windowFrame.insetBy(dx: -windowSizeMatchTolerance, dy: -windowSizeMatchTolerance)
        guard expandedWindow.contains(selectionRect) else { return .zero }

        let scaleX = CGFloat(windowImage.width) / windowFrame.width
        let scaleY = CGFloat(windowImage.height) / windowFrame.height
        guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0,
              scaleX <= maxSupportedScale, scaleY <= maxSupportedScale
        else { return .zero }

        let rawCropX = ((selectionRect.minX - windowFrame.minX) * scaleX).rounded()
        let rawCropTopY = ((windowFrame.maxY - selectionRect.maxY) * scaleY).rounded()
        let rawCropW = (selectionRect.width * scaleX).rounded()
        let rawCropH = (selectionRect.height * scaleY).rounded()
        guard rawCropX.isFinite, rawCropTopY.isFinite, rawCropW.isFinite, rawCropH.isFinite else {
            return .zero
        }

        let imgBounds = CGRect(x: 0, y: 0, width: windowImage.width, height: windowImage.height)
        let selectionInWindowPx = CGRect(x: rawCropX, y: rawCropTopY, width: rawCropW, height: rawCropH)
            .intersection(imgBounds)
            .integral
        guard !selectionInWindowPx.isNull,
              selectionInWindowPx.width >= 8,
              selectionInWindowPx.height >= 8
        else { return .zero }

        let patchW = clampedPatchSide(maxCornerPatchPoints * scaleX, maxSide: Int(selectionInWindowPx.width) / 2)
        let patchH = clampedPatchSide(maxCornerPatchPoints * scaleY, maxSide: Int(selectionInWindowPx.height) / 2)
        guard patchW >= 4, patchH >= 4 else { return .zero }

        var radii = AdaptiveCornerRadii.zero
        for corner in Corner.allCases where eligibleCorners.contains(corner.flag) {
            let sourcePatchRect = cornerRect(
                for: corner,
                inside: selectionInWindowPx,
                patchWidth: patchW,
                patchHeight: patchH
            )
            guard let alphaBuffer = rasterizeAlphaPatch(from: windowImage, cropRect: sourcePatchRect, width: patchW, height: patchH),
                  let extracted = extractExteriorCornerMask(
                      alphaBytes: alphaBuffer,
                      width: patchW,
                      height: patchH,
                      corner: corner,
                      scaleX: scaleX,
                      scaleY: scaleY
                  )
            else { continue }

            switch corner {
            case .topLeft: radii.topLeft = extracted.measuredRadiusPoints
            case .topRight: radii.topRight = extracted.measuredRadiusPoints
            case .bottomLeft: radii.bottomLeft = extracted.measuredRadiusPoints
            case .bottomRight: radii.bottomRight = extracted.measuredRadiusPoints
            }
        }
        return radii
    }

    /// Clips `image` by grayscale `mask` (`255` = opaque, `0` = transparent) with matching
    /// top-left orientation (row 0 of `mask` aligns with visual top of `image`).
    public nonisolated static func applyMask(_ mask: CGImage, to image: CGImage) -> CGImage {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, mask.width == width, mask.height == height else {
            return image
        }
        let (pixelCount, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, pixelCount > 0, pixelCount <= 150_000_000 else {
            return image
        }

        guard let context = makeOutputRGBAContext(width: width, height: height, matching: image) else {
            return image
        }
        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        context.clear(fullRect)
        context.clip(to: fullRect, mask: mask)
        context.draw(image, in: fullRect)
        return context.makeImage() ?? image
    }

    /// Builds a per-corner rounded rectangle `CGPath` in non-flipped AppKit coordinates
    /// (`rect.maxY` = visual top, `rect.minY` = visual bottom).
    public nonisolated static func makeRoundedRectPath(rect: CGRect, radii: AdaptiveCornerRadii) -> CGPath {
        guard isFinitePositiveRect(rect) else {
            return CGMutablePath()
        }
        guard !radii.isAllZero else {
            return CGPath(rect: rect, transform: nil)
        }

        // Clamp radii so opposing corners on any edge never exceed the edge's length.
        var tl = radii.topLeft
        var tr = radii.topRight
        var bl = radii.bottomLeft
        var br = radii.bottomRight

        let maxDim = min(rect.width, rect.height) * 0.5
        tl = min(tl, maxDim)
        tr = min(tr, maxDim)
        bl = min(bl, maxDim)
        br = min(br, maxDim)

        if tl + tr > rect.width, tl + tr > 0 {
            let s = rect.width / (tl + tr)
            tl *= s
            tr *= s
        }
        if bl + br > rect.width, bl + br > 0 {
            let s = rect.width / (bl + br)
            bl *= s
            br *= s
        }
        if tl + bl > rect.height, tl + bl > 0 {
            let s = rect.height / (tl + bl)
            tl *= s
            bl *= s
        }
        if tr + br > rect.height, tr + br > 0 {
            let s = rect.height / (tr + br)
            tr *= s
            br *= s
        }

        let minX = rect.minX
        let maxX = rect.maxX
        let minY = rect.minY
        let maxY = rect.maxY

        let path = CGMutablePath()
        path.move(to: CGPoint(x: minX + bl, y: minY))

        // Bottom edge -> Bottom-Right corner
        if br > 0 {
            path.addLine(to: CGPoint(x: maxX - br, y: minY))
            path.addArc(
                tangent1End: CGPoint(x: maxX, y: minY),
                tangent2End: CGPoint(x: maxX, y: minY + br),
                radius: br
            )
        } else {
            path.addLine(to: CGPoint(x: maxX, y: minY))
        }

        // Right edge -> Top-Right corner (AppKit maxY = visual top)
        if tr > 0 {
            path.addLine(to: CGPoint(x: maxX, y: maxY - tr))
            path.addArc(
                tangent1End: CGPoint(x: maxX, y: maxY),
                tangent2End: CGPoint(x: maxX - tr, y: maxY),
                radius: tr
            )
        } else {
            path.addLine(to: CGPoint(x: maxX, y: maxY))
        }

        // Top edge -> Top-Left corner
        if tl > 0 {
            path.addLine(to: CGPoint(x: minX + tl, y: maxY))
            path.addArc(
                tangent1End: CGPoint(x: minX, y: maxY),
                tangent2End: CGPoint(x: minX, y: maxY - tl),
                radius: tl
            )
        } else {
            path.addLine(to: CGPoint(x: minX, y: maxY))
        }

        // Left edge -> Bottom-Left corner
        if bl > 0 {
            path.addLine(to: CGPoint(x: minX, y: minY + bl))
            path.addArc(
                tangent1End: CGPoint(x: minX, y: minY),
                tangent2End: CGPoint(x: minX + bl, y: minY),
                radius: bl
            )
        } else {
            path.addLine(to: CGPoint(x: minX, y: minY))
        }

        path.closeSubpath()
        return path
    }
}
