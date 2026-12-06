import Darwin
import Foundation

/// Zero-dependency pure-Swift streaming GIF89a + LZW encoder with frame-to-frame minimal
/// dirty-rect delta cropping, 15-bit (5-5-5) Median-Cut quantization, and O(1) resident memory.
///
/// Writes the GIF89a header, Netscape 2.0 infinite-loop extension, per-frame Graphic Control
/// Extension, Image Descriptor, 256-entry adaptive Local Color Table, and 12-bit variable-width
/// LZW sub-blocks directly to `outputFD` via `Darwin.write` without retaining previous frames in RAM.
final class StreamingGifWriter {
    struct DirtyRect: Equatable, Sendable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    private struct ColorBox {
        var start: Int
        var end: Int
        var minR: UInt8
        var maxR: UInt8
        var minG: UInt8
        var maxG: UInt8
        var minB: UInt8
        var maxB: UInt8
        var totalPixels: UInt64

        var count: Int { end - start }
        var rangeR: Int { Int(maxR) - Int(minR) }
        var rangeG: Int { Int(maxG) - Int(minG) }
        var rangeB: Int { Int(maxB) - Int(minB) }
        var longestRange: Int { max(rangeR, max(rangeG, rangeB)) }
        var canSplit: Bool { count > 1 && longestRange > 0 }
    }

    private static let maxDimension = 65_535
    private static let maxPixelCount = 4_096 * 4_096
    private static let histogramSize = 32_768
    private static let transparentIndex: UInt8 = 255
    private static let lzwMinCodeSize: UInt8 = 8
    private static let lzwClearCode = 256
    private static let lzwEOICode = 257
    private static let lzwFirstFreeCode = 258
    private static let lzwMaxCodeLimit = 4_096
    private static let lzwHashSize = 8_192
    private static let lzwHashMask = 8_191
    private static let writeBufferFlushThreshold = 64 * 1024

    let width: Int
    let height: Int
    private let outputFD: Int32
    private let frameByteCount: Int

    private(set) var encodedFrameCount = 0
    private(set) var lastDirtyRectForTesting: DirtyRect?
    private(set) var lastUsedTransparencyForTesting = false
    private var isFinished = false

    // Single previous BGRA frame buffer for delta cropping (~4.2 MB at 1280x832).
    private var previousFrameBuffer: [UInt8] = []
    private var hasPreviousFrame = false

    // Reused 15-bit (5-5-5) histogram, Median-Cut scratch, and 32 KB O(1) lookup table.
    private var histogramCounts: [UInt32]
    private var histogramSumR: [UInt32]
    private var histogramSumG: [UInt32]
    private var histogramSumB: [UInt32]
    private var activeBins: [UInt16] = []
    private var rgb555ToIndex: [UInt8]
    private var paletteRGB: [UInt8]
    private var boxes: [ColorBox] = []
    private var axisPixelWeights = [UInt64](repeating: 0, count: 32)
    private var indexBuffer: [UInt8] = []

    // Reused zero-allocation LZW hash table (generation-stamped for O(1) dictionary clear).
    private var lzwHashKey: [UInt32]
    private var lzwHashCode: [UInt16]
    private var lzwHashGen: [UInt32]
    private var lzwGeneration: UInt32 = 1
    private var lzwSubBlock = [UInt8](repeating: 0, count: 255)

    // Buffered output flushed directly to `outputFD` via `Darwin.write`.
    private var writeBuffer: [UInt8] = []

