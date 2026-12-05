import Foundation

/// Enforces strict HTTPS host allowlisting for GitHub Releases metadata and downloads.
public enum AppUpdateURLPolicy {
    public static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/lizhichaox/ccx/releases/latest")!
    public static let releasesPageURL = URL(string: "https://github.com/lizhichaox/ccx/releases/latest")!

    private static let allowedExactHosts: Set<String> = [
        "github.com",
        "api.github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
    ]

    /// Returns `true` only for credential-free `https://` URLs targeting exact official GitHub release hosts.
    public static func isAllowedDownloadURL(_ url: URL) -> Bool {
        let rawString = url.absoluteString
        guard !rawString.contains("\\"),
              !rawString.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else {
            return false
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              url.user == nil,
              url.password == nil
        else {
            return false
        }

        if let port = components.port, port != 443 {
            return false
        }

        let lowerEncodedPath = components.percentEncodedPath.lowercased()
        guard !lowerEncodedPath.contains("%2f"),
              !lowerEncodedPath.contains("%5c")
        else {
            return false
        }

        guard let rawHost = components.host, !rawHost.isEmpty else {
            return false
        }
        let host = rawHost.lowercased()
        return allowedExactHosts.contains(host)
    }

    /// Returns `true` only when `url` passes `isAllowedDownloadURL`, scopes `github.com` paths strictly
    /// under `/lizhichaox/ccx/releases/`, and excludes `api.github.com` for release pages and asset downloads.
    public static func isAllowedRepoReleaseURL(_ url: URL, requireGitHubHost: Bool) -> Bool {
        guard isAllowedDownloadURL(url),
              let host = url.host?.lowercased()
        else {
            return false
        }
        if host == "github.com" {
            let lowerPath = url.path.lowercased()
            let lowerStandardizedPath = url.standardized.path.lowercased()
            return lowerPath.hasPrefix("/lizhichaox/ccx/releases/")
                && lowerStandardizedPath.hasPrefix("/lizhichaox/ccx/releases/")
                && !url.path.split(separator: "/").contains("..")
        }
        if requireGitHubHost || host == "api.github.com" {
            return false
        }
        return true
    }
}
