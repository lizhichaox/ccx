import CoreGraphics
import Foundation

extension ScrollImageStitcher {
    struct ColumnProfiles {
        let minX: Int
        let maxX: Int
        let sigW: Int
        let rowSignatures: [UInt8]
        let rowEnergy: [Int32]
        let rowContrast: [Int32]
    }

    /// Bottom inset reserved so rounded macOS window corners never stamp into intermediate slice seams.
    static func cornerSafeCap(width: Int, height: Int) -> Int {
        (width >= 160 && height >= 200) ? min(48, height / 8) : 0
    }

    static func activeColumnRange(width: Int, stickyLeft: Int, stickyRight: Int) -> (minX: Int, maxX: Int) {
        let minX = stickyLeft > 0
            ? min(stickyLeft + 4, max(0, width - 2))
            : (width >= 120 ? min(24, width / 12) : 0)
        let maxX = stickyRight > 0
            ? max(minX + 1, width - stickyRight - 4)
            : (width >= 120 ? width - min(36, width / 8) : width)
        return (minX, maxX)
    }

    static func dynamicMatchingColumnRange(
        previous: ScrollFrameBuffer,
        current: ScrollFrameBuffer,
        minX: Int,
        maxX: Int
    ) -> (minX: Int, maxX: Int) {
        let width = previous.width
        let height = previous.height
        guard width == current.width,
              height == current.height,
              width >= 160,
              height >= 120
        else { return (minX, maxX) }

        let vTop = min(height / 8, 80)
        let vBottom = max(vTop + 24, height - min(height / 8, 64))
        let rowSpan = vBottom - vTop
        guard rowSpan >= 24 else { return (minX, maxX) }

        let rowSampleCount = min(96, rowSpan)
        var sampleRows = [Int](repeating: 0, count: rowSampleCount)
        for i in 0..<rowSampleCount {
            sampleRows[i] = vTop + (i * rowSpan) / rowSampleCount
        }

        let binW = width >= 400 ? 4 : 2
        let totalBins = width / binW
        let startBin = max(0, minX / binW)
        let endBin = min(totalBins, (maxX + binW - 1) / binW)
        let binSpan = endBin - startBin
        guard binSpan >= 8 else { return (minX, maxX) }

        var changedRows = [Int](repeating: 0, count: binSpan)
        var binByteOffsets = [Int](repeating: 0, count: binSpan)
        for offset in 0..<binSpan {
            let b = startBin + offset
            binByteOffsets[offset] = min(b * binW + binW / 2, width - 1) * 4
        }

        // Traverse row-major so pixel loads stream sequentially through L1 cache lines.
        previous.bgraData.withUnsafeBytes { prevRaw in
            current.bgraData.withUnsafeBytes { currRaw in
                binByteOffsets.withUnsafeBufferPointer { colBuf in
                    changedRows.withUnsafeMutableBufferPointer { changedBuf in
                        guard let prevPtr = prevRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let currPtr = currRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let colPtr = colBuf.baseAddress,
                              let changedPtr = changedBuf.baseAddress
                        else { return }
                        let prevBytes = previous.bytesPerRow
                        let currBytes = current.bytesPerRow

                        for r in 0..<rowSampleCount {
                            let y = sampleRows[r]
                            let pRow = y * prevBytes
                            let cRow = y * currBytes
                            for offset in 0..<binSpan {
                                let xOff = colPtr[offset]
                                let pPx = pRow + xOff
                                let cPx = cRow + xOff
                                let diff = max(
                                    abs(Int(prevPtr[pPx]) - Int(currPtr[cPx])),
                                    max(
                                        abs(Int(prevPtr[pPx + 1]) - Int(currPtr[cPx + 1])),
                                        abs(Int(prevPtr[pPx + 2]) - Int(currPtr[cPx + 2]))
                                    )
                                )
                                if diff > 5 { changedPtr[offset] += 1 }
                            }
                        }
                    }
                }
            }
        }

        var l = 0
        while l < binSpan {
            if changedRows[l] == 0 {
                l += 1
            } else if changedRows[l] <= 2,
                      l + 3 < binSpan,
                      changedRows[l + 1] == 0,
                      changedRows[l + 2] == 0,
                      changedRows[l + 3] == 0 {
                l += 1
            } else {
                break
            }
        }

        var r = binSpan
        while r > l {
            if changedRows[r - 1] == 0 {
                r -= 1
            } else if changedRows[r - 1] <= 2,
                      r - 4 >= l,
                      changedRows[r - 2] == 0,
                      changedRows[r - 3] == 0,
                      changedRows[r - 4] == 0 {
                r -= 1
            } else {
                break
            }
        }

        let movMinX = max(minX, (startBin + l) * binW)
        let movMaxX = min(maxX, (startBin + r) * binW)
        guard movMaxX - movMinX >= max(64, width / 6) else {
            return (minX, maxX)
        }
        return (movMinX, movMaxX)
    }