    /// Creates a streaming writer targeting an already-open writable `outputFD`.
    /// The caller retains ownership of `outputFD` and is responsible for closing it.
    init(outputFD: Int32, width: Int, height: Int, loopCount: UInt16 = 0) throws {
        guard outputFD >= 0,
              width >= 1, height >= 1,
              width <= Self.maxDimension, height <= Self.maxDimension
        else {
            throw RecordingError.encoderInitializationFailed
        }
        let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        let (byteCount, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !pixelOverflow, !byteOverflow,
              pixelCount > 0, pixelCount <= Self.maxPixelCount,
              byteCount > 0
        else {
            throw RecordingError.encoderInitializationFailed
        }

        self.outputFD = outputFD
        self.width = width
        self.height = height
        self.frameByteCount = byteCount

        self.histogramCounts = [UInt32](repeating: 0, count: Self.histogramSize)
        self.histogramSumR = [UInt32](repeating: 0, count: Self.histogramSize)
        self.histogramSumG = [UInt32](repeating: 0, count: Self.histogramSize)
        self.histogramSumB = [UInt32](repeating: 0, count: Self.histogramSize)
        self.activeBins.reserveCapacity(4_096)
        self.rgb555ToIndex = [UInt8](repeating: 0, count: Self.histogramSize)
        self.paletteRGB = [UInt8](repeating: 0, count: 256 * 3)
        self.boxes.reserveCapacity(256)

        self.lzwHashKey = [UInt32](repeating: 0, count: Self.lzwHashSize)
        self.lzwHashCode = [UInt16](repeating: 0, count: Self.lzwHashSize)
        self.lzwHashGen = [UInt32](repeating: 0, count: Self.lzwHashSize)
        self.writeBuffer.reserveCapacity(Self.writeBufferFlushThreshold + 4_096)

        try writeHeader(loopCount: loopCount)
    }

    func appendFrame(bgraBytes: [UInt8], delaySeconds: TimeInterval) throws {
        try bgraBytes.withUnsafeBufferPointer { buffer in
            try appendFrame(bgraBytes: buffer, delaySeconds: delaySeconds)
        }
    }

    func appendFrame(bgraBytes: UnsafeBufferPointer<UInt8>, delaySeconds: TimeInterval) throws {
        guard !isFinished, bgraBytes.count >= frameByteCount, let curBase = bgraBytes.baseAddress else {
            throw RecordingError.encoderFinalizeFailed
        }

        let centiseconds = Self.clampedCentiseconds(for: delaySeconds)
        let dirty: DirtyRect
        let useTransparency: Bool

        if !hasPreviousFrame {
            dirty = DirtyRect(x: 0, y: 0, width: width, height: height)
            useTransparency = false
            buildFullFrameHistogram(curBase: curBase)
            quantizeActiveBins(maxColors: 256)
            mapFullFrameIndices(curBase: curBase)
            copyCurrentIntoPrevious(curBase: curBase)
            hasPreviousFrame = true
        } else if let computedDirty = computeDirtyRect(curBase: curBase) {
            dirty = computedDirty
            useTransparency = true
            buildDeltaHistogram(curBase: curBase, dirty: dirty)
            quantizeActiveBins(maxColors: 255)
            mapDeltaFrameIndicesAndUpdatePrevious(curBase: curBase, dirty: dirty)
        } else {
            // Unchanged frame: emit a 1x1 transparent delta frame preserving timing and frame count.
            dirty = DirtyRect(x: 0, y: 0, width: 1, height: 1)
            useTransparency = true
            clearPalette()
            ensureIndexBufferCapacity(1)
            indexBuffer[0] = Self.transparentIndex
        }

        lastDirtyRectForTesting = dirty
        lastUsedTransparencyForTesting = useTransparency

        let pixelCount = dirty.width * dirty.height
        try writeGraphicControlExtension(delayCentiseconds: centiseconds, useTransparency: useTransparency)
        try writeImageDescriptor(dirty: dirty)
        try writeBytes(paletteRGB)
        try writeLZWImageData(pixelCount: pixelCount)

        clearActiveHistogram()
        encodedFrameCount += 1
    }

    func finish() throws {
        guard !isFinished else { return }
        isFinished = true
        writeBuffer.append(0x3B) // GIF89a trailer
        try flushWriteBuffer()
    }

    /// Releases large frame buffers early once encoding finishes or cancels.
    func releaseBuffers() {
        previousFrameBuffer.removeAll(keepingCapacity: false)
        indexBuffer.removeAll(keepingCapacity: false)
        writeBuffer.removeAll(keepingCapacity: false)
        hasPreviousFrame = false
    }

    // MARK: - Header & Block Writing

    private func writeHeader(loopCount: UInt16) throws {
        let w = UInt16(width)
        let h = UInt16(height)
        let header: [UInt8] = [
            0x47, 0x49, 0x46, 0x38, 0x39, 0x61, // "GIF89a"
            UInt8(w & 0xFF), UInt8(w >> 8),
            UInt8(h & 0xFF), UInt8(h >> 8),
            0x70, 0x00, 0x00, // No GCT, 8-bit color resolution, bg=0, aspect=0
            0x21, 0xFF, 0x0B, // Netscape 2.0 Application Extension (loopCount=0 => infinite)
            0x4E, 0x45, 0x54, 0x53, 0x43, 0x41, 0x50, 0x45, 0x32, 0x2E, 0x30,
            0x03, 0x01,
            UInt8(loopCount & 0xFF), UInt8(loopCount >> 8),
            0x00,
        ]
        try writeBytes(header)
    }

    private func writeGraphicControlExtension(delayCentiseconds: UInt16, useTransparency: Bool) throws {
        // Disposal method 1 (Do Not Dispose) = 0x04; transparent flag = bit 0.
        let block: [UInt8] = [
            0x21, 0xF9, 0x04,
            useTransparency ? 0x05 : 0x04,
            UInt8(delayCentiseconds & 0xFF), UInt8(delayCentiseconds >> 8),
            useTransparency ? Self.transparentIndex : 0x00,
            0x00,
        ]
        try writeBytes(block)
    }

    private func writeImageDescriptor(dirty: DirtyRect) throws {
        let left = UInt16(dirty.x)
        let top = UInt16(dirty.y)
        let w = UInt16(dirty.width)
        let h = UInt16(dirty.height)
        let descriptor: [UInt8] = [
            0x2C,
            UInt8(left & 0xFF), UInt8(left >> 8),
            UInt8(top & 0xFF), UInt8(top >> 8),
            UInt8(w & 0xFF), UInt8(w >> 8),
            UInt8(h & 0xFF), UInt8(h >> 8),
            0x87, // Local Color Table present, non-interlaced, 256 entries
        ]
        try writeBytes(descriptor)
    }

    private static func clampedCentiseconds(for delaySeconds: TimeInterval) -> UInt16 {
        guard delaySeconds.isFinite, delaySeconds > 0 else { return 2 }
        return UInt16(max(2, min(65_535, Int((delaySeconds * 100.0).rounded()))))
    }

    // MARK: - Dirty Rect Detection

    private func computeDirtyRect(curBase: UnsafePointer<UInt8>) -> DirtyRect? {
        guard previousFrameBuffer.count == frameByteCount else {
            return DirtyRect(x: 0, y: 0, width: width, height: height)
        }
        let rowBytes = width * 4
        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1

        previousFrameBuffer.withUnsafeBufferPointer { prevBuf in
            guard let prevBase = prevBuf.baseAddress else { return }
            for y in 0..<height {
                let rowOffset = y * rowBytes
                if memcmp(curBase + rowOffset, prevBase + rowOffset, rowBytes) == 0 {
                    continue
                }
                var rowFirstX = -1
                var rowLastX = -1
                var pxOffset = rowOffset
                for x in 0..<width {
                    if curBase[pxOffset] != prevBase[pxOffset]
                        || curBase[pxOffset + 1] != prevBase[pxOffset + 1]
                        || curBase[pxOffset + 2] != prevBase[pxOffset + 2] {
                        if rowFirstX < 0 { rowFirstX = x }
                        rowLastX = x
                    }
                    pxOffset += 4
                }
                if rowFirstX >= 0 {
                    if rowFirstX < minX { minX = rowFirstX }
                    if rowLastX > maxX { maxX = rowLastX }
                    if y < minY { minY = y }
                    maxY = y
                }
            }
        }

        guard maxX >= minX, maxY >= minY else { return nil }
        return DirtyRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    private func copyCurrentIntoPrevious(curBase: UnsafePointer<UInt8>) {
        if previousFrameBuffer.count != frameByteCount {
            previousFrameBuffer = [UInt8](repeating: 0, count: frameByteCount)
        }
        previousFrameBuffer.withUnsafeMutableBytes { dst in
            if let dstBase = dst.baseAddress {
                memcpy(dstBase, curBase, frameByteCount)
            }
        }
    }

    // MARK: - 15-bit (5-5-5) Histogram & Median-Cut Quantization

    @inline(__always)
    private static func rgb555Bin(r: UInt8, g: UInt8, b: UInt8) -> Int {
        (Int(r >> 3) << 10) | (Int(g >> 3) << 5) | Int(b >> 3)
    }

    private func buildFullFrameHistogram(curBase: UnsafePointer<UInt8>) {
        let totalBytes = frameByteCount
        histogramCounts.withUnsafeMutableBufferPointer { countsBuf in
            histogramSumR.withUnsafeMutableBufferPointer { sumRBuf in
                histogramSumG.withUnsafeMutableBufferPointer { sumGBuf in
                    histogramSumB.withUnsafeMutableBufferPointer { sumBBuf in
                        guard let counts = countsBuf.baseAddress,
                              let sumR = sumRBuf.baseAddress,
                              let sumG = sumGBuf.baseAddress,
                              let sumB = sumBBuf.baseAddress
                        else { return }
                        var off = 0
                        while off < totalBytes {
                            let b = curBase[off]
                            let g = curBase[off + 1]
                            let r = curBase[off + 2]
                            let bin = Self.rgb555Bin(r: r, g: g, b: b)
                            if counts[bin] == 0 {
                                activeBins.append(UInt16(bin))
                            }
                            counts[bin] &+= 1
                            sumR[bin] &+= UInt32(r)
                            sumG[bin] &+= UInt32(g)
                            sumB[bin] &+= UInt32(b)
                            off += 4
                        }
                    }
                }
            }
        }
    }

    private func buildDeltaHistogram(curBase: UnsafePointer<UInt8>, dirty: DirtyRect) {
        let rowBytes = width * 4
        let endY = dirty.y + dirty.height
        let startXBytes = dirty.x * 4
        let endXBytes = (dirty.x + dirty.width) * 4

        previousFrameBuffer.withUnsafeBufferPointer { prevBuf in
            guard let prevBase = prevBuf.baseAddress else { return }
            histogramCounts.withUnsafeMutableBufferPointer { countsBuf in
                histogramSumR.withUnsafeMutableBufferPointer { sumRBuf in
                    histogramSumG.withUnsafeMutableBufferPointer { sumGBuf in
                        histogramSumB.withUnsafeMutableBufferPointer { sumBBuf in
                            guard let counts = countsBuf.baseAddress,
                                  let sumR = sumRBuf.baseAddress,
                                  let sumG = sumGBuf.baseAddress,
                                  let sumB = sumBBuf.baseAddress
                            else { return }
                            for y in dirty.y..<endY {
                                let rowOffset = y * rowBytes
                                var off = rowOffset + startXBytes
                                let rowEnd = rowOffset + endXBytes
                                while off < rowEnd {
                                    let b = curBase[off]
                                    let g = curBase[off + 1]
                                    let r = curBase[off + 2]
                                    if b != prevBase[off] || g != prevBase[off + 1] || r != prevBase[off + 2] {
                                        let bin = Self.rgb555Bin(r: r, g: g, b: b)
                                        if counts[bin] == 0 {
                                            activeBins.append(UInt16(bin))
                                        }
                                        counts[bin] &+= 1
                                        sumR[bin] &+= UInt32(r)
                                        sumG[bin] &+= UInt32(g)
                                        sumB[bin] &+= UInt32(b)
                                    }
                                    off += 4
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func clearPalette() {
        paletteRGB.withUnsafeMutableBytes { buf in
            if let base = buf.baseAddress { memset(base, 0, buf.count) }
        }
    }

    private func clearActiveHistogram() {
        histogramCounts.withUnsafeMutableBufferPointer { counts in
            histogramSumR.withUnsafeMutableBufferPointer { sumR in
                histogramSumG.withUnsafeMutableBufferPointer { sumG in
                    histogramSumB.withUnsafeMutableBufferPointer { sumB in
                        for bin in activeBins {
                            let idx = Int(bin)
                            counts[idx] = 0
                            sumR[idx] = 0
                            sumG[idx] = 0
                            sumB[idx] = 0
                        }
                    }
                }
            }
        }
        activeBins.removeAll(keepingCapacity: true)
    }

    private func quantizeActiveBins(maxColors: Int) {
        clearPalette()
        guard !activeBins.isEmpty else { return }

        // Direct 1:1 fast path when unique 5-5-5 bins fit inside the palette budget.
        if activeBins.count <= maxColors {
            for (paletteIdx, bin) in activeBins.enumerated() {
                let idx = Int(bin)
                let count = max(UInt64(1), UInt64(histogramCounts[idx]))
                let pOff = paletteIdx * 3
                paletteRGB[pOff] = UInt8(min(255, (UInt64(histogramSumR[idx]) + count / 2) / count))
                paletteRGB[pOff + 1] = UInt8(min(255, (UInt64(histogramSumG[idx]) + count / 2) / count))
                paletteRGB[pOff + 2] = UInt8(min(255, (UInt64(histogramSumB[idx]) + count / 2) / count))
                rgb555ToIndex[idx] = UInt8(paletteIdx)
            }
            return
        }

        boxes.removeAll(keepingCapacity: true)
        boxes.append(makeColorBox(start: 0, end: activeBins.count))

        while boxes.count < maxColors {
            var bestIdx = -1
            var bestScore: UInt64 = 0
            for i in 0..<boxes.count {
                let box = boxes[i]
                guard box.canSplit else { continue }
                let range = UInt64(box.longestRange)
                let score = range * range * (1 + (box.totalPixels >> 4))
                if score > bestScore {
                    bestScore = score
                    bestIdx = i
                }
            }
            guard bestIdx >= 0 else { break }

            let box = boxes[bestIdx]
            let mid = splitBoxInPlace(box)
            guard mid > box.start, mid < box.end else { break }

            boxes[bestIdx] = makeColorBox(start: box.start, end: mid)
            boxes.append(makeColorBox(start: mid, end: box.end))
        }

        for (paletteIdx, box) in boxes.enumerated() {
            var sumR: UInt64 = 0
            var sumG: UInt64 = 0
            var sumB: UInt64 = 0
            var totalCount: UInt64 = 0
            let indexByte = UInt8(paletteIdx)

            for k in box.start..<box.end {
                let binIdx = Int(activeBins[k])
                sumR &+= UInt64(histogramSumR[binIdx])
                sumG &+= UInt64(histogramSumG[binIdx])
                sumB &+= UInt64(histogramSumB[binIdx])
                totalCount &+= UInt64(histogramCounts[binIdx])
                rgb555ToIndex[binIdx] = indexByte
            }

            let denom = max(UInt64(1), totalCount)
            let pOff = paletteIdx * 3
            paletteRGB[pOff] = UInt8(min(255, (sumR + denom / 2) / denom))
            paletteRGB[pOff + 1] = UInt8(min(255, (sumG + denom / 2) / denom))
            paletteRGB[pOff + 2] = UInt8(min(255, (sumB + denom / 2) / denom))
        }
    }

    private func makeColorBox(start: Int, end: Int) -> ColorBox {
        var minR: UInt8 = 31, maxR: UInt8 = 0
        var minG: UInt8 = 31, maxG: UInt8 = 0
        var minB: UInt8 = 31, maxB: UInt8 = 0
        var totalPixels: UInt64 = 0

        for k in start..<end {
            let bin = Int(activeBins[k])
            let r5 = UInt8((bin >> 10) & 0x1F)
            let g5 = UInt8((bin >> 5) & 0x1F)
            let b5 = UInt8(bin & 0x1F)
            if r5 < minR { minR = r5 }; if r5 > maxR { maxR = r5 }
            if g5 < minG { minG = g5 }; if g5 > maxG { maxG = g5 }
            if b5 < minB { minB = b5 }; if b5 > maxB { maxB = b5 }
            totalPixels &+= UInt64(histogramCounts[bin])
        }
        return ColorBox(
            start: start, end: end,
            minR: minR, maxR: maxR, minG: minG, maxG: maxG, minB: minB, maxB: maxB,
            totalPixels: totalPixels
        )
    }

    @inline(__always)
    private static func channel5(of bin: UInt16, axis: Int) -> Int {
        switch axis {
        case 0: Int((bin >> 10) & 0x1F)
        case 1: Int((bin >> 5) & 0x1F)
        default: Int(bin & 0x1F)
        }
    }

    private func splitBoxInPlace(_ box: ColorBox) -> Int {
        let axis: Int
        let minVal: Int
        let maxVal: Int
        if box.rangeG >= box.rangeR && box.rangeG >= box.rangeB {
            axis = 1; minVal = Int(box.minG); maxVal = Int(box.maxG)
        } else if box.rangeR >= box.rangeB {
            axis = 0; minVal = Int(box.minR); maxVal = Int(box.maxR)
        } else {
            axis = 2; minVal = Int(box.minB); maxVal = Int(box.maxB)
        }

        for v in minVal...maxVal { axisPixelWeights[v] = 0 }
        for k in box.start..<box.end {
            let bin = activeBins[k]
            axisPixelWeights[Self.channel5(of: bin, axis: axis)] &+= UInt64(histogramCounts[Int(bin)])
        }

        var runningPixels: UInt64 = 0
        var splitVal = maxVal
        let halfPixels = box.totalPixels / 2
        for v in minVal..<maxVal {
            runningPixels &+= axisPixelWeights[v]
            if runningPixels >= halfPixels {
                splitVal = v + 1
                break
            }
        }
        splitVal = min(max(splitVal, minVal + 1), maxVal)

        var left = box.start
        var right = box.end - 1
        while left <= right {
            while left <= right && Self.channel5(of: activeBins[left], axis: axis) < splitVal { left += 1 }
            while left <= right && Self.channel5(of: activeBins[right], axis: axis) >= splitVal { right -= 1 }
            if left < right {
                activeBins.swapAt(left, right)
                left += 1
                right -= 1
            }
        }
        return left
    }

    // MARK: - Pixel Index Mapping

    private func ensureIndexBufferCapacity(_ pixelCount: Int) {
        if indexBuffer.count < pixelCount {
            indexBuffer = [UInt8](repeating: 0, count: pixelCount)
        }
    }

    private func mapFullFrameIndices(curBase: UnsafePointer<UInt8>) {
        let totalPixels = width * height
        ensureIndexBufferCapacity(totalPixels)
        rgb555ToIndex.withUnsafeBufferPointer { lutBuf in
            indexBuffer.withUnsafeMutableBufferPointer { dstBuf in
                guard let lut = lutBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                var off = 0
                for p in 0..<totalPixels {
                    let bin = Self.rgb555Bin(r: curBase[off + 2], g: curBase[off + 1], b: curBase[off])
                    dst[p] = lut[bin]
                    off += 4
                }
            }
        }
    }

    private func mapDeltaFrameIndicesAndUpdatePrevious(curBase: UnsafePointer<UInt8>, dirty: DirtyRect) {
        let pixelCount = dirty.width * dirty.height
        ensureIndexBufferCapacity(pixelCount)
        let rowBytes = width * 4
        let endY = dirty.y + dirty.height
        let startXBytes = dirty.x * 4
        let endXBytes = (dirty.x + dirty.width) * 4

        previousFrameBuffer.withUnsafeMutableBufferPointer { prevBuf in
            rgb555ToIndex.withUnsafeBufferPointer { lutBuf in
                indexBuffer.withUnsafeMutableBufferPointer { dstBuf in
                    guard let prev = prevBuf.baseAddress,
                          let lut = lutBuf.baseAddress,
                          let dst = dstBuf.baseAddress
                    else { return }
                    var outIdx = 0
                    for y in dirty.y..<endY {
                        let rowOffset = y * rowBytes
                        var off = rowOffset + startXBytes
                        let rowEnd = rowOffset + endXBytes
                        while off < rowEnd {
                            let b = curBase[off]
                            let g = curBase[off + 1]
                            let r = curBase[off + 2]
                            if b == prev[off] && g == prev[off + 1] && r == prev[off + 2] {
                                dst[outIdx] = Self.transparentIndex
                            } else {
                                dst[outIdx] = lut[Self.rgb555Bin(r: r, g: g, b: b)]
                                prev[off] = b
                                prev[off + 1] = g
                                prev[off + 2] = r
                                prev[off + 3] = curBase[off + 3]
                            }
                            outIdx += 1
                            off += 4
                        }
                    }
                }
            }
        }
    }

    // MARK: - Zero-Allocation Variable-Width GIF89a LZW Compressor

    private func writeLZWImageData(pixelCount: Int) throws {
        guard pixelCount > 0 else { return }
        writeBuffer.append(Self.lzwMinCodeSize)

        var gen = lzwGeneration &+ 1
        if gen == 0 {
            lzwHashGen.withUnsafeMutableBytes { buf in
                if let base = buf.baseAddress { memset(base, 0, buf.count) }
            }
            gen = 1
        }

        var bitBuffer: UInt32 = 0
        var bitCount = 0
        var subBlockCount = 0
        var codeSize = Int(Self.lzwMinCodeSize) + 1 // 9 bits
        var nextCode = Self.lzwFirstFreeCode // 258
        var codeLimit = 1 << codeSize // 512

        var flushError: Error?
        indexBuffer.withUnsafeBufferPointer { idxBuf in
            lzwHashGen.withUnsafeMutableBufferPointer { hashGenBuf in
                lzwHashKey.withUnsafeMutableBufferPointer { hashKeyBuf in
                    lzwHashCode.withUnsafeMutableBufferPointer { hashCodeBuf in
                        lzwSubBlock.withUnsafeMutableBufferPointer { subBuf in
                            guard let idxPtr = idxBuf.baseAddress,
                                  let hGen = hashGenBuf.baseAddress,
                                  let hKey = hashKeyBuf.baseAddress,
                                  let hCode = hashCodeBuf.baseAddress,
                                  let subPtr = subBuf.baseAddress
                            else { return }

                            @inline(__always)
                            func emit(_ code: Int, _ width: Int) -> Bool {
                                bitBuffer |= UInt32(code) << bitCount
                                bitCount += width
                                while bitCount >= 8 {
                                    subPtr[subBlockCount] = UInt8(bitBuffer & 0xFF)
                                    subBlockCount += 1
                                    if subBlockCount == 255 {
                                        writeBuffer.append(255)
                                        writeBuffer.append(contentsOf: UnsafeBufferPointer(start: subPtr, count: 255))
                                        subBlockCount = 0
                                        if writeBuffer.count >= Self.writeBufferFlushThreshold {
                                            do {
                                                try flushWriteBuffer()
                                            } catch {
                                                flushError = error
                                                return false
                                            }
                                        }
                                    }
                                    bitBuffer >>= 8
                                    bitCount -= 8
                                }
                                return true
                            }

                            guard emit(Self.lzwClearCode, codeSize) else { return }

                            var prefix = Int(idxPtr[0])
                            for i in 1..<pixelCount {
                                let suffix = Int(idxPtr[i])
                                let key = (UInt32(prefix) << 8) | UInt32(suffix)
                                var slot = Int(((key &* 2_654_435_761) >> 19) & UInt32(Self.lzwHashMask))

                                var foundCode = -1
                                while hGen[slot] == gen {
                                    if hKey[slot] == key {
                                        foundCode = Int(hCode[slot])
                                        break
                                    }
                                    slot = (slot + 1) & Self.lzwHashMask
                                }

                                if foundCode >= 0 {
                                    prefix = foundCode
                                } else {
                                    guard emit(prefix, codeSize) else { return }
                                    if nextCode < Self.lzwMaxCodeLimit {
                                        if nextCode == codeLimit && codeSize < 12 {
                                            codeSize += 1
                                            codeLimit = 1 << codeSize
                                        }
                                        hGen[slot] = gen
                                        hKey[slot] = key
                                        hCode[slot] = UInt16(nextCode)
                                        nextCode += 1
                                    } else {
                                        guard emit(Self.lzwClearCode, codeSize) else { return }
                                        gen &+= 1
                                        if gen == 0 {
                                            memset(hGen, 0, Self.lzwHashSize * MemoryLayout<UInt32>.stride)
                                            gen = 1
                                        }
                                        codeSize = Int(Self.lzwMinCodeSize) + 1
                                        nextCode = Self.lzwFirstFreeCode
                                        codeLimit = 1 << codeSize
                                    }
                                    prefix = suffix
                                }
                            }

                            guard emit(prefix, codeSize) else { return }
                            if nextCode == codeLimit && codeSize < 12 {
                                codeSize += 1
                            }
                            guard emit(Self.lzwEOICode, codeSize) else { return }

                            if bitCount > 0 {
                                subPtr[subBlockCount] = UInt8(bitBuffer & 0xFF)
                                subBlockCount += 1
                            }
                            if subBlockCount > 0 {
                                writeBuffer.append(UInt8(subBlockCount))
                                writeBuffer.append(contentsOf: UnsafeBufferPointer(start: subPtr, count: subBlockCount))
                            }
                        }
                    }
                }
            }
        }

        lzwGeneration = gen
        if let flushError {
            throw flushError
        }
        writeBuffer.append(0x00) // Image data block terminator
        if writeBuffer.count >= Self.writeBufferFlushThreshold {
            try flushWriteBuffer()
        }
    }

    // MARK: - Direct POSIX Output Buffer

    private func writeBytes(_ bytes: [UInt8]) throws {
        writeBuffer.append(contentsOf: bytes)
        if writeBuffer.count >= Self.writeBufferFlushThreshold {
            try flushWriteBuffer()
        }
    }

    private func flushWriteBuffer() throws {
        guard !writeBuffer.isEmpty else { return }
        let total = writeBuffer.count
        var writeErrno: Int32 = 0
        let ok = writeBuffer.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            while written < total {
                let n = Darwin.write(outputFD, base.advanced(by: written), total - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeErrno = errno != 0 ? errno : EIO
                    return false
                }
            }
            return true
        }
        writeBuffer.removeAll(keepingCapacity: true)
        guard ok else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(writeErrno))
        }
    }
}
