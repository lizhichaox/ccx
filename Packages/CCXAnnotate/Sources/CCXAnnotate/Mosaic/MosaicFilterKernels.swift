import Accelerate
import CoreGraphics
import CoreImage

extension MosaicImageCache {
    internal func pixelatedImage(blockPixels: Int) -> CGImage? {
        let width = baseImage.width
        let height = baseImage.height
        guard let srcDims = Self.checkedRGBA8Dimensions(width: width, height: height),
              let srcBytes = ensureBaseRGBABuffer()
        else {
            return nil
        }
        let preserveAlpha = bufferHasTransparency(srcBytes)
        let gridWidth = max(1, Int(ceil(Double(width) / Double(blockPixels))))
        let gridHeight = max(1, Int(ceil(Double(height) / Double(blockPixels))))
        return makePixelatedCGImage(
            from: srcBytes,
            maskImage: baseImage,
            srcWidth: width,
            srcHeight: height,
            srcBytesPerRow: srcDims.bytesPerRow,
            preserveAlpha: preserveAlpha,
            blockPixels: blockPixels,
            startCol: 0,
            startRow: 0,
            gridWidth: gridWidth,
            gridHeight: gridHeight
        )
    }

    internal func pixelatedROISurface(roi: CGRect, blockPixels: Int) -> MosaicFilteredSurface? {
        let fullW = baseImage.width
        let fullH = baseImage.height
        let fullSize = CGSize(width: fullW, height: fullH)
        let fullGridW = max(1, Int(ceil(Double(fullW) / Double(blockPixels))))
        let fullGridH = max(1, Int(ceil(Double(fullH) / Double(blockPixels))))

        let startCol = max(0, min(fullGridW - 1, Int(floor(roi.minX / CGFloat(blockPixels)))))
        let endCol = max(startCol + 1, min(fullGridW, Int(ceil(roi.maxX / CGFloat(blockPixels)))))
        let startRow = max(0, min(fullGridH - 1, Int(floor(roi.minY / CGFloat(blockPixels)))))
        let endRow = max(startRow + 1, min(fullGridH, Int(ceil(roi.maxY / CGFloat(blockPixels)))))

        let originX = startCol * blockPixels
        let originY = startRow * blockPixels
        let cropW = min(fullW - originX, (endCol - startCol) * blockPixels)
        let cropH = min(fullH - originY, (endRow - startRow) * blockPixels)
        guard cropW > 0, cropH > 0 else { return nil }

        let cropRect = CGRect(x: originX, y: originY, width: cropW, height: cropH)
        guard let cropped = baseImage.cropping(to: cropRect),
              let dims = Self.checkedRGBA8Dimensions(width: cropped.width, height: cropped.height),
              let srcBytes = renderRGBA8Buffer(
                  from: cropped,
                  width: cropped.width,
                  height: cropped.height,
                  bytesPerRow: dims.bytesPerRow,
                  byteCount: dims.byteCount
              )
        else { return nil }

        let preserveAlpha = cachedHasTransparency ?? Self.scanBufferTransparency(srcBytes, image: cropped)
        guard let filtered = makePixelatedCGImage(
            from: srcBytes,
            maskImage: cropped,
            srcWidth: cropped.width,
            srcHeight: cropped.height,
            srcBytesPerRow: dims.bytesPerRow,
            preserveAlpha: preserveAlpha,
            blockPixels: blockPixels,
            startCol: startCol,
            startRow: startRow,
            gridWidth: endCol - startCol,
            gridHeight: endRow - startRow
        ) else { return nil }

        return MosaicFilteredSurface(
            image: filtered,
            pixelOrigin: CGPoint(x: originX, y: originY),
            fullImageSize: fullSize
        )
    }

