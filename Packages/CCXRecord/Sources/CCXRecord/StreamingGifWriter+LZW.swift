import Darwin
import Foundation

extension StreamingGifWriter {
    // MARK: - Zero-Allocation Variable-Width GIF89a LZW Compressor

    func writeLZWImageData(pixelCount: Int) throws {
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

    func writeBytes(_ bytes: [UInt8]) throws {
        writeBuffer.append(contentsOf: bytes)
        if writeBuffer.count >= Self.writeBufferFlushThreshold {
            try flushWriteBuffer()
        }
    }

    func flushWriteBuffer() throws {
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
