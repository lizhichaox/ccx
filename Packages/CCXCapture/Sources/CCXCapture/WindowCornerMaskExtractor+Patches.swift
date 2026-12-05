import CoreGraphics
import Foundation

extension WindowCornerMaskExtractor {
    enum Corner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight

        var flag: WindowCornerSet {
            switch self {
            case .topLeft: .topLeft
            case .topRight: .topRight
            case .bottomLeft: .bottomLeft
            case .bottomRight: .bottomRight
            }
        }
    }

    struct CornerPatchResult {
        let maskValues: [UInt8]
        let width: Int
        let height: Int
        let measuredRadiusPoints: CGFloat
    }

    struct ExtractedCornerPatches {
        let patches: [Corner: CornerPatchResult]
        let cornerRadii: AdaptiveCornerRadii
        let maskedCorners: WindowCornerSet
    }

    nonisolated static func clampedPatchSide(_ raw: CGFloat, maxSide: Int) -> Int {
        guard maxSide >= 4, raw.isFinite else { return 0 }
        let rounded = raw.rounded()
        guard rounded.isFinite else { return 0 }
        return Int(min(max(rounded, 4), CGFloat(maxSide)))
    }

    nonisolated static func extractCornerPatches(
        windowImage: CGImage,
        windowFrame: CGRect,
        selectionRect: CGRect,
        eligibleCorners: WindowCornerSet,
        outputPixelSize: (width: Int, height: Int),
        displayScale: CGFloat
    ) -> ExtractedCornerPatches? {
        guard !eligibleCorners.isEmpty else { return nil }
        let outW = outputPixelSize.width
        let outH = outputPixelSize.height
        guard outW >= 8, outH >= 8,
              windowImage.width >= 4, windowImage.height >= 4,
              isFinitePositiveRect(windowFrame),
              isFinitePositiveRect(selectionRect),
              windowFrame.width >= minFrameDimensionPoints, windowFrame.height >= minFrameDimensionPoints,
              selectionRect.width >= minFrameDimensionPoints, selectionRect.height >= minFrameDimensionPoints,
              displayScale.isFinite, displayScale > 0, displayScale <= maxSupportedScale
        else { return nil }

        // Guard against a window resizing between initial freeze and silhouette capture.
        let imageWidthPoints = CGFloat(windowImage.width) / displayScale
        let imageHeightPoints = CGFloat(windowImage.height) / displayScale
        guard abs(imageWidthPoints - windowFrame.width) <= windowSizeMatchTolerance,
              abs(imageHeightPoints - windowFrame.height) <= windowSizeMatchTolerance
        else { return nil }

        // Ensure `selectionRect` lies inside `windowFrame` (within 1pt rounding tolerance).
        let expandedWindow = windowFrame.insetBy(dx: -windowSizeMatchTolerance, dy: -windowSizeMatchTolerance)
        guard expandedWindow.contains(selectionRect) else { return nil }

        let scaleX = CGFloat(windowImage.width) / windowFrame.width
        let scaleY = CGFloat(windowImage.height) / windowFrame.height
        let outScaleX = CGFloat(outW) / selectionRect.width
        let outScaleY = CGFloat(outH) / selectionRect.height
        guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0,
              scaleX <= maxSupportedScale, scaleY <= maxSupportedScale,
              outScaleX.isFinite, outScaleY.isFinite, outScaleX > 0, outScaleY > 0,
              outScaleX <= maxSupportedScale, outScaleY <= maxSupportedScale
        else { return nil }

        // Map AppKit global `selectionRect` (bottom-left origin) into `windowImage` pixel coordinates
        // (top-left origin: row 0 = visual top of `windowFrame`).
        let rawCropX = ((selectionRect.minX - windowFrame.minX) * scaleX).rounded()
        let rawCropTopY = ((windowFrame.maxY - selectionRect.maxY) * scaleY).rounded()
        let rawCropW = (selectionRect.width * scaleX).rounded()
        let rawCropH = (selectionRect.height * scaleY).rounded()
        guard rawCropX.isFinite, rawCropTopY.isFinite, rawCropW.isFinite, rawCropH.isFinite else {
            return nil
        }

        let imgBounds = CGRect(x: 0, y: 0, width: windowImage.width, height: windowImage.height)
        let selectionInWindowPx = CGRect(x: rawCropX, y: rawCropTopY, width: rawCropW, height: rawCropH)
            .intersection(imgBounds)
            .integral
        guard !selectionInWindowPx.isNull,
              selectionInWindowPx.width >= 8,
              selectionInWindowPx.height >= 8
        else { return nil }

        let halfSrcW = Int(selectionInWindowPx.width) / 2
        let halfSrcH = Int(selectionInWindowPx.height) / 2
        let halfOutW = outW / 2
        let halfOutH = outH / 2

        // Cap patch size to half of source and output dimensions so the 4 corner patches never overlap.
        // When source silhouette DPI differs from output display DPI (e.g. a window straddling 2x/1x
        // monitors), compute source and destination patch sizes from the same point span and resample.
        let needsResample = abs(scaleX - outScaleX) > 0.02 || abs(scaleY - outScaleY) > 0.02
        let srcPatchW: Int
        let srcPatchH: Int
        let dstPatchW: Int
        let dstPatchH: Int
        if needsResample {
            let patchPointsX = min(
                maxCornerPatchPoints,
                selectionRect.width * 0.5,
                selectionInWindowPx.width / (2 * scaleX),
                CGFloat(halfOutW) / outScaleX
            )
            let patchPointsY = min(
                maxCornerPatchPoints,
                selectionRect.height * 0.5,
                selectionInWindowPx.height / (2 * scaleY),
                CGFloat(halfOutH) / outScaleY
            )
            guard patchPointsX.isFinite, patchPointsY.isFinite, patchPointsX > 0, patchPointsY > 0 else {
                return nil
            }
            srcPatchW = clampedPatchSide(patchPointsX * scaleX, maxSide: halfSrcW)
            srcPatchH = clampedPatchSide(patchPointsY * scaleY, maxSide: halfSrcH)
            dstPatchW = clampedPatchSide(patchPointsX * outScaleX, maxSide: halfOutW)
            dstPatchH = clampedPatchSide(patchPointsY * outScaleY, maxSide: halfOutH)
        } else {
            let maxCommonW = min(halfOutW, halfSrcW)
            let maxCommonH = min(halfOutH, halfSrcH)
            srcPatchW = clampedPatchSide(maxCornerPatchPoints * scaleX, maxSide: maxCommonW)
            srcPatchH = clampedPatchSide(maxCornerPatchPoints * scaleY, maxSide: maxCommonH)
            dstPatchW = srcPatchW
            dstPatchH = srcPatchH
        }
        guard srcPatchW >= 4, srcPatchH >= 4, dstPatchW >= 4, dstPatchH >= 4 else { return nil }

        var patches: [Corner: CornerPatchResult] = [:]
        var maskedCorners: WindowCornerSet = []
        var radii = AdaptiveCornerRadii.zero

        for corner in Corner.allCases where eligibleCorners.contains(corner.flag) {
            let sourcePatchRect = cornerRect(
                for: corner,
                inside: selectionInWindowPx,
                patchWidth: srcPatchW,
                patchHeight: srcPatchH
            )
            guard let alphaBuffer = rasterizeAlphaPatch(from: windowImage, cropRect: sourcePatchRect, width: srcPatchW, height: srcPatchH),
                  let extracted = extractExteriorCornerMask(
                      alphaBytes: alphaBuffer,
                      width: srcPatchW,
                      height: srcPatchH,
                      corner: corner,
                      scaleX: scaleX,
                      scaleY: scaleY
                  )
            else { continue }

            let finalPatch: CornerPatchResult
            if needsResample && (extracted.width != dstPatchW || extracted.height != dstPatchH) {
                guard let resampledBytes = resampleGrayscalePatch(
                    extracted.maskValues,
                    sourceWidth: extracted.width,
                    sourceHeight: extracted.height,
                    targetWidth: dstPatchW,
                    targetHeight: dstPatchH
                ) else { continue }
                finalPatch = CornerPatchResult(
                    maskValues: resampledBytes,
                    width: dstPatchW,
                    height: dstPatchH,
                    measuredRadiusPoints: extracted.measuredRadiusPoints
                )
            } else {
                finalPatch = extracted
            }

            patches[corner] = finalPatch
            maskedCorners.insert(corner.flag)
            switch corner {
            case .topLeft: radii.topLeft = finalPatch.measuredRadiusPoints
            case .topRight: radii.topRight = finalPatch.measuredRadiusPoints
            case .bottomLeft: radii.bottomLeft = finalPatch.measuredRadiusPoints
            case .bottomRight: radii.bottomRight = finalPatch.measuredRadiusPoints
            }
        }

        guard !maskedCorners.isEmpty else { return nil }
        return ExtractedCornerPatches(patches: patches, cornerRadii: radii, maskedCorners: maskedCorners)
    }

    nonisolated static func patchOrigin(
        for corner: Corner,
        patchWidth: Int,
        patchHeight: Int,
        outputWidth: Int,
        outputHeight: Int
    ) -> (x: Int, y: Int) {
        switch corner {
        case .topLeft: (0, 0)
        case .topRight: (outputWidth - patchWidth, 0)
        case .bottomLeft: (0, outputHeight - patchHeight)
        case .bottomRight: (outputWidth - patchWidth, outputHeight - patchHeight)
        }
    }

    nonisolated static func isFinitePositiveRect(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite
            && rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite
            && rect.size.width > 0 && rect.size.height > 0
    }

    nonisolated static func cornerRect(
        for corner: Corner,
        inside selectionPx: CGRect,
        patchWidth: Int,
        patchHeight: Int
    ) -> CGRect {
        let x: CGFloat
        let y: CGFloat
        switch corner {
        case .topLeft:
            x = selectionPx.minX
            y = selectionPx.minY
        case .topRight:
            x = selectionPx.maxX - CGFloat(patchWidth)
            y = selectionPx.minY
        case .bottomLeft:
            x = selectionPx.minX
            y = selectionPx.maxY - CGFloat(patchHeight)
        case .bottomRight:
            x = selectionPx.maxX - CGFloat(patchWidth)
            y = selectionPx.maxY - CGFloat(patchHeight)
        }
        return CGRect(x: x, y: y, width: CGFloat(patchWidth), height: CGFloat(patchHeight))
    }

    nonisolated static func rasterizeAlphaPatch(
        from image: CGImage,
        cropRect: CGRect,
        width: Int,
        height: Int
    ) -> [UInt8]? {
        guard width > 0, height > 0 else { return nil }
        let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        guard !pixelOverflow, pixelCount > 0, pixelCount <= 16_777_216,
              let cropped = image.cropping(to: cropRect)
        else {
            return nil
        }

        // Rasterize directly into a 1-byte/pixel `.alphaOnly` context (4x less memory, zero RGB
        // color-space conversion, and zero secondary copy loop).
        var alphas = [UInt8](repeating: 0, count: pixelCount)
        let alphaOnlyOK = alphas.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: grayColorSpace,
                      bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
                  )
            else { return false }
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .none
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        if alphaOnlyOK {
            return alphas
        }

        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow else { return nil }
        let (byteCount, countOverflow) = height.multipliedReportingOverflow(by: bytesPerRow)
        guard !countOverflow else { return nil }
        var rgba = [UInt8](repeating: 0, count: byteCount)
        let ok = rgba.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: sRGBColorSpace,
                      bitmapInfo: rgbaBitmapInfo
                  )
            else { return false }
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .none
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }

        for y in 0..<height {
            let srcRow = y * bytesPerRow
            let dstRow = y * width
            for x in 0..<width {
                alphas[dstRow + x] = rgba[srcRow + x * 4 + 3]
            }
        }
        return alphas
    }

    /// Extracts an exterior-only mask for a single corner patch (`width × height`, row 0 = visual top).
    ///
    /// Uses a two-tier flood-fill seeded strictly from the outer corner pixel:
    /// 1. Primary BFS through pixels below `interiorFloor - 6`, capturing both exterior `alpha == 0`
    ///    and the full anti-aliased curve tangent (including Apple's continuous squircle tail) while
    ///    normalizing anti-aliased edge coverage against `interiorAlpha` and forcing all interior
    ///    pixels to `255`.
    /// 2. Safety fallback: if the primary BFS ever reaches the patch's innermost pixel (e.g. due to
    ///    a highly uneven translucent interior), falls back to strict exterior BFS (`alpha < 8`) plus
    ///    a 1px anti-aliased neighbor ring so window interiors can never be eroded.
    nonisolated static func extractExteriorCornerMask(
        alphaBytes: [UInt8],
        width: Int,
        height: Int,
        corner: Corner,
        scaleX: CGFloat,
        scaleY: CGFloat
    ) -> CornerPatchResult? {
        let count = width * height
        guard alphaBytes.count == count, width >= 4, height >= 4 else { return nil }

        let cornerX: Int
        let cornerY: Int
        let innerX: Int
        let innerY: Int
        let stepX: Int
        let stepY: Int
        switch corner {
        case .topLeft:
            cornerX = 0; cornerY = 0; innerX = width - 1; innerY = height - 1; stepX = 1; stepY = 1
        case .topRight:
            cornerX = width - 1; cornerY = 0; innerX = 0; innerY = height - 1; stepX = -1; stepY = 1
        case .bottomLeft:
            cornerX = 0; cornerY = height - 1; innerX = width - 1; innerY = 0; stepX = 1; stepY = -1
        case .bottomRight:
            cornerX = width - 1; cornerY = height - 1; innerX = 0; innerY = 0; stepX = -1; stepY = -1
        }

        let startIndex = cornerY * width + cornerX
        // Square or opaque corner: zero transparent exterior pixels -> skip masking.
        guard alphaBytes[startIndex] < exteriorCornerAlphaThreshold else {
            return nil
        }

        // Estimate interior opacity from the inner corner quadrant (safely inside any rounded curve).
        let sampleSpanX = max(2, width / 3)
        let sampleSpanY = max(2, height / 3)
        var interiorSamples: [UInt8] = []
        interiorSamples.reserveCapacity(sampleSpanX * sampleSpanY)
        for dy in 0..<sampleSpanY {
            let y = innerY - stepY * dy
            let row = y * width
            for dx in 0..<sampleSpanX {
                let x = innerX - stepX * dx
                let a = alphaBytes[row + x]
                if a >= 16 {
                    interiorSamples.append(a)
                }
            }
        }
        guard !interiorSamples.isEmpty else {
            // Completely empty/transparent patch (not a solid window corner).
            return nil
        }
        interiorSamples.sort()
        let interiorFloor = interiorSamples[interiorSamples.count / 10]
        let interiorMedian = interiorSamples[interiorSamples.count / 2]
        guard interiorFloor >= 16, interiorMedian >= 16 else { return nil }

        // Helper performing 4-connected BFS from `startIndex` over pixels with `alpha <= maxAlpha`.
        func floodFill(maxAlpha: UInt8) -> (visited: [Bool], queue: [Int]) {
            var visited = [Bool](repeating: false, count: count)
            guard alphaBytes[startIndex] <= maxAlpha else { return (visited, []) }
            var queue: [Int] = []
            queue.reserveCapacity(count / 4)
            visited[startIndex] = true
            queue.append(startIndex)
            var head = 0
            while head < queue.count {
                let idx = queue[head]
                head += 1
                let x = idx % width
                let y = idx / width

                if x > 0 {
                    let n = idx - 1
                    if !visited[n], alphaBytes[n] <= maxAlpha {
                        visited[n] = true
                        queue.append(n)
                    }
                }
                if x + 1 < width {
                    let n = idx + 1
                    if !visited[n], alphaBytes[n] <= maxAlpha {
                        visited[n] = true
                        queue.append(n)
                    }
                }
                if y > 0 {
                    let n = idx - width
                    if !visited[n], alphaBytes[n] <= maxAlpha {
                        visited[n] = true
                        queue.append(n)
                    }
                }
                if y + 1 < height {
                    let n = idx + width
                    if !visited[n], alphaBytes[n] <= maxAlpha {
                        visited[n] = true
                        queue.append(n)
                    }
                }
            }
            return (visited, queue)
        }

        // Returns `true` if a flood-fill reached either inner patch boundary (`x == innerX` or `y == innerY`),
        // which signals either flooding into a translucent titlebar/sidebar next to an opaque body or an
        // exterior transparent strip (e.g. NSPopover chevron / letterbox bar) that would create a 72pt seam.
        func touchesInnerBoundary(_ visited: [Bool]) -> Bool {
            let innerRowOffset = innerY * width
            for x in 0..<width where visited[innerRowOffset + x] {
                return true
            }
            for y in 0..<height where visited[y * width + innerX] {
                return true
            }
            return false
        }

        var maskValues = [UInt8](repeating: 255, count: count)
        let primaryCeiling = UInt8(max(Int(exteriorCornerAlphaThreshold) - 1, Int(interiorFloor) - 6))
        let (primaryVisited, primaryQueue) = floodFill(maxAlpha: primaryCeiling)

        if !touchesInnerBoundary(primaryVisited) {
            // Primary BFS cleanly isolated the exterior + full anti-aliased curve tangent.
            let denom = Double(interiorMedian)
            for idx in primaryQueue {
                let raw = alphaBytes[idx]
                if raw < exteriorCornerAlphaThreshold {
                    maskValues[idx] = 0
                } else {
                    let normalized = Int((Double(raw) * 255.0 / denom).rounded())
                    maskValues[idx] = UInt8(min(max(normalized, 0), 255))
                }
            }
        } else {
            // Fallback for translucent titlebars/sidebars or uneven interiors: strict exterior BFS (`< 8`)
            // plus a 1px 8-connected anti-aliased ring. If even strict exterior reaches an inner patch
            // boundary (e.g. NSPopover chevron strip or letterboxed frame), skip masking this corner.
            let (strictVisited, strictQueue) = floodFill(maxAlpha: exteriorCornerAlphaThreshold - 1)
            guard !touchesInnerBoundary(strictVisited) else { return nil }

            let denom = Double(interiorMedian)
            var processed = strictVisited
            for idx in strictQueue {
                maskValues[idx] = 0
                let x = idx % width
                let y = idx / width
                let minNY = max(0, y - 1)
                let maxNY = min(height - 1, y + 1)
                let minNX = max(0, x - 1)
                let maxNX = min(width - 1, x + 1)
                for ny in minNY...maxNY {
                    let rowOffset = ny * width
                    for nx in minNX...maxNX {
                        let neighbor = rowOffset + nx
                        if !processed[neighbor] {
                            processed[neighbor] = true
                            let raw = alphaBytes[neighbor]
                            let normalized = Int((Double(raw) * 255.0 / denom).rounded())
                            maskValues[neighbor] = UInt8(min(max(normalized, 0), 255))
                        }
                    }
                }
            }
        }

        // Measure approximate continuous corner radius along the 45° diagonal from the corner.
        // At 45°, both circular and Apple continuous squircle corners cross at d ≈ R * (1 - 1/sqrt(2)).
        let maxDiag = min(width, height)
        var diagCrossing: CGFloat = 0
        for d in 0..<maxDiag {
            let x = cornerX + stepX * d
            let y = cornerY + stepY * d
            let a = maskValues[y * width + x]
            if a >= 128 {
                if d == 0 {
                    diagCrossing = 0
                } else {
                    let prevA = CGFloat(maskValues[(cornerY + stepY * (d - 1)) * width + (cornerX + stepX * (d - 1))])
                    let currA = CGFloat(a)
                    let fraction = currA > prevA ? (128.0 - prevA) / (currA - prevA) : 0.5
                    diagCrossing = CGFloat(d - 1) + min(max(fraction, 0), 1)
                }
                break
            }
            if d == maxDiag - 1 {
                diagCrossing = CGFloat(maxDiag)
            }
        }
        let avgScale = (scaleX + scaleY) * 0.5
        let diagPoints = diagCrossing / max(avgScale, 1)
        let diagonalFactor: CGFloat = 1.0 - sqrt(0.5) // ≈ 0.2928932
        let measuredRadius = diagPoints > 0.25 ? (diagPoints / diagonalFactor) : 0

        return CornerPatchResult(
            maskValues: maskValues,
            width: width,
            height: height,
            measuredRadiusPoints: measuredRadius
        )
    }

    nonisolated static func resampleGrayscalePatch(
        _ sourceBytes: [UInt8],
        sourceWidth: Int,
        sourceHeight: Int,
        targetWidth: Int,
        targetHeight: Int
    ) -> [UInt8]? {
        guard sourceWidth > 0, sourceHeight > 0, targetWidth > 0, targetHeight > 0 else { return nil }
        let (srcCount, srcOverflow) = sourceWidth.multipliedReportingOverflow(by: sourceHeight)
        let (dstCount, dstOverflow) = targetWidth.multipliedReportingOverflow(by: targetHeight)
        guard !srcOverflow, !dstOverflow,
              sourceBytes.count == srcCount,
              dstCount > 0, dstCount <= 16_777_216
        else { return nil }
        guard let sourceImage = makeGrayscaleMaskImage(
            data: Data(sourceBytes),
            width: sourceWidth,
            height: sourceHeight
        ) else {
            return nil
        }
        var targetBytes = [UInt8](repeating: 255, count: dstCount)
        let ok = targetBytes.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: targetWidth,
                      height: targetHeight,
                      bitsPerComponent: 8,
                      bytesPerRow: targetWidth,
                      space: grayColorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else { return false }
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .high
            ctx.draw(sourceImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
            return true
        }
        return ok ? targetBytes : nil
    }

    nonisolated static func makeGrayscaleMaskImage(
        data: Data,
        width: Int,
        height: Int
    ) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let (expectedCount, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, data.count == expectedCount,
              let provider = CGDataProvider(data: data as CFData)
        else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: width,
            space: grayColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    nonisolated static func makeOutputRGBAContext(
        width: Int,
        height: Int,
        matching image: CGImage
    ) -> CGContext? {
        let space = resolvedOutputRGBColorSpace(for: image)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        if let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: bitmapInfo
        ) {
            return ctx
        }
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: sRGBColorSpace,
            bitmapInfo: bitmapInfo
        )
    }

    private nonisolated static func resolvedOutputRGBColorSpace(for image: CGImage) -> CGColorSpace {
        if let space = image.colorSpace, space.model == .rgb {
            if space.supportsOutput && !CGColorSpaceUsesExtendedRange(space) && !CGColorSpaceUsesITUR_2100TF(space) {
                return space
            }
            if let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) {
                return displayP3
            }
        }
        return sRGBColorSpace
    }
}
