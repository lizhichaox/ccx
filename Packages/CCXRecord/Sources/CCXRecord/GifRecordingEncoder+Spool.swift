import Accelerate
import CoreGraphics
import CoreVideo
import Darwin
import Foundation

extension GifRecordingEncoder {
    static func validateBGRAPixelBuffer(_ pixelBuffer: CVPixelBuffer) -> (width: Int, height: Int, bytesPerRow: Int)? {
        guard !CVPixelBufferIsPlanar(pixelBuffer),
              CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA
        else {
            return nil
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0,
              width <= Self.maxSourcePixelDimension,
              height <= Self.maxSourcePixelDimension
        else {
            return nil
        }
        let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, bytesPerRow >= rowBytes else { return nil }
        let (lastRowOffset, offsetOverflow) = (height - 1).multipliedReportingOverflow(by: bytesPerRow)
        let (minRequiredBytes, totalOverflow) = lastRowOffset.addingReportingOverflow(rowBytes)
        guard !offsetOverflow, !totalOverflow, minRequiredBytes > 0 else { return nil }
        let dataSize = CVPixelBufferGetDataSize(pixelBuffer)
        guard dataSize == 0 || dataSize >= minRequiredBytes else { return nil }
        return (width, height, bytesPerRow)
    }

    func ensureScaleContext() -> CGContext? {
        if let lazyScaleContext { return lazyScaleContext }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth * 4,
            space: rgbColorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        context.interpolationQuality = .high
        lazyScaleContext = context
        return context
    }

    func ensureCurrentFrameBuffer() -> Bool {
        if currentFrameBuffer.count != frameByteCount {
            currentFrameBuffer = [UInt8](repeating: 0, count: frameByteCount)
        }
        return currentFrameBuffer.count == frameByteCount
    }

    func copyTightBGRAIntoCurrentBuffer(
        baseAddress: UnsafeMutableRawPointer,
        width: Int,
        height: Int,
        srcBytesPerRow: Int
    ) -> Bool {
        let dstBytesPerRow = width * 4
        guard ensureCurrentFrameBuffer(), srcBytesPerRow >= dstBytesPerRow else { return false }
        let srcPtr = baseAddress.assumingMemoryBound(to: UInt8.self)
        return currentFrameBuffer.withUnsafeMutableBytes { raw -> Bool in
            guard let dstPtr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            if srcBytesPerRow == dstBytesPerRow {
                memcpy(dstPtr, srcPtr, frameByteCount)
            } else {
                for y in 0..<height {
                    memcpy(dstPtr + y * dstBytesPerRow, srcPtr + y * srcBytesPerRow, dstBytesPerRow)
                }
            }
            return true
        }
    }

    func scaleBGRAIntoCurrentBuffer(
        baseAddress: UnsafeMutableRawPointer,
        srcWidth: Int,
        srcHeight: Int,
        srcBytesPerRow: Int
    ) -> Bool {
        let dstBytesPerRow = targetWidth * 4
        guard ensureCurrentFrameBuffer() else { return false }
        return currentFrameBuffer.withUnsafeMutableBytes { raw -> Bool in
            guard let dstPtr = raw.baseAddress else { return false }
            var srcBuf = vImage_Buffer(
                data: baseAddress,
                height: vImagePixelCount(srcHeight),
                width: vImagePixelCount(srcWidth),
                rowBytes: srcBytesPerRow
            )
            var dstBuf = vImage_Buffer(
                data: dstPtr,
                height: vImagePixelCount(targetHeight),
                width: vImagePixelCount(targetWidth),
                rowBytes: dstBytesPerRow
            )
            return vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError
        }
    }

    func writeCurrentBufferToSpool() -> Int64? {
        guard spoolFD >= 0, currentFrameBuffer.count == frameByteCount else { return nil }
        let startOffset = nextSpoolOffset
        var totalWritten = 0
        var writeErrno: Int32 = 0
        let succeeded: Bool
        if let simulatedErrno = gate.withLock({ $0.simulatedSpoolWriteErrnoForTesting }) {
            writeErrno = simulatedErrno
            succeeded = false
        } else {
            succeeded = currentFrameBuffer.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                while totalWritten < frameByteCount {
                    let n = Darwin.write(spoolFD, base.advanced(by: totalWritten), frameByteCount - totalWritten)
                    if n > 0 {
                        totalWritten += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        writeErrno = errno != 0 ? errno : EIO
                        return false
                    }
                }
                return true
            }
        }
        guard succeeded else {
            let failure = NSError(domain: NSPOSIXErrorDomain, code: Int(writeErrno))
            spoolWriteError = failure
            let errorCallback: (@Sendable (Error) -> Void)? = gate.withLock { state in
                state.isAcceptingInput = false
                state.items.removeAll { item in
                    switch item {
                    case .video, .image: true
                    case .pause, .resume: false
                    }
                }
                state.pendingVideoCount = 0
                state.pendingImageCount = 0
                guard !state.didReportError, !state.isCancelled else { return nil }
                state.didReportError = true
                return state.onError
            }
            errorCallback?(failure)
            return nil
        }
        nextSpoolOffset += Int64(frameByteCount)
        return startOffset
    }