    private func makePixelatedCGImage(
        from srcBytes: [UInt8],
        maskImage: CGImage,
        srcWidth: Int,
        srcHeight: Int,
        srcBytesPerRow: Int,
        preserveAlpha: Bool,
        blockPixels: Int,
        startCol: Int,
        startRow: Int,
        gridWidth: Int,
        gridHeight: Int
    ) -> CGImage? {
        guard let gridDims = Self.checkedRGBA8Dimensions(width: gridWidth, height: gridHeight) else {
            return nil
        }
        let gridBytesPerRow = gridDims.bytesPerRow
        var gridBytes = [UInt8](repeating: 0, count: gridDims.byteCount)

        let scaleError: vImage_Error = srcBytes.withUnsafeBytes { srcRaw in
            gridBytes.withUnsafeMutableBytes { gridRaw in
                guard let srcBase = srcRaw.baseAddress, let gridBase = gridRaw.baseAddress else {
                    return kvImageNullPointerArgument
                }
                var srcBuffer = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBase),
                    height: vImagePixelCount(srcHeight),
                    width: vImagePixelCount(srcWidth),
                    rowBytes: srcBytesPerRow
                )
                var gridBuffer = vImage_Buffer(
                    data: gridBase,
                    height: vImagePixelCount(gridHeight),
                    width: vImagePixelCount(gridWidth),
                    rowBytes: gridBytesPerRow
                )
                return vImageScale_ARGB8888(
                    &srcBuffer,
                    &gridBuffer,
                    nil,
                    vImage_Flags(kvImageHighQualityResampling)
                )
            }
        }
        guard scaleError == kvImageNoError else { return nil }

        // Emphasize faint averaged strokes on light UI backgrounds and add subtle checkerboard contrast
        // while anchoring parity to `(startCol, startRow)` so ROI tiles match full-image parity identically.
        for row in 0..<gridHeight {
            for col in 0..<gridWidth {
                let offset = row * gridBytesPerRow + col * 4
                let rawAlpha = gridBytes[offset + 3]
                guard rawAlpha > 0 else {
                    Self.writeOpaqueFallback(into: &gridBytes, at: offset)
                    continue
                }

                let alpha = Float(rawAlpha) / 255.0
                var r = min(1.0, (Float(gridBytes[offset]) / 255.0) / alpha)
                var g = min(1.0, (Float(gridBytes[offset + 1]) / 255.0) / alpha)
                var b = min(1.0, (Float(gridBytes[offset + 2]) / 255.0) / alpha)

                let luma = 0.299 * r + 0.587 * g + 0.114 * b
                if luma > 0.65 && luma < 0.995 {
                    r = pow(r, 1.35)
                    g = pow(g, 1.35)
                    b = pow(b, 1.35)
                }

                let shift: Float = (((startCol + col) + (startRow + row)) & 1) == 0 ? 0.015 : -0.045
                r = min(max(r + shift, 0.0), 1.0)
                g = min(max(g + shift, 0.0), 1.0)
                b = min(max(b + shift, 0.0), 1.0)

                let outAlpha: Float = preserveAlpha ? 1.0 : alpha
                gridBytes[offset] = UInt8((r * outAlpha * 255.0).rounded())
                gridBytes[offset + 1] = UInt8((g * outAlpha * 255.0).rounded())
                gridBytes[offset + 2] = UInt8((b * outAlpha * 255.0).rounded())
                if preserveAlpha {
                    gridBytes[offset + 3] = 255
                }
            }
        }

        let gridCGImage: CGImage? = gridBytes.withUnsafeMutableBytes { gridRaw in
            guard let gridBase = gridRaw.baseAddress,
                  let gridContext = makeRGBA8Context(
                      data: gridBase,
                      width: gridWidth,
                      height: gridHeight,
                      bytesPerRow: gridBytesPerRow
                  )
            else {
                return nil
            }
            return gridContext.makeImage()
        }
        guard let gridCGImage else { return nil }

        guard let outContext = makeRGBA8Context(
            data: nil,
            width: srcWidth,
            height: srcHeight,
            bytesPerRow: srcBytesPerRow
        ) else {
            return nil
        }

        outContext.interpolationQuality = .none
        let scaledWidth = CGFloat(gridWidth) * CGFloat(blockPixels)
        let scaledHeight = CGFloat(gridHeight) * CGFloat(blockPixels)
        let targetRect = CGRect(
            x: 0,
            y: CGFloat(srcHeight) - scaledHeight,
            width: scaledWidth,
            height: scaledHeight
        )
        outContext.draw(gridCGImage, in: targetRect)
        if preserveAlpha {
            outContext.setBlendMode(.destinationIn)
            outContext.draw(maskImage, in: CGRect(x: 0, y: 0, width: srcWidth, height: srcHeight))
        }
        return outContext.makeImage()
    }

    internal func blurredImage(radius: CGFloat) -> CGImage? {
        if let gpuImage = gpuBlurredImage(radius: radius) {
            return gpuImage
        }
        return cpuBlurredImage(radius: radius)
    }

    internal func blurredROISurface(roi: CGRect, radius: CGFloat) -> MosaicFilteredSurface? {
        let fullW = baseImage.width
        let fullH = baseImage.height
        let fullSize = CGSize(width: fullW, height: fullH)
        let roiExtentCI = CGRect(
            x: roi.minX,
            y: CGFloat(fullH) - roi.maxY,
            width: roi.width,
            height: roi.height
        )
        if let masked = gpuBlurCIImage(radius: radius), let context = Self.sharedCIContext {
            if let gpuROI = context.createCGImage(masked, from: roiExtentCI, format: .RGBA8, colorSpace: rgbColorSpace)
                ?? context.createCGImage(masked, from: roiExtentCI) {
                return MosaicFilteredSurface(image: gpuROI, pixelOrigin: roi.origin, fullImageSize: fullSize)
            }
        }
        guard let cpuROI = cpuBlurredRegion(roi: roi, radius: radius) else { return nil }
        return MosaicFilteredSurface(image: cpuROI, pixelOrigin: roi.origin, fullImageSize: fullSize)
    }

    internal func gpuBlurCIImage(radius: CGFloat) -> CIImage? {
        guard radius.isFinite, radius > 0 else { return nil }
        let width = baseImage.width
        let height = baseImage.height
        guard width > 0, height > 0 else { return nil }
        let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        guard !pixelOverflow, pixelCount <= Self.maxPixelCount else { return nil }
        let safeRadius = min(max(radius, 0.5), Self.maxBlurRadiusPixels)
        let ciSource = ensureCISource()
        let extent = ciSource.extent
        let preserveAlpha = !knownOpaque && (cachedHasTransparency ?? Self.mayHaveTransparency(baseImage))
        guard let blur = CIFilter(name: "CIGaussianBlur") else { return nil }
        blur.setValue(ciSource.clampedToExtent(), forKey: kCIInputImageKey)
        blur.setValue(safeRadius, forKey: kCIInputRadiusKey)
        guard let blurred = blur.outputImage?.cropped(to: extent) else { return nil }

        // Normalize premultiplied blur alpha before saturation and frosted veil so interior pixels
        // near transparent rounded corners retain full opacity and avoid dark halos; final output
        // is masked strictly back to `ciSource`'s alpha via `CISourceInCompositing`.
        let normalizedBlur: CIImage = preserveAlpha
            ? blurred.unpremultiplyingAlpha().settingAlphaOne(in: extent)
            : blurred

        let saturated: CIImage
        if let colorControls = CIFilter(name: "CIColorControls") {
            colorControls.setValue(normalizedBlur, forKey: kCIInputImageKey)
            colorControls.setValue(1.12, forKey: kCIInputSaturationKey)
            saturated = colorControls.outputImage?.cropped(to: extent) ?? normalizedBlur
        } else {
            saturated = normalizedBlur
        }

        let composited: CIImage
        if let sourceOver = CIFilter(name: "CISourceOverCompositing") {
            let veil = CIImage(color: Self.frostedVeilColor).cropped(to: extent)
            sourceOver.setValue(veil, forKey: kCIInputImageKey)
            sourceOver.setValue(saturated, forKey: kCIInputBackgroundImageKey)
            composited = sourceOver.outputImage?.cropped(to: extent) ?? saturated
        } else {
            composited = saturated
        }

        if preserveAlpha, let sourceIn = CIFilter(name: "CISourceInCompositing") {
            sourceIn.setValue(composited, forKey: kCIInputImageKey)
            sourceIn.setValue(ciSource, forKey: kCIInputBackgroundImageKey)
            return sourceIn.outputImage?.cropped(to: extent) ?? composited
        }
        return composited
    }

    internal func gpuBlurredImage(radius: CGFloat) -> CGImage? {
        guard let masked = gpuBlurCIImage(radius: radius), let context = Self.sharedCIContext else { return nil }
        let extent = ensureCISource().extent
        return context.createCGImage(masked, from: extent, format: .RGBA8, colorSpace: rgbColorSpace)
            ?? context.createCGImage(masked, from: extent)
    }

    internal func cpuBlurredImage(radius: CGFloat) -> CGImage? {
        guard radius.isFinite, radius > 0 else { return nil }
        let safeRadius = min(max(radius, 1), Self.maxBlurRadiusPixels)
        let width = baseImage.width
        let height = baseImage.height
        guard let dims = Self.checkedRGBA8Dimensions(width: width, height: height),
              let srcBytes = ensureBaseRGBABuffer()
        else {
            return nil
        }
        let preserveAlpha = bufferHasTransparency(srcBytes)
        return makeCPUBlurredCGImage(
            from: srcBytes,
            maskImage: baseImage,
            width: width,
            height: height,
            srcBytesPerRow: dims.bytesPerRow,
            preserveAlpha: preserveAlpha,
            safeRadius: safeRadius
        )
    }

    private func cpuBlurredRegion(roi: CGRect, radius: CGFloat) -> CGImage? {
        guard radius.isFinite, radius > 0 else { return nil }
        let safeRadius = min(max(radius, 1), Self.maxBlurRadiusPixels)
        let pad = min(192, CGFloat(ceil(safeRadius * 2.0)))
        let fullBounds = CGRect(x: 0, y: 0, width: baseImage.width, height: baseImage.height)
        let expanded = roi.insetBy(dx: -pad, dy: -pad).intersection(fullBounds).integral
        guard !expanded.isNull, expanded.width >= 1, expanded.height >= 1,
              let cropped = baseImage.cropping(to: expanded),
              let dims = Self.checkedRGBA8Dimensions(width: cropped.width, height: cropped.height),
              let srcBytes = renderRGBA8Buffer(
                  from: cropped,
                  width: cropped.width,
                  height: cropped.height,
                  bytesPerRow: dims.bytesPerRow,
                  byteCount: dims.byteCount
              )
        else { return nil }
        let preserveAlpha = cachedHasTransparency ?? Self.scanBufferTransparency(srcBytes, image: cropped)
        guard let blurredExpanded = makeCPUBlurredCGImage(
            from: srcBytes,
            maskImage: cropped,
            width: cropped.width,
            height: cropped.height,
            srcBytesPerRow: dims.bytesPerRow,
            preserveAlpha: preserveAlpha,
            safeRadius: safeRadius
        ) else { return nil }
        let localROI = CGRect(
            x: roi.minX - expanded.minX,
            y: roi.minY - expanded.minY,
            width: roi.width,
            height: roi.height
        )
        return blurredExpanded.cropping(to: localROI)
    }

    private func makeCPUBlurredCGImage(
        from srcBytes: [UInt8],
        maskImage: CGImage,
        width: Int,
        height: Int,
        srcBytesPerRow: Int,
        preserveAlpha: Bool,
        safeRadius: CGFloat
    ) -> CGImage? {
        // Allocate the CGContext-owned destination directly so `outContext.makeImage()` transfers
        // ownership without copying a second full-resolution bitmap.
        guard let outContext = makeRGBA8Context(
            data: nil,
            width: width,
            height: height,
            bytesPerRow: srcBytesPerRow
        ), let dstBase = outContext.data else {
            return nil
        }
        let dstBytesPerRow = outContext.bytesPerRow
        guard dstBytesPerRow >= srcBytesPerRow else { return nil }

        let minDim = min(width, height)
        let maxOddKernel = minDim % 2 == 1 ? minDim : max(1, minDim - 1)
        let desiredOdd = max(3, Int((safeRadius * 1.2).rounded()) | 1)
        let kernel = UInt32(max(1, min(maxOddKernel, desiredOdd)))

        let convolveError: vImage_Error = srcBytes.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.baseAddress else {
                return kvImageNullPointerArgument
            }
            var srcBuffer = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: srcBase),
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: srcBytesPerRow
            )
            var dstBuffer = vImage_Buffer(
                data: dstBase,
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: dstBytesPerRow
            )
            var unusedBackground: [UInt8] = [0, 0, 0, 0]
            return vImageTentConvolve_ARGB8888(
                &srcBuffer,
                &dstBuffer,
                nil,
                0,
                0,
                kernel,
                kernel,
                &unusedBackground,
                vImage_Flags(kvImageEdgeExtend)
            )
        }
        guard convolveError == kvImageNoError else { return nil }

        if preserveAlpha {
            let dstPtr = dstBase.assumingMemoryBound(to: UInt8.self)
            srcBytes.withUnsafeBufferPointer { srcPtr in
                guard let srcBase = srcPtr.baseAddress else { return }
                for row in 0..<height {
                    let srcRow = row * srcBytesPerRow
                    let dstRow = row * dstBytesPerRow
                    for col in 0..<width {
                        let colOff = col * 4
                        let srcA = srcBase[srcRow + colOff + 3]
                        let dstOff = dstRow + colOff
                        guard srcA > 0 else {
                            dstPtr[dstOff] = 0
                            dstPtr[dstOff + 1] = 0
                            dstPtr[dstOff + 2] = 0
                            dstPtr[dstOff + 3] = 0
                            continue
                        }
                        let dstA = dstPtr[dstOff + 3]
                        if dstA == 0 {
                            dstPtr[dstOff] = 46
                            dstPtr[dstOff + 1] = 46
                            dstPtr[dstOff + 2] = 51
                            dstPtr[dstOff + 3] = 255
                        } else if dstA < 255 {
                            let inv = 255.0 / Float(dstA)
                            dstPtr[dstOff] = UInt8(min(255, Int((Float(dstPtr[dstOff]) * inv).rounded())))
                            dstPtr[dstOff + 1] = UInt8(min(255, Int((Float(dstPtr[dstOff + 1]) * inv).rounded())))
                            dstPtr[dstOff + 2] = UInt8(min(255, Int((Float(dstPtr[dstOff + 2]) * inv).rounded())))
                            dstPtr[dstOff + 3] = 255
                        }
                    }
                }
            }
        }

        let veilCG = CGColor(srgbRed: 0.557, green: 0.600, blue: 0.659, alpha: 0.08)
        outContext.setFillColor(veilCG)
        outContext.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if preserveAlpha {
            outContext.setBlendMode(.destinationIn)
            outContext.draw(maskImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return outContext.makeImage()
    }

    private static func writeOpaqueFallback(into bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = 46
        bytes[offset + 1] = 46
        bytes[offset + 2] = 51
        bytes[offset + 3] = 255
    }
}
