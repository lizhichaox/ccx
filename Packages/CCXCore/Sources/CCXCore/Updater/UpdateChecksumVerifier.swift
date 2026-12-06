import CryptoKit
import Darwin
import Foundation

/// Parses `SHA256SUMS.txt` manifests and verifies downloaded files in bounded streaming chunks.
public enum AppUpdateChecksumVerifier {
    private static let readChunkSize = 64 * 1024

    /// Returns `true` if `hex` consists of exactly 64 ASCII hexadecimal characters.
    public static func isValidSHA256Hex(_ hex: String) -> Bool {
        guard hex.utf8.count == 64 else { return false }
        return hex.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 48 && v <= 57) || (v >= 65 && v <= 70) || (v >= 97 && v <= 102)
        }
    }

    /// Extracts the expected lowercase 64-character SHA-256 hex digest for `assetName`
    /// from a `shasum -a 256` formatted checksum file. Fails closed (`nil`) if the
    /// manifest contains conflicting digests for the same asset name.
    public static func parseExpectedSHA256(forAssetName assetName: String, from checksumsText: String) -> String? {
        guard !assetName.isEmpty else { return nil }

        var matchedDigest: String?
        for rawLine in checksumsText.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }

            guard let separatorIndex = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
                continue
            }
            let hashToken = String(line[..<separatorIndex])
            guard isValidSHA256Hex(hashToken) else { continue }

            var remainder = String(line[separatorIndex...]).trimmingCharacters(in: .whitespaces)
            if remainder.hasPrefix("*") {
                remainder.removeFirst()
            }
            if remainder.hasPrefix("./") {
                remainder.removeFirst(2)
            }
            if remainder == assetName {
                let normalized = hashToken.lowercased()
                if let existing = matchedDigest, existing != normalized {
                    return nil
                }
                matchedDigest = normalized
            }
        }
        return matchedDigest
    }

    /// Computes the lowercase SHA-256 hex digest of a regular, non-symlink file in 64 KB chunks.
    public static func sha256Hex(ofFileAt fileURL: URL) throws -> String {
        let path = PrivateFileSecurity.normalizedPath(fileURL.path)
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw AppUpdateError.checksumMismatch
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw AppUpdateError.checksumMismatch
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: readChunkSize)

        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer in
                Darwin.read(fd, rawBuffer.baseAddress, rawBuffer.count)
            }
            if bytesRead > 0 {
                buffer.withUnsafeBytes { rawBuffer in
                    let slice = UnsafeRawBufferPointer(rebasing: rawBuffer.prefix(bytesRead))
                    hasher.update(bufferPointer: slice)
                }
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw AppUpdateError.checksumMismatch
            }
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Verifies that the file at `fileURL` matches `expectedHex`, throwing `.checksumMismatch` otherwise.
    public static func verifyFile(at fileURL: URL, expectedHex: String) throws {
        let normalizedExpected = expectedHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidSHA256Hex(normalizedExpected) else {
            throw AppUpdateError.checksumMismatch
        }

        let actualHex = try sha256Hex(ofFileAt: fileURL)
        guard constantTimeEqual(actualHex, normalizedExpected) else {
            throw AppUpdateError.checksumMismatch
        }
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBytes = Array(lhs.utf8)
        let rhsBytes = Array(rhs.utf8)
        guard lhsBytes.count == rhsBytes.count else { return false }
        var diff: UInt8 = 0
        for index in lhsBytes.indices {
            diff |= lhsBytes[index] ^ rhsBytes[index]
        }
        return diff == 0
    }
}

/// Verifies detached base64-encoded Ed25519 signatures (`SHA256SUMS.txt.sig`) over raw
/// `SHA256SUMS.txt` bytes using `CryptoKit.Curve25519.Signing.PublicKey`.
public enum AppUpdateManifestVerifier {
    public static let maxSignatureBytes = 4_096
    public static let expectedPublicKeyLength = 32
    public static let expectedSignatureLength = 64

    /// Decodes a base64-encoded 32-byte raw Ed25519 public key.
    public static func decodePublicKey(base64: String) throws -> Curve25519.Signing.PublicKey {
        let trimmed = base64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let rawKey = Data(base64Encoded: trimmed),
              rawKey.count == expectedPublicKeyLength,
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: rawKey)
        else {
            throw AppUpdateError.manifestSignatureInvalid
        }
        return publicKey
    }

    /// Decodes a base64-encoded 64-byte detached Ed25519 signature from `SHA256SUMS.txt.sig` bytes.
    public static func decodeSignature(from signatureData: Data) throws -> Data {
        guard !signatureData.isEmpty,
              signatureData.count <= maxSignatureBytes,
              let rawText = String(data: signatureData, encoding: .utf8)
        else {
            throw AppUpdateError.manifestSignatureInvalid
        }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let rawSignature = Data(base64Encoded: trimmed),
              rawSignature.count == expectedSignatureLength
        else {
            throw AppUpdateError.manifestSignatureInvalid
        }
        return rawSignature
    }

    /// Verifies that `signatureData` (base64 Ed25519 signature) is valid for `manifestData`
    /// under the configured base64 Ed25519 `publicKeyBase64`, failing closed on any mismatch or
    /// malformed key/signature encoding.
    public static func verifyDetachedSignature(
        manifestData: Data,
        signatureData: Data,
        publicKeyBase64: String
    ) throws {
        guard !manifestData.isEmpty else {
            throw AppUpdateError.manifestSignatureInvalid
        }
        let publicKey = try decodePublicKey(base64: publicKeyBase64)
        let signature = try decodeSignature(from: signatureData)
        guard publicKey.isValidSignature(signature, for: manifestData) else {
            throw AppUpdateError.manifestSignatureInvalid
        }
    }

    /// Convenience overload accepting a base64 signature string directly.
    public static func verifyDetachedSignature(
        manifestData: Data,
        signatureBase64: String,
        publicKeyBase64: String
    ) throws {
        try verifyDetachedSignature(
            manifestData: manifestData,
            signatureData: Data(signatureBase64.utf8),
            publicKeyBase64: publicKeyBase64
        )
    }
}