    func readSpooledFrameIntoCurrentBuffer(atOffset offset: Int64) -> Bool {
        guard spoolFD >= 0, currentFrameBuffer.count == frameByteCount else { return false }
        var readErrno: Int32 = 0
        let succeeded = currentFrameBuffer.withUnsafeMutableBytes { raw -> Bool in
            guard let dstPtr = raw.baseAddress else { return false }
            var totalRead = 0
            while totalRead < frameByteCount {
                let n = Darwin.pread(
                    spoolFD,
                    dstPtr.advanced(by: totalRead),
                    frameByteCount - totalRead,
                    offset + Int64(totalRead)
                )
                if n > 0 {
                    totalRead += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    readErrno = n < 0 && errno != 0 ? errno : EIO
                    return false
                }
            }
            return true
        }
        if !succeeded {
            spoolWriteError = NSError(domain: NSPOSIXErrorDomain, code: Int(readErrno))
        }
        return succeeded
    }

    func computeBGRAFingerprint(
        baseAddress: UnsafeMutableRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        into buffer: inout [UInt8]
    ) {
        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
        let grid = Self.fingerprintGrid
        let expectedCount = grid * grid * 3
        if buffer.count != expectedCount {
            buffer = [UInt8](repeating: 0, count: expectedCount)
        }
        buffer.withUnsafeMutableBufferPointer { dst in
            var writeIndex = 0
            for gy in 0..<grid {
                let y = min(height - 1, (gy * height) / grid)
                let rowOffset = y * bytesPerRow
                for gx in 0..<grid {
                    let x = min(width - 1, (gx * width) / grid)
                    let idx = rowOffset + x * 4
                    dst[writeIndex] = bytes[idx + 2]
                    dst[writeIndex + 1] = bytes[idx + 1]
                    dst[writeIndex + 2] = bytes[idx]
                    writeIndex += 3
                }
            }
        }
    }

    static func areFingerprintsNearlyIdentical(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return false }
        var totalDiff = 0
        lhs.withUnsafeBufferPointer { lBuf in
            rhs.withUnsafeBufferPointer { rBuf in
                guard let lBase = lBuf.baseAddress, let rBase = rBuf.baseAddress else { return }
                for idx in 0..<lBuf.count {
                    totalDiff += abs(Int(lBase[idx]) - Int(rBase[idx]))
                }
            }
        }
        return Double(totalDiff) / Double(lhs.count) <= identicalMeanChannelDelta
    }

    // MARK: - Testing Diagnostics

    func debugSpoolDescriptorInfo() async -> (isOpen: Bool, permissions: mode_t, linkCount: Int) {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, self.spoolFD >= 0 else {
                    continuation.resume(returning: (false, 0, 0))
                    return
                }
                var st = stat()
                guard fstat(self.spoolFD, &st) == 0 else {
                    continuation.resume(returning: (false, 0, 0))
                    return
                }
                continuation.resume(returning: (true, st.st_mode & 0o777, Int(st.st_nlink)))
            }
        }
    }

    func debugMaterializedFrameCount() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(returning: self?.materializedFrameCount ?? 0)
            }
        }
    }

    func debugIsDestinationReleased() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(returning: self?.activeWriter == nil && (self?.currentFrameBuffer.isEmpty ?? true))
            }
        }
    }

    func debugHasAllocatedScaleContext() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(returning: self?.lazyScaleContext != nil)
            }
        }
    }
}
