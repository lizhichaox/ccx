import Foundation

/// Parses and validates GitHub's `/releases/latest` JSON payload.
public enum GitHubReleaseParser {
    public static let maxMetadataBytes = 1 * 1024 * 1024
    public static let maxArchiveBytes: Int64 = 100 * 1024 * 1024

    private struct ReleasePayload: Decodable {
        struct AssetPayload: Decodable {
            let name: String
            let browserDownloadURL: String
            let size: Int64

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
                case size
            }
        }

        let tagName: String
        let htmlURL: String
        let draft: Bool?
        let prerelease: Bool?
        let body: String?
        let publishedAt: String?
        let assets: [AssetPayload]?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case draft
            case prerelease
            case body
            case publishedAt = "published_at"
            case assets
        }
    }

    /// Validates a GitHub Release JSON payload and returns an update candidate if strictly newer.
    public static func parseLatestRelease(
        data: Data,
        currentVersion: AppSemanticVersion
    ) throws -> GitHubReleaseCheckResult {
        guard data.count <= maxMetadataBytes else {
            throw AppUpdateError.responseTooLarge
        }

        let payload: ReleasePayload
        do {
            payload = try JSONDecoder().decode(ReleasePayload.self, from: data)
        } catch {
            throw AppUpdateError.invalidResponse
        }

        if payload.draft == true || payload.prerelease == true {
            return .upToDate(latestVersion: nil)
        }

        guard let version = AppSemanticVersion(parsing: payload.tagName) else {
            throw AppUpdateError.invalidResponse
        }

        if version <= currentVersion {
            return .upToDate(latestVersion: version)
        }

        guard let releaseURL = URL(string: payload.htmlURL),
              AppUpdateURLPolicy.isAllowedRepoReleaseURL(releaseURL, requireGitHubHost: true)
        else {
            throw AppUpdateError.untrustedURL
        }

        let assets = payload.assets ?? []
        let expectedZipName = "CCX-\(version.description)-macOS-universal.zip"
        let expectedChecksumsName = "SHA256SUMS.txt"
        let expectedChecksumsSignatureName = "SHA256SUMS.txt.sig"
        let expectedDMGName = "CCX-\(version.description)-macOS-universal.dmg"

        guard let zipAsset = assets.first(where: { $0.name == expectedZipName }),
              let checksumsAsset = assets.first(where: { $0.name == expectedChecksumsName })
        else {
            throw AppUpdateError.missingReleaseAssets
        }

        guard zipAsset.size > 0 else {
            throw AppUpdateError.invalidResponse
        }
        guard zipAsset.size <= maxArchiveBytes else {
            throw AppUpdateError.responseTooLarge
        }
        if checksumsAsset.size <= 0 {
            throw AppUpdateError.invalidResponse
        }
        if checksumsAsset.size > Int64(maxMetadataBytes) {
            throw AppUpdateError.responseTooLarge
        }

        guard let zipDownloadURL = URL(string: zipAsset.browserDownloadURL),
              AppUpdateURLPolicy.isAllowedRepoReleaseURL(zipDownloadURL, requireGitHubHost: false),
              let checksumsDownloadURL = URL(string: checksumsAsset.browserDownloadURL),
              AppUpdateURLPolicy.isAllowedRepoReleaseURL(checksumsDownloadURL, requireGitHubHost: false)
        else {
            throw AppUpdateError.untrustedURL
        }

        let checksumsSignatureDownloadURL: URL?
        if let sigAsset = assets.first(where: { $0.name == expectedChecksumsSignatureName }) {
            guard sigAsset.size > 0 else {
                throw AppUpdateError.invalidResponse
            }
            guard sigAsset.size <= Int64(AppUpdateManifestVerifier.maxSignatureBytes) else {
                throw AppUpdateError.responseTooLarge
            }
            guard let sigURL = URL(string: sigAsset.browserDownloadURL),
                  AppUpdateURLPolicy.isAllowedRepoReleaseURL(sigURL, requireGitHubHost: false)
            else {
                throw AppUpdateError.untrustedURL
            }
            checksumsSignatureDownloadURL = sigURL
        } else {
            checksumsSignatureDownloadURL = nil
        }

        let dmgDownloadURL: URL?
        if let dmgAsset = assets.first(where: { $0.name == expectedDMGName }) {
            guard let url = URL(string: dmgAsset.browserDownloadURL),
                  AppUpdateURLPolicy.isAllowedRepoReleaseURL(url, requireGitHubHost: false)
            else {
                throw AppUpdateError.untrustedURL
            }
            dmgDownloadURL = url
        } else {
            dmgDownloadURL = nil
        }

        let publishedAt = payload.publishedAt.flatMap(parseISO8601Date)
        let info = AppReleaseInfo(
            version: version,
            tagName: payload.tagName,
            releaseURL: releaseURL,
            zipAssetName: zipAsset.name,
            zipDownloadURL: zipDownloadURL,
            zipAssetSize: zipAsset.size,
            checksumsDownloadURL: checksumsDownloadURL,
            checksumsSignatureDownloadURL: checksumsSignatureDownloadURL,
            dmgDownloadURL: dmgDownloadURL,
            releaseNotes: payload.body ?? "",
            publishedAt: publishedAt
        )
        return .updateAvailable(info)
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }
}
