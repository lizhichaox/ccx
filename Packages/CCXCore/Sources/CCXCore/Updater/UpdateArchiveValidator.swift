import Darwin
import Foundation

/// Zero-dependency ZIP Central Directory validator invoked before `/usr/bin/ditto` to fail closed
/// on decompression bombs, path traversal, symlinks/special files, setuid/setgid bits, and
/// unexpected archive roots.
public enum AppUpdateArchiveValidator {
    public static let maxZipEntries = 2_000
    public static let maxExtractedBytes: UInt64 = 250 * 1024 * 1024
    public static let maxCentralDirectoryBytes: UInt64 = 4 * 1024 * 1024

    private static let eocdSignature: UInt32 = 0x0605_4B50
    private static let centralDirSignature: UInt32 = 0x0201_4B50
    private static let localFileHeaderSignature: UInt32 = 0x0403_4B50
    private static let eocdMinSize = 22
    private static let maxEOCDSearchBytes: UInt64 = 65_557 // 22 + 65,535 max comment
    private static let centralDirHeaderMinSize = 46
    private static let localFileHeaderMinSize = 30
    private static let zip64ExtraHeaderID: UInt16 = 0x0001

    /// Validates the ZIP archive at `zipURL` via `O_NOFOLLOW`, `fstat`, and bounded `pread`
    /// over its End of Central Directory and Central Directory File Headers.
    public static func validateZipArchive(at zipURL: URL) throws {
        let uid = Darwin.getuid()
        let path = PrivateFileSecurity.normalizedPath(zipURL.path)
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw AppUpdateError.extractionFailed
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == uid
        else {
            throw AppUpdateError.extractionFailed
        }

        guard st.st_size > Int64(eocdMinSize) else {
            throw AppUpdateError.extractionFailed
        }
        guard st.st_size <= GitHubReleaseParser.maxArchiveBytes else {
            throw AppUpdateError.responseTooLarge
        }

        let fileSize = UInt64(st.st_size)
        let tailLength = Int(min(fileSize, maxEOCDSearchBytes))
        let tailStartOffset = fileSize - UInt64(tailLength)
        let tailBytes = try readExact(from: fd, offset: tailStartOffset, count: tailLength)

        var foundEOCDIndex: Int?
        var foundEOCDOffset: UInt64 = 0
        var idx = tailLength - eocdMinSize
        while idx >= 0 {
            if readUInt32LE(tailBytes, at: idx) == eocdSignature {
                let commentLen = UInt64(readUInt16LE(tailBytes, at: idx + 20))
                let candidateOffset = tailStartOffset + UInt64(idx)
                let (expectedEnd, endOverflow) = candidateOffset.addingReportingOverflow(
                    UInt64(eocdMinSize) + commentLen
                )
                if !endOverflow && expectedEnd == fileSize {
                    foundEOCDIndex = idx
                    foundEOCDOffset = candidateOffset
                    break
                }
            }
            idx -= 1
        }

        guard let eocdIndex = foundEOCDIndex else {
            throw AppUpdateError.extractionFailed
        }

        let diskNumber = readUInt16LE(tailBytes, at: eocdIndex + 4)
        let cdStartDisk = readUInt16LE(tailBytes, at: eocdIndex + 6)
        let entriesOnDisk = readUInt16LE(tailBytes, at: eocdIndex + 8)
        let totalEntries = readUInt16LE(tailBytes, at: eocdIndex + 10)
        let cdSize = readUInt32LE(tailBytes, at: eocdIndex + 12)
        let cdOffset = readUInt32LE(tailBytes, at: eocdIndex + 16)

        guard diskNumber == 0,
              cdStartDisk == 0,
              totalEntries > 0,
              entriesOnDisk == totalEntries,
              totalEntries != 0xFFFF,
              cdSize != 0xFFFF_FFFF,
              cdOffset != 0xFFFF_FFFF,
              Int(totalEntries) <= maxZipEntries
        else {
            throw AppUpdateError.extractionFailed
        }

        let cdOffset64 = UInt64(cdOffset)
        let cdSize64 = UInt64(cdSize)
        let (cdEndOffset, cdOverflow) = cdOffset64.addingReportingOverflow(cdSize64)
        guard !cdOverflow,
              cdSize64 > 0,
              cdSize64 <= maxCentralDirectoryBytes,
              cdEndOffset <= foundEOCDOffset,
              cdSize64 <= UInt64(Int.max)
        else {
            throw AppUpdateError.extractionFailed
        }

        let cdBytes = try readExact(from: fd, offset: cdOffset64, count: Int(cdSize64))
        var cursor = 0
        var totalUncompressedBytes: UInt64 = 0
        var hasCCXAppEntry = false
        var seenNormalizedPaths: Set<String> = []
        seenNormalizedPaths.reserveCapacity(Int(totalEntries))

        for _ in 0..<Int(totalEntries) {
            guard cdBytes.count - cursor >= centralDirHeaderMinSize else {
                throw AppUpdateError.extractionFailed
            }
            guard readUInt32LE(cdBytes, at: cursor) == centralDirSignature else {
                throw AppUpdateError.extractionFailed
            }

            let versionMadeBy = readUInt16LE(cdBytes, at: cursor + 4)
            let generalPurposeFlags = readUInt16LE(cdBytes, at: cursor + 8)
            let compressionMethod = readUInt16LE(cdBytes, at: cursor + 10)
            let compressedSize = readUInt32LE(cdBytes, at: cursor + 20)
            let uncompressedSize = readUInt32LE(cdBytes, at: cursor + 24)
            let nameLen = Int(readUInt16LE(cdBytes, at: cursor + 28))
            let extraLen = Int(readUInt16LE(cdBytes, at: cursor + 30))
            let commentLen = Int(readUInt16LE(cdBytes, at: cursor + 32))
            let diskNumberStart = readUInt16LE(cdBytes, at: cursor + 34)
            let externalAttrs = readUInt32LE(cdBytes, at: cursor + 38)
            let localHeaderOffset = readUInt32LE(cdBytes, at: cursor + 42)

            guard diskNumberStart == 0,
                  (generalPurposeFlags & 0x0001) == 0,
                  compressionMethod == 0 || compressionMethod == 8,
                  compressedSize != 0xFFFF_FFFF,
                  uncompressedSize != 0xFFFF_FFFF,
                  localHeaderOffset != 0xFFFF_FFFF
            else {
                throw AppUpdateError.extractionFailed
            }

            let entryHeaderTotal = centralDirHeaderMinSize + nameLen + extraLen + commentLen
            guard entryHeaderTotal <= cdBytes.count - cursor else {
                throw AppUpdateError.extractionFailed
            }

            let (nextTotal, sizeOverflow) = totalUncompressedBytes.addingReportingOverflow(UInt64(uncompressedSize))
            if sizeOverflow || nextTotal > maxExtractedBytes {
                throw AppUpdateError.responseTooLarge
            }
            totalUncompressedBytes = nextTotal

            // Stored (uncompressed) entries must declare matching compressed and uncompressed byte lengths.
            if compressionMethod == 0 && compressedSize != uncompressedSize {
                throw AppUpdateError.extractionFailed
            }

            guard nameLen > 0 else {
                throw AppUpdateError.extractionFailed
            }
            let nameStart = cursor + centralDirHeaderMinSize
            let nameEnd = nameStart + nameLen
            let nameSlice = cdBytes[nameStart..<nameEnd]
            let extraStart = nameEnd
            let extraEnd = extraStart + extraLen
            guard !containsZip64ExtraField(cdBytes[extraStart..<extraEnd]) else {
                throw AppUpdateError.extractionFailed
            }
            guard !nameSlice.contains(0),
                  let entryName = String(bytes: nameSlice, encoding: .utf8),
                  !entryName.contains("\0"),
                  !entryName.contains("\\"),
                  !entryName.hasPrefix("/"),
                  !entryName.contains("//")
            else {
                throw AppUpdateError.extractionFailed
            }

            let components = entryName.split(separator: "/", omittingEmptySubsequences: true)
            guard !components.isEmpty else {
                throw AppUpdateError.extractionFailed
            }
            for component in components {
                if component == "." || component == ".." {
                    throw AppUpdateError.extractionFailed
                }
            }

            guard entryName == "CCX.app"
                || entryName.hasPrefix("CCX.app/")
            else {
                throw AppUpdateError.extractionFailed
            }
            if entryName.hasPrefix("CCX.app/") {
                hasCCXAppEntry = true
            }

            // Reject duplicate or case-colliding paths (macOS APFS is case-insensitive by default)
            // to prevent ZIP entry shadowing / parser-differential overwrites.
            let normalizedEntryKey = PrivateFileSecurity.normalizedPath(entryName).lowercased()
            guard seenNormalizedPaths.insert(normalizedEntryKey).inserted else {
                throw AppUpdateError.extractionFailed
            }

            let hostOS = versionMadeBy >> 8
            let mode = UInt16((externalAttrs >> 16) & 0xFFFF)
            if hostOS == 3 || hostOS == 19 || mode != 0 {
                if (mode & 0o6000) != 0 {
                    throw AppUpdateError.extractionFailed
                }
                let fileType = mode & UInt16(S_IFMT)
                guard fileType == 0
                    || fileType == UInt16(S_IFREG)
                    || fileType == UInt16(S_IFDIR)
                else {
                    throw AppUpdateError.extractionFailed
                }
            }

            // Cross-validate the Local File Header to prevent Central Directory / LFH parser differentials.
            let localOffset64 = UInt64(localHeaderOffset)
            let (lfhFixedEnd, lfhFixedOverflow) = localOffset64.addingReportingOverflow(UInt64(localFileHeaderMinSize))
            guard !lfhFixedOverflow, lfhFixedEnd <= cdOffset64 else {
                throw AppUpdateError.extractionFailed
            }
            let lfhBytes = try readExact(from: fd, offset: localOffset64, count: localFileHeaderMinSize)
            guard readUInt32LE(lfhBytes, at: 0) == localFileHeaderSignature else {
                throw AppUpdateError.extractionFailed
            }
            let lfhFlags = readUInt16LE(lfhBytes, at: 6)
            let lfhMethod = readUInt16LE(lfhBytes, at: 8)
            let lfhCompressedSize = readUInt32LE(lfhBytes, at: 18)
            let lfhUncompressedSize = readUInt32LE(lfhBytes, at: 22)
            let lfhNameLen = Int(readUInt16LE(lfhBytes, at: 26))
            let lfhExtraLen = Int(readUInt16LE(lfhBytes, at: 28))

            guard (lfhFlags & 0x0001) == 0,
                  lfhMethod == compressionMethod,
                  lfhNameLen == nameLen,
                  lfhCompressedSize != 0xFFFF_FFFF,
                  lfhUncompressedSize != 0xFFFF_FFFF
            else {
                throw AppUpdateError.extractionFailed
            }

            let usesDataDescriptor = (lfhFlags & 0x0008) != 0
            if usesDataDescriptor {
                let sizesZeroed = (lfhCompressedSize == 0 && lfhUncompressedSize == 0)
                let sizesMatch = (lfhCompressedSize == compressedSize && lfhUncompressedSize == uncompressedSize)
                guard sizesZeroed || sizesMatch else {
                    throw AppUpdateError.extractionFailed
                }
            } else {
                guard lfhCompressedSize == compressedSize, lfhUncompressedSize == uncompressedSize else {
                    throw AppUpdateError.extractionFailed
                }
            }

            let lfhVarLen = lfhNameLen + lfhExtraLen
            let (lfhVarEnd, lfhVarOverflow) = lfhFixedEnd.addingReportingOverflow(UInt64(lfhVarLen))
            let (lfhDataEnd, lfhDataOverflow) = lfhVarEnd.addingReportingOverflow(UInt64(compressedSize))
            guard !lfhVarOverflow, !lfhDataOverflow, lfhDataEnd <= cdOffset64 else {
                throw AppUpdateError.extractionFailed
            }

            let lfhVarBytes = try readExact(from: fd, offset: lfhFixedEnd, count: lfhVarLen)
            let lfhNameSlice = lfhVarBytes[0..<lfhNameLen]
            let lfhExtraSlice = lfhVarBytes[lfhNameLen..<lfhVarLen]
            guard lfhNameSlice.elementsEqual(nameSlice),
                  !containsZip64ExtraField(lfhExtraSlice)
            else {
                throw AppUpdateError.extractionFailed
            }

            cursor += entryHeaderTotal
        }

        guard cursor == cdBytes.count, hasCCXAppEntry else {
            throw AppUpdateError.extractionFailed
        }
    }