    /// Detects fixed left/right textured sidebars across `previous` and `current`, returning their pixel widths.
    public static func detectStaticSidebars(
        previous: ScrollFrameBuffer,
        current: ScrollFrameBuffer
    ) -> ScrollSidebarBounds {
        let width = previous.width
        let height = previous.height
        guard width == current.width, height == current.height, width >= 160, height >= 120 else {
            return ScrollSidebarBounds(stickyLeft: 0, stickyRight: 0)
        }

        let vTop = min(height / 5, 160)
        let vBottom = max(vTop + 24, height - min(height / 6, 100))
        let rowSpan = vBottom - vTop
        guard rowSpan >= 24 else { return ScrollSidebarBounds(stickyLeft: 0, stickyRight: 0) }

        let rowSampleCount = min(64, rowSpan)
        var sampleRows = [Int](repeating: 0, count: rowSampleCount)
        for i in 0..<rowSampleCount {
            sampleRows[i] = vTop + (i * rowSpan) / rowSampleCount
        }

        let binW = width >= 400 ? 4 : 2
        let binCount = width / binW
        guard binCount >= 16 else { return ScrollSidebarBounds(stickyLeft: 0, stickyRight: 0) }

        var staticRatio = [Double](repeating: 0, count: binCount)
        var meanVertGrad = [Double](repeating: 0, count: binCount)
        var isStaticBin = [Bool](repeating: false, count: binCount)
        var isStrongStaticBin = [Bool](repeating: false, count: binCount)
        var hasMovingTexture = [Bool](repeating: false, count: binCount)

        var prevLumas = [Int](repeating: 0, count: rowSampleCount)
        var currLumas = [Int](repeating: 0, count: rowSampleCount)
        var rgbDiffs = [Int](repeating: 0, count: rowSampleCount)
        var sortedPrev = [Int](repeating: 0, count: rowSampleCount)
        var sortedCurr = [Int](repeating: 0, count: rowSampleCount)

        previous.bgraData.withUnsafeBytes { prevRaw in
            current.bgraData.withUnsafeBytes { currRaw in
                guard let prevPtr = prevRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let currPtr = currRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return }
                let prevBytes = previous.bytesPerRow
                let currBytes = current.bytesPerRow

                for b in 0..<binCount {
                    let x = min(b * binW + binW / 2, width - 1)
                    let xOff = x * 4

                    var staticHits = 0
                    var vertSum = 0

                    for r in 0..<rowSampleCount {
                        let y = sampleRows[r]
                        let pPx = y * prevBytes + xOff
                        let cPx = y * currBytes + xOff

                        let diff = max(
                            abs(Int(prevPtr[pPx]) - Int(currPtr[cPx])),
                            max(
                                abs(Int(prevPtr[pPx + 1]) - Int(currPtr[cPx + 1])),
                                abs(Int(prevPtr[pPx + 2]) - Int(currPtr[cPx + 2]))
                            )
                        )
                        rgbDiffs[r] = diff
                        if diff <= 4 { staticHits += 1 }

                        let pLuma = (77 * Int(prevPtr[pPx + 2]) + 150 * Int(prevPtr[pPx + 1]) + 29 * Int(prevPtr[pPx])) >> 8
                        let cLuma = (77 * Int(currPtr[cPx + 2]) + 150 * Int(currPtr[cPx + 1]) + 29 * Int(currPtr[cPx])) >> 8
                        prevLumas[r] = pLuma
                        currLumas[r] = cLuma
                        sortedPrev[r] = pLuma
                        sortedCurr[r] = cLuma
                        if r > 0 {
                            vertSum += abs(pLuma - prevLumas[r - 1])
                        }
                    }

                    sortedPrev.sort()
                    sortedCurr.sort()
                    let medianPrev = sortedPrev[rowSampleCount / 2]
                    let medianCurr = sortedCurr[rowSampleCount / 2]

                    var nonBgCount = 0
                    var nonBgStaticCount = 0
                    for r in 0..<rowSampleCount {
                        if abs(prevLumas[r] - medianPrev) >= 8 || abs(currLumas[r] - medianCurr) >= 8 {
                            nonBgCount += 1
                            if rgbDiffs[r] <= 4 {
                                nonBgStaticCount += 1
                            }
                        }
                    }

                    let sr = Double(staticHits) / Double(rowSampleCount)
                    let nonBgStaticRatio = nonBgCount > 0 ? Double(nonBgStaticCount) / Double(nonBgCount) : 1.0
                    let statBin = sr >= 0.94 && (nonBgCount < 2 || nonBgStaticRatio >= 0.85)
                    let strongBin = statBin && sr >= 0.96
                    let movingTex = nonBgCount >= 2 && nonBgStaticRatio < 0.70

                    staticRatio[b] = sr
                    meanVertGrad[b] = rowSampleCount > 1 ? Double(vertSum) / Double(rowSampleCount - 1) : 0
                    isStaticBin[b] = statBin
                    isStrongStaticBin[b] = strongBin
                    hasMovingTexture[b] = movingTex
                }
            }
        }

