import Foundation

// MARK: - Semantic Version

/// Strict two- or three-component semantic version (`major.minor[.patch]`) used for CCX releases.
///
/// Prerelease (`-`) and build metadata (`+`) suffixes are intentionally rejected so the updater
/// only promotes stable public releases.
public struct AppSemanticVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Parses a version string such as `"0.5.0"`, `"v0.5.0"`, or `"V1.2"`.
    ///
    /// Returns `nil` for empty strings, prerelease/build tags (`-`, `+`), non-ASCII digits,
    /// negative components, or fewer than 2 / more than 3 dot-separated numeric segments.
    public init?(parsing raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.first == "v" || trimmed.first == "V" {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.contains("-"), !trimmed.contains("+") else { return nil }

        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }

        var numbers: [Int] = []
        numbers.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty,
                  part.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
                  let value = Int(part),
                  value >= 0
            else {
                return nil
            }
            numbers.append(value)
        }

        self.major = numbers[0]
        self.minor = numbers[1]
        self.patch = numbers.count == 3 ? numbers[2] : 0
    }

    public var description: String {
        "\(major).\(minor).\(patch)"
    }

    public static func < (lhs: AppSemanticVersion, rhs: AppSemanticVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

// MARK: - Release Models & Errors

/// Verified metadata for a downloadable GitHub Release of CCX.
public struct AppReleaseInfo: Equatable, Sendable {
    public static let maxReleaseNotesLength = 4096

    public let version: AppSemanticVersion
    public let tagName: String
    public let releaseURL: URL
    public let zipAssetName: String
    public let zipDownloadURL: URL
    public let zipAssetSize: Int64
    public let checksumsDownloadURL: URL
    public let checksumsSignatureDownloadURL: URL?
    public let dmgDownloadURL: URL?
    public let releaseNotes: String
    public let publishedAt: Date?

    public init(
        version: AppSemanticVersion,
        tagName: String,
        releaseURL: URL,
        zipAssetName: String,
        zipDownloadURL: URL,
        zipAssetSize: Int64,
        checksumsDownloadURL: URL,
        checksumsSignatureDownloadURL: URL? = nil,
        dmgDownloadURL: URL?,
        releaseNotes: String,
        publishedAt: Date?
    ) {
        self.version = version
        self.tagName = tagName
        self.releaseURL = releaseURL
        self.zipAssetName = zipAssetName
        self.zipDownloadURL = zipDownloadURL
        self.zipAssetSize = zipAssetSize
        self.checksumsDownloadURL = checksumsDownloadURL
        self.checksumsSignatureDownloadURL = checksumsSignatureDownloadURL
        self.dmgDownloadURL = dmgDownloadURL
        let trimmedNotes = releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedNotes.count > Self.maxReleaseNotesLength {
            self.releaseNotes = String(trimmedNotes.prefix(Self.maxReleaseNotesLength))
        } else {
            self.releaseNotes = trimmedNotes
        }
        self.publishedAt = publishedAt
    }
}

/// User-facing errors raised during update discovery, verification, or installation.
public enum AppUpdateError: LocalizedError, Equatable, Sendable {
    case invalidResponse
    case untrustedURL
    case responseTooLarge
    case rateLimited
    case httpStatus(Int)
    case networkUnavailable
    case missingReleaseAssets
    case missingChecksumEntry
    case manifestSignatureInvalid
    case checksumMismatch
    case extractionFailed
    case invalidBundleMetadata
    case unsignedCurrentApp
    case signatureVerificationFailed(Int32)
    case installLocationNotWritable(String)
    case installFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return CCXL10n.text("Unexpected response from GitHub.", zh: "GitHub 返回了异常响应")
        case .untrustedURL:
            return CCXL10n.text("Blocked untrusted download URL.", zh: "已拦截不受信任的下载地址")
        case .responseTooLarge:
            return CCXL10n.text("Update exceeds size limit.", zh: "更新包超出允许大小限制")
        case .rateLimited:
            return CCXL10n.text("GitHub rate limit. Try later.", zh: "GitHub 请求受限，请稍后重试")
        case .httpStatus(let code):
            return CCXL10n.text("GitHub error (HTTP \(code)).", zh: "GitHub 请求失败（HTTP \(code)）")
        case .networkUnavailable:
            return CCXL10n.text("Can't reach GitHub. Check network.", zh: "无法连接 GitHub，请检查网络")
        case .missingReleaseAssets:
            return CCXL10n.text("Release assets or checksum missing.", zh: "该版本缺少安装包或校验文件")
        case .missingChecksumEntry:
            return CCXL10n.text("SHA-256 checksum missing.", zh: "未找到 SHA-256 校验值")
        case .manifestSignatureInvalid:
            return CCXL10n.text("Release manifest signature invalid.", zh: "版本校验清单签名无效")
        case .checksumMismatch:
            return CCXL10n.text("SHA-256 check failed.", zh: "SHA-256 完整性校验失败")
        case .extractionFailed:
            return CCXL10n.text("Couldn't extract update archive.", zh: "更新包解压失败")
        case .invalidBundleMetadata:
            return CCXL10n.text("Downloaded app bundle is invalid.", zh: "下载的应用包无效或不完整")
        case .unsignedCurrentApp:
            return CCXL10n.text("Requires Developer ID build.", zh: "自动更新需 Developer ID 签名版")
        case .signatureVerificationFailed:
            return CCXL10n.text("Developer ID signature check failed.", zh: "Developer ID 签名校验失败")
        case .installLocationNotWritable(let reason):
            return Self.sanitizeReason(
                reason,
                fallback: CCXL10n.text("Can't update this app folder.", zh: "当前安装位置无法自动更新")
            )
        case .installFailed(let reason):
            return Self.sanitizeReason(
                reason,
                fallback: CCXL10n.text("Couldn't install update.", zh: "安装更新失败")
            )
        case .cancelled:
            return CCXL10n.text("Update cancelled.", zh: "已取消更新")
        }
    }

    private static func sanitizeReason(_ reason: String, fallback: String) -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("Error Domain="),
              !trimmed.contains("NSCocoaErrorDomain"),
              !trimmed.contains("NSPOSIXErrorDomain"),
              !trimmed.contains("NSURLErrorDomain"),
              !trimmed.contains("NSOSStatusErrorDomain")
        else {
            return fallback
        }
        return trimmed
    }
}

/// Outcome of comparing the latest GitHub Release against the currently installed version.
public enum GitHubReleaseCheckResult: Equatable, Sendable {
    case upToDate(latestVersion: AppSemanticVersion?)
    case updateAvailable(AppReleaseInfo)
}

/// Bundle identifier and Apple Team ID extracted dynamically from a signed code object.
public struct AppSigningIdentity: Equatable, Sendable {
    public let bundleID: String
    public let teamID: String

    public init(bundleID: String, teamID: String) {
        self.bundleID = bundleID
        self.teamID = teamID
    }
}

/// Whether the running `.app` bundle can be atomically replaced in place or requires manual update.
public enum AppInstallEligibility: Equatable, Sendable {
    case canInstallInPlace(targetAppURL: URL)
    case manualRequired(reason: String)
}

/// Live lifecycle state of the native CCX in-app updater.
public enum AppUpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(checkedAt: Date)
    case available(AppReleaseInfo)
    case downloading(AppReleaseInfo, progress: Double)
    case verifying(AppReleaseInfo)
    case readyToInstall(AppReleaseInfo)
    case installing(AppReleaseInfo)
    case failed(message: String, release: AppReleaseInfo?)
}