    private static func containsZip64ExtraField(_ bytes: ArraySlice<UInt8>) -> Bool {
        var idx = bytes.startIndex
        while idx < bytes.endIndex {
            guard bytes.endIndex - idx >= 4 else { return true }
            let headerID = UInt16(bytes[idx]) | (UInt16(bytes[idx + 1]) << 8)
            let dataSize = Int(UInt16(bytes[idx + 2]) | (UInt16(bytes[idx + 3]) << 8))
            if headerID == zip64ExtraHeaderID {
                return true
            }
            let nextIdx = idx + 4 + dataSize
            guard nextIdx <= bytes.endIndex else { return true }
            idx = nextIdx
        }
        return false
    }

    private static func readExact(from fd: Int32, offset: UInt64, count: Int) throws -> [UInt8] {
        guard count >= 0 else {
            throw AppUpdateError.extractionFailed
        }
        let (endOffset, overflow) = offset.addingReportingOverflow(UInt64(count))
        guard !overflow, endOffset <= UInt64(Int64.max) else {
            throw AppUpdateError.extractionFailed
        }
        var buffer = [UInt8](repeating: 0, count: count)
        var totalRead = 0
        while totalRead < count {
            let currentOffset = off_t(offset) + off_t(totalRead)
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let base = rawBuffer.baseAddress else { return -1 }
                return Darwin.pread(fd, base.advanced(by: totalRead), count - totalRead, currentOffset)
            }
            if bytesRead > 0 {
                totalRead += bytesRead
            } else if bytesRead == 0 {
                throw AppUpdateError.extractionFailed
            } else if errno == EINTR {
                continue
            } else {
                throw AppUpdateError.extractionFailed
            }
        }
        return buffer
    }

    private static func readUInt16LE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