        // Refuse to infer sidebars when the active area hasn't scrolled meaningfully yet.
        var clearlyMovingBins = 0
        for b in 0..<binCount where staticRatio[b] < 0.88 || hasMovingTexture[b] {
            clearlyMovingBins += 1
        }
        guard clearlyMovingBins >= max(4, binCount * 8 / 100) else {
            return ScrollSidebarBounds(stickyLeft: 0, stickyRight: 0)
        }

        // Scan leftward region from left edge to find stationary textured chrome (hard-capped at 32%).
        var stickyLeft = 0
        let maxLeftWidth = width * 32 / 100
        let maxLeftScanBin = min(binCount, (width * 36 / 100) / binW)
        var firstMovingBin = 0
        while firstMovingBin < maxLeftScanBin {
            if isStaticBin[firstMovingBin] {
                firstMovingBin += 1
            } else if firstMovingBin == 0 && binCount > 2 && isStaticBin[1] {
                firstMovingBin += 1
            } else if firstMovingBin + 2 < maxLeftScanBin,
                      staticRatio[firstMovingBin] >= 0.72,
                      isStrongStaticBin[firstMovingBin + 1],
                      isStrongStaticBin[firstMovingBin + 2] {
                firstMovingBin += 1
            } else if firstMovingBin + 3 < maxLeftScanBin,
                      staticRatio[firstMovingBin] >= 0.72,
                      staticRatio[firstMovingBin + 1] >= 0.72,
                      isStrongStaticBin[firstMovingBin + 2],
                      isStrongStaticBin[firstMovingBin + 3] {
                firstMovingBin += 2
            } else {
                break
            }
        }
        let firstMovingX = min(firstMovingBin * binW, maxLeftWidth)
        if firstMovingBin > 0 {
            var texturedBins = 0
            var lastTexturedBin: Int?
            for b in 0..<firstMovingBin where meanVertGrad[b] >= 4.0 && isStaticBin[b] {
                texturedBins += 1
                lastTexturedBin = b
            }
            if let lastTex = lastTexturedBin,
               texturedBins * binW >= 16,
               (lastTex + 1) * binW >= 32,
               (lastTex + 1) * binW <= maxLeftWidth {
                let gapStartX = (lastTex + 1) * binW
                let searchEndX = min(firstMovingBin * binW, maxLeftWidth + 16)
                let dividerX = Self.findVerticalDividerX(
                    previous: previous,
                    current: current,
                    sampleRows: sampleRows,
                    xRange: max(1, gapStartX)..<max(1, searchEndX),
                    searchFromRight: false
                )
                stickyLeft = min(dividerX.map { $0 + 1 } ?? (gapStartX + 12), firstMovingX)
            }
        }

        // Scan rightward region inward, skipping extreme-right overlay scrollbar margin (hard-capped at 32%).
        var stickyRight = 0
        let maxRightWidth = width * 32 / 100
        let scrollbarExcl = width >= 240 ? min(28, width / 20) : 0
        let rightEndBin = max(0, (width - scrollbarExcl) / binW)
        let minRightScanBin = max(0, (width - width * 36 / 100) / binW)
        var lastMovingBin = rightEndBin
        while lastMovingBin > minRightScanBin {
            if isStaticBin[lastMovingBin - 1] {
                lastMovingBin -= 1
            } else if lastMovingBin - 3 >= minRightScanBin,
                      staticRatio[lastMovingBin - 1] >= 0.72,
                      isStrongStaticBin[lastMovingBin - 2],
                      isStrongStaticBin[lastMovingBin - 3] {
                lastMovingBin -= 1
            } else if lastMovingBin - 4 >= minRightScanBin,
                      staticRatio[lastMovingBin - 1] >= 0.72,
                      staticRatio[lastMovingBin - 2] >= 0.72,
                      isStrongStaticBin[lastMovingBin - 3],
                      isStrongStaticBin[lastMovingBin - 4] {
                lastMovingBin -= 2
            } else {
                break
            }
        }
        if lastMovingBin < rightEndBin {
            var texturedBins = 0
            var firstTexturedBin: Int?
            for b in lastMovingBin..<rightEndBin where meanVertGrad[b] >= 4.0 && isStaticBin[b] {
                texturedBins += 1
                if firstTexturedBin == nil { firstTexturedBin = b }
            }
            if let firstTex = firstTexturedBin,
               texturedBins * binW >= 16,
               (rightEndBin - firstTex) * binW >= 32,
               width - firstTex * binW <= maxRightWidth {
                let gapEndX = firstTex * binW
                let minAllowedRightX = width - maxRightWidth
                let movingEndX = max(lastMovingBin * binW, minAllowedRightX - 16)
                let dividerX = Self.findVerticalDividerX(
                    previous: previous,
                    current: current,
                    sampleRows: sampleRows,
                    xRange: max(1, movingEndX)..<max(1, gapEndX),
                    searchFromRight: true
                )
                let rawStart = dividerX ?? (gapEndX - 12)
                let rightStartX = max(rawStart, max(lastMovingBin * binW, minAllowedRightX))
                stickyRight = width - rightStartX
            }
        }

        // Ensure a generous dynamic scrolling center remains.
        let minActiveCenter = max(120, width * 40 / 100)
        if width - stickyLeft - stickyRight < minActiveCenter {
            if stickyLeft > stickyRight {
                stickyRight = 0
            } else {
                stickyLeft = 0
            }
            if width - stickyLeft - stickyRight < minActiveCenter {
                let excess = minActiveCenter - (width - stickyLeft - stickyRight)
                let trimLeft = min(stickyLeft, excess / 2)
                let trimRight = min(stickyRight, excess - trimLeft)
                stickyLeft -= trimLeft
                stickyRight -= trimRight
            }
        }

        return ScrollSidebarBounds(stickyLeft: stickyLeft, stickyRight: stickyRight)
    }

    private static func findVerticalDividerX(
        previous: ScrollFrameBuffer,
        current: ScrollFrameBuffer,
        sampleRows: [Int],
        xRange: Range<Int>,
        searchFromRight: Bool
    ) -> Int? {
        guard xRange.lowerBound < xRange.upperBound,
              xRange.lowerBound >= 1,
              xRange.upperBound <= previous.width,
              !sampleRows.isEmpty
        else { return nil }

        let rowCount = sampleRows.count
        let prevBytes = previous.bytesPerRow
        let currBytes = current.bytesPerRow
        let columns: [Int] = searchFromRight ? Array(xRange.reversed()) : Array(xRange)

        var foundX: Int?
        previous.bgraData.withUnsafeBytes { prevRaw in
            current.bgraData.withUnsafeBytes { currRaw in
                guard let prevPtr = prevRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let currPtr = currRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return }

                for x in columns {
                    let xOff = x * 4
                    let leftOff = (x - 1) * 4
                    let rightOff = min(x + 1, previous.width - 1) * 4
                    var staticHits = 0
                    var edgeSum = 0
                    var edgeRows = 0

                    for y in sampleRows {
                        let pPx = y * prevBytes + xOff
                        let cPx = y * currBytes + xOff
                        let diff = max(
                            abs(Int(prevPtr[pPx]) - Int(currPtr[cPx])),
                            max(
                                abs(Int(prevPtr[pPx + 1]) - Int(currPtr[cPx + 1])),
                                abs(Int(prevPtr[pPx + 2]) - Int(currPtr[cPx + 2]))
                            )
                        )
                        if diff <= 4 { staticHits += 1 }

                        let lPx = y * prevBytes + leftOff
                        let luma = (77 * Int(prevPtr[pPx + 2]) + 150 * Int(prevPtr[pPx + 1]) + 29 * Int(prevPtr[pPx])) >> 8
                        let leftLuma = (77 * Int(prevPtr[lPx + 2]) + 150 * Int(prevPtr[lPx + 1]) + 29 * Int(prevPtr[lPx])) >> 8
                        let edge: Int
                        if searchFromRight {
                            let rPx = y * prevBytes + rightOff
                            let rightLuma = (77 * Int(prevPtr[rPx + 2]) + 150 * Int(prevPtr[rPx + 1]) + 29 * Int(prevPtr[rPx])) >> 8
                            edge = abs(luma - rightLuma)
                        } else {
                            edge = abs(luma - leftLuma)
                        }
                        edgeSum += edge
                        if edge >= 4 { edgeRows += 1 }
                    }

                    if staticHits * 100 >= rowCount * 94,
                       edgeRows * 100 >= rowCount * 75,
                       Double(edgeSum) / Double(rowCount) >= 3.5 {
                        foundX = x
                        return
                    }
                }
            }
        }
        return foundX
    }

    static func makeSidebarFillStrip(
        from frame: ScrollFrameBuffer,
        xStart: Int,
        stripWidth: Int,
        yStart: Int,
        yEnd: Int
    ) -> CGImage? {
        guard stripWidth > 0,
              xStart >= 0,
              xStart + stripWidth <= frame.width,
              yEnd > yStart,
              yStart >= 0,
              yEnd <= frame.height
        else { return nil }

        let rowSpan = yEnd - yStart
        let sampleCount = min(64, rowSpan)
        guard sampleCount >= 1 else { return nil }

        var stripData = Data(count: stripWidth * 4)
        var bSamples = [UInt8](repeating: 0, count: sampleCount)
        var gSamples = [UInt8](repeating: 0, count: sampleCount)
        var rSamples = [UInt8](repeating: 0, count: sampleCount)

        frame.bgraData.withUnsafeBytes { srcRaw in
            stripData.withUnsafeMutableBytes { dstRaw in
                guard let srcPtr = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let dstPtr = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return }
                let rowBytes = frame.bytesPerRow
                let mid = sampleCount / 2

                for dx in 0..<stripWidth {
                    let xOff = (xStart + dx) * 4
                    for s in 0..<sampleCount {
                        let y = yStart + (s * rowSpan) / sampleCount
                        let px = y * rowBytes + xOff
                        bSamples[s] = srcPtr[px]
                        gSamples[s] = srcPtr[px + 1]
                        rSamples[s] = srcPtr[px + 2]
                    }
                    bSamples.sort()
                    gSamples.sort()
                    rSamples.sort()
                    let dstPx = dx * 4
                    dstPtr[dstPx] = bSamples[mid]
                    dstPtr[dstPx + 1] = gSamples[mid]
                    dstPtr[dstPx + 2] = rSamples[mid]
                    dstPtr[dstPx + 3] = 255
                }
            }
        }

        guard let provider = CGDataProvider(data: stripData as CFData) else { return nil }
        return CGImage(
            width: stripWidth,
            height: 1,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: stripWidth * 4,
            space: frame.resolvedColorSpace(),
            bitmapInfo: ScrollFrameBuffer.canonicalBitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    static func isEssentiallyIdenticalFullFrame(
        previous: ScrollFrameBuffer,
        current: ScrollFrameBuffer
    ) -> Bool {
        let height = previous.height
        let sigW = previous.signatureWidth
        guard height == current.height, sigW == current.signatureWidth, height > 0, sigW > 0 else {
            return false
        }
        var identicalRows = 0
        previous.rowSignatures.withUnsafeBufferPointer { prevSig in
            current.rowSignatures.withUnsafeBufferPointer { currSig in
                guard let prevBase = prevSig.baseAddress, let currBase = currSig.baseAddress else { return }
                for y in 0..<height {
                    let base = y * sigW
                    let (diffSum, changedSamples) = rowSignatureDiffAndChanged(
                        prev: prevBase.advanced(by: base),
                        curr: currBase.advanced(by: base),
                        sigW: sigW,
                        changeThreshold: 14
                    )
                    if diffSum <= sigW && changedSamples <= 1 {
                        identicalRows += 1
                    }
                }
            }
        }
        return identicalRows * 100 >= height * 99
    }

    static func columnProfiles(
        for buffer: ScrollFrameBuffer,
        activeMinX: Int?,
        activeMaxX: Int?
    ) -> ColumnProfiles {
        let defaultMinX = buffer.marginLeft
        let defaultMaxX = buffer.width - buffer.marginRight
        let cMin = min(max(0, activeMinX ?? defaultMinX), max(0, buffer.width - 2))
        let cMax = min(max(cMin + 1, activeMaxX ?? defaultMaxX), buffer.width)

        if cMin == defaultMinX && cMax == defaultMaxX {
            return ColumnProfiles(
                minX: cMin,
                maxX: cMax,
                sigW: buffer.signatureWidth,
                rowSignatures: buffer.rowSignatures,
                rowEnergy: buffer.rowEnergy,
                rowContrast: buffer.rowContrast
            )
        }

        let span = cMax - cMin
        let sigW = min(64, span)
        var sampleOffsets = [Int](repeating: 0, count: sigW)
        for i in 0..<sigW {
            let col = cMin + (i * span) / sigW
            sampleOffsets[i] = min(max(col, 0), buffer.width - 1) * 4
        }

        let height = buffer.height
        let rowBytes = buffer.bytesPerRow
        var signatures = [UInt8](repeating: 0, count: height * sigW)
        var horizEnergies = [Int32](repeating: 0, count: height)
        var combinedContrast = [Int32](repeating: 0, count: height)

        buffer.bgraData.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var prevRowStart = 0
            for y in 0..<height {
                let rowBase = y * rowBytes
                let sigBase = y * sigW
                var prevLuma = 0
                var hEnergy: Int32 = 0
                var vEnergy: Int32 = 0
                for i in 0..<sigW {
                    let px = rowBase + sampleOffsets[i]
                    let luma = (77 * Int(ptr[px + 2]) + 150 * Int(ptr[px + 1]) + 29 * Int(ptr[px])) >> 8
                    signatures[sigBase + i] = UInt8(clamping: luma)
                    if i > 0 { hEnergy += Int32(abs(luma - prevLuma)) }
                    if y > 0 { vEnergy += Int32(abs(luma - Int(signatures[prevRowStart + i]))) }
                    prevLuma = luma
                }
                horizEnergies[y] = hEnergy
                combinedContrast[y] = hEnergy + vEnergy
                prevRowStart = sigBase
            }
        }

        return ColumnProfiles(
            minX: cMin,
            maxX: cMax,
            sigW: sigW,
            rowSignatures: signatures,
            rowEnergy: horizEnergies,
            rowContrast: combinedContrast
        )
    }

    /// Detects unchanged top/bottom textured chrome regions and near-identical frames.
    public static func detectStickyBounds(
        previous: ScrollFrameBuffer,
        current: ScrollFrameBuffer,
        activeMinX: Int? = nil,
        activeMaxX: Int? = nil
    ) -> ScrollStickyBounds {
        let height = previous.height
        guard height == current.height, previous.width == current.width, height > 0 else {
            return ScrollStickyBounds(stickyTop: 0, stickyBottom: 0, isIdenticalFrame: false)
        }
        let prevProf = columnProfiles(for: previous, activeMinX: activeMinX, activeMaxX: activeMaxX)
        let currProf = columnProfiles(for: current, activeMinX: activeMinX, activeMaxX: activeMaxX)
        return detectStickyBounds(prevProf: prevProf, currProf: currProf, height: height)
    }

    static func detectStickyBounds(
        prevProf: ColumnProfiles,
        currProf: ColumnProfiles,
        height: Int
    ) -> ScrollStickyBounds {
        let sigW = prevProf.sigW
        guard height > 0, sigW > 0, sigW == currProf.sigW else {
            return ScrollStickyBounds(stickyTop: 0, stickyBottom: 0, isIdenticalFrame: false)
        }

        var rowDiffs = [Int](repeating: 0, count: height)
        var rowChanged = [Int](repeating: 0, count: height)
        var staticRows = 0
        prevProf.rowSignatures.withUnsafeBufferPointer { prevSig in
            currProf.rowSignatures.withUnsafeBufferPointer { currSig in
                guard let prevBase = prevSig.baseAddress, let currBase = currSig.baseAddress else { return }
                for y in 0..<height {
                    let base = y * sigW
                    let (diffSum, changedSamples) = rowSignatureDiffAndChanged(
                        prev: prevBase.advanced(by: base),
                        curr: currBase.advanced(by: base),
                        sigW: sigW,
                        changeThreshold: 12
                    )
                    let meanDiff = diffSum / sigW
                    rowDiffs[y] = meanDiff
                    rowChanged[y] = changedSamples
                    if meanDiff <= 2 && changedSamples <= 1 {
                        staticRows += 1
                    }
                }
            }
        }

        if staticRows * 100 >= height * 99 {
            return ScrollStickyBounds(stickyTop: 0, stickyBottom: 0, isIdenticalFrame: true)
        }

        let maxStickyTop = min(height * 35 / 100, 400)
        var lastTexturedTop = 0
        if maxStickyTop > 0 {
            for y in 0..<maxStickyTop {
                guard rowDiffs[y] <= 3 && rowChanged[y] <= 1 else { break }
                if prevProf.rowEnergy[y] >= 120 {
                    lastTexturedTop = y + 1
                }
            }
        }
        var stickyTop = lastTexturedTop >= 12 ? min(lastTexturedTop + 2, maxStickyTop) : 0

        let maxStickyBottom = min(height / 3, 320)
        var firstTexturedBottom = height
        if maxStickyBottom > 0 {
            for offset in 0..<maxStickyBottom {
                let y = height - 1 - offset
                guard rowDiffs[y] <= 3 && rowChanged[y] <= 1 else { break }
                if prevProf.rowEnergy[y] >= 120 {
                    firstTexturedBottom = y
                }
            }
        }
        let rawBottom = height - firstTexturedBottom
        var stickyBottom = rawBottom >= 12 ? min(rawBottom + 2, maxStickyBottom) : 0

        // Ensure a generous dynamic viewport remains for correlation matching.
        let minDynamic = max(64, height / 3)
        if height - stickyTop - stickyBottom < minDynamic {
            let excess = minDynamic - (height - stickyTop - stickyBottom)
            let trimTop = min(stickyTop, excess / 2)
            let trimBottom = min(stickyBottom, excess - trimTop)
            stickyTop -= trimTop
            stickyBottom -= trimBottom
        }

        return ScrollStickyBounds(stickyTop: stickyTop, stickyBottom: stickyBottom, isIdenticalFrame: false)
    }
}
