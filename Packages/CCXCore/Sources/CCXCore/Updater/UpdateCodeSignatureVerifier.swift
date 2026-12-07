import Foundation
import os
import Security

/// Cryptographically verifies extracted `.app` bundles against Apple's Developer ID chain,
/// dynamically matching the currently running app's Bundle ID and Team ID.
public enum AppCodeSignatureVerifier {
    private static let cachedSelfIdentityLock = OSAllocatedUnfairLock<(resolved: Bool, identity: AppSigningIdentity?)>(
        initialState: (false, nil)
    )
    /// Returns `true` when `bundleID` contains only `[A-Za-z0-9.-]` with valid dot placement.
    public static func isValidBundleID(_ bundleID: String) -> Bool {
        guard !bundleID.isEmpty,
              bundleID.count <= 255,
              !bundleID.hasPrefix("."),
              !bundleID.hasSuffix("."),
              !bundleID.contains("..")
        else {
            return false
        }
        return bundleID.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 65 && v <= 90)
                || (v >= 97 && v <= 122)
                || (v >= 48 && v <= 57)
                || v == 45
                || v == 46
        }
    }

    /// Returns `true` when `teamID` is a strict 10-character uppercase alphanumeric Apple Team ID.
    public static func isValidTeamID(_ teamID: String) -> Bool {
        guard teamID.utf8.count == 10 else { return false }
        return teamID.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 65 && v <= 90) || (v >= 48 && v <= 57)
        }
    }

    /// Dynamically inspects the currently running application's code signature to read its
    /// Bundle ID and Team ID without hardcoding any identity values in source.
    ///
    /// Caches the resolved identity for the lifetime of the process since a running binary's
    /// code signature is immutable, avoiding repeated `SecCodeCopySigningInformation` IPC.
    public static func currentAppSigningIdentity() -> AppSigningIdentity? {
        if let cached = cachedSelfIdentityLock.withLock({ $0.resolved ? $0.identity : nil }) {
            return cached
        }
        let alreadyResolved = cachedSelfIdentityLock.withLock(\.resolved)
        if alreadyResolved {
            return nil
        }

        let resolved = readCurrentAppSigningIdentity()
        cachedSelfIdentityLock.withLock { state in
            state.resolved = true
            state.identity = resolved
        }
        return resolved
    }

    private static func readCurrentAppSigningIdentity() -> AppSigningIdentity? {
        var selfCode: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess,
              let selfCode
        else {
            return nil
        }

        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode
        else {
            return nil
        }

        var infoCF: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, infoFlags, &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let bundleID = info[kSecCodeInfoIdentifier as String] as? String,
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              isValidBundleID(bundleID),
              isValidTeamID(teamID)
        else {
            return nil
        }

        return AppSigningIdentity(bundleID: bundleID, teamID: teamID)
    }

    /// Builds a strict Apple Developer ID designated requirement string for `bundleID` and `teamID`.
    public static func buildDeveloperIDRequirementString(bundleID: String, teamID: String) -> String? {
        guard isValidBundleID(bundleID), isValidTeamID(teamID) else {
            return nil
        }
        return "anchor apple generic and identifier \"\(bundleID)\" and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = \"\(teamID)\""
    }

    /// Debug and Hardened Runtime escape entitlements forbidden on verified CCX release bundles,
    /// enforced in both `validateEntitlements` and the post-exit `codesign -R` requirement string.
    internal static let forbiddenPostExitEntitlementKeys: [String] = [
        "com.apple.security.get-task-allow",
        "com.apple.security.cs.disable-library-validation",
        "com.apple.security.cs.allow-dyld-environment-variables",
        "com.apple.security.cs.allow-unsigned-executable-memory",
        "com.apple.security.cs.allow-jit",
        "com.apple.security.cs.debugger",
    ]

    /// Reads the semantic version from `appURL/Contents/Info.plist` without following symlinks.
    internal static func readBundleSemanticVersion(at appURL: URL) -> AppSemanticVersion? {
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        let infoPlistURL = contentsURL.appendingPathComponent("Info.plist", isDirectory: false)
        guard PrivateFileSecurity.isOwnedRealDirectory(at: contentsURL),
              let data = PrivateFileSecurity.readOwnedRegularFile(
                  at: infoPlistURL,
                  maxBytes: 1024 * 1024,
                  selfHealPermissions: false
              ),
              let plistObject = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let plist = plistObject as? [String: Any],
              let rawVersion = plist["CFBundleShortVersionString"] as? String
        else {
            return nil
        }
        return AppSemanticVersion(parsing: rawVersion)
    }

    /// Builds a strengthened post-exit Developer ID requirement string for `codesign --verify --deep --strict -R`
    /// pinning `bundleID`, `teamID`, target `expectedVersion` (`info [CFBundleShortVersionString]` to prevent
    /// rollback swaps), and the absence of debug/Hardened-Runtime escape entitlements across all architectures.
    public static func buildPostExitDeveloperIDRequirementString(
        bundleID: String,
        teamID: String,
        expectedVersion: AppSemanticVersion?
    ) -> String? {
        guard let base = buildDeveloperIDRequirementString(bundleID: bundleID, teamID: teamID) else {
            return nil
        }
        var clauses: [String] = [base]
        if let expectedVersion {
            clauses.append("info [CFBundleShortVersionString] = \"\(expectedVersion.description)\"")
        }
        for key in forbiddenPostExitEntitlementKeys {
            clauses.append("!(entitlement [\"\(key)\"] exists)")
        }
        return clauses.joined(separator: " and ")
    }

    /// Raw `CSSMERR_TP_CERT_REVOKED` status value (`-2147409652`) checked without referencing
    /// deprecated CSSM C headers under `-warnings-as-errors`.
    internal static let cssmCertRevokedStatus: OSStatus = -2_147_409_652

    /// Entitlement keys explicitly permitted on verified CCX update bundles.
    /// Any other entitlement key (including debug/Hardened Runtime escape entitlements such as
    /// `com.apple.security.get-task-allow`, `com.apple.security.cs.disable-library-validation`,
    /// `com.apple.security.cs.allow-dyld-environment-variables`,
    /// `com.apple.security.cs.allow-unsigned-executable-memory`, or `com.apple.security.cs.allow-jit`)
    /// is rejected fail-closed.
    public static let allowedEntitlementKeys: Set<String> = [
        "com.apple.security.device.audio-input",
        "com.apple.security.app-sandbox",
    ]

    /// Enforces CCX's strict entitlement allowlist on a parsed entitlements dictionary.
    ///
    /// Permits only:
    /// - `com.apple.security.device.audio-input`: strict boolean (`CFBoolean`)
    /// - `com.apple.security.app-sandbox`: strict boolean `false`
    public static func validateEntitlements(_ entitlements: [String: Any]?) throws {
        guard let entitlements else { return }
        for (key, value) in entitlements {
            switch key {
            case "com.apple.security.device.audio-input":
                guard extractStrictBool(value) != nil else {
                    throw AppUpdateError.signatureVerificationFailed(errSecCSReqFailed)
                }
            case "com.apple.security.app-sandbox":
                guard extractStrictBool(value) == false else {
                    throw AppUpdateError.signatureVerificationFailed(errSecCSReqFailed)
                }
            default:
                throw AppUpdateError.signatureVerificationFailed(errSecCSReqFailed)
            }
        }
    }

    /// Returns `true` when `status` indicates explicit certificate or notarization revocation.
    internal static func isExplicitRevocationStatus(_ status: OSStatus) -> Bool {
        status == errSecCertificateRevoked
            || status == errSecCSRevokedNotarization
            || status == errSSLPeerCertRevoked
            || status == cssmCertRevokedStatus
    }

    /// Returns `true` when `status` reflects an unreachable network or incomplete online
    /// OCSP/CRL revocation probe (never matching explicit revocation or cryptographic errors).
    internal static func isOfflineRevocationProbeStatus(_ status: OSStatus) -> Bool {
        switch status {
        case errSecIncompleteCertRevocationCheck,
             errSecNetworkFailure,
             errSecOCSPUnavailable,
             errSecCRLServerDown,
             errSecCRLNotFound,
             errSecInvalidNetworkAddress,
             errSSLNetworkTimeout:
            return true
        default:
            return false
        }
    }

    /// Evaluates the result of a revocation-enforced signature check: fails closed on explicit
    /// revocation or cryptographic failures, and runs `offlineFallback` only when the revocation
    /// probe itself failed due to offline/network-unavailable conditions.
    internal static func evaluateRevocationCheckStatus(
        _ status: OSStatus,
        offlineFallback: () -> OSStatus
    ) throws {
        if status == errSecSuccess {
            return
        }
        if isExplicitRevocationStatus(status) {
            throw AppUpdateError.signatureVerificationFailed(status)
        }
        if isOfflineRevocationProbeStatus(status) {
            let offlineStatus = offlineFallback()
            guard offlineStatus == errSecSuccess else {
                throw AppUpdateError.signatureVerificationFailed(offlineStatus)
            }
            return
        }
        throw AppUpdateError.signatureVerificationFailed(status)
    }

    /// Validates signing metadata extracted from `SecCodeCopySigningInformation`:
    /// identifier, Team ID, Hardened Runtime flag, trusted secure timestamp, sealed `Info.plist`,
    /// and strict entitlements allowlist.
    internal static func validateSigningInformation(
        _ signingInfo: [String: Any],
        expectedBundleID: String,
        expectedVersion: AppSemanticVersion,
        expectedTeamID: String,
        expectedExecutableName: String
    ) throws {
        guard let signedIdentifier = signingInfo[kSecCodeInfoIdentifier as String] as? String,
              signedIdentifier == expectedBundleID,
              let signedTeamID = signingInfo[kSecCodeInfoTeamIdentifier as String] as? String,
              signedTeamID == expectedTeamID,
              let rawFlags = (signingInfo[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value,
              (rawFlags & SecCodeSignatureFlags.runtime.rawValue) != 0,
              (signingInfo[kSecCodeInfoTimestamp as String] as? Date) != nil,
              let sealedPlist = signingInfo[kSecCodeInfoPList as String] as? [String: Any],
              (sealedPlist["CFBundleIdentifier"] as? String) == expectedBundleID,
              (sealedPlist["CFBundleShortVersionString"] as? String) == expectedVersion.description,
              (sealedPlist["CFBundleExecutable"] as? String) == expectedExecutableName
        else {
            throw AppUpdateError.signatureVerificationFailed(errSecCSReqFailed)
        }

        if let rawEntitlementsDict = signingInfo[kSecCodeInfoEntitlementsDict as String] {
            guard let entitlementsDict = rawEntitlementsDict as? [String: Any] else {
                throw AppUpdateError.signatureVerificationFailed(errSecCSReqFailed)
            }
            try validateEntitlements(entitlementsDict)
        } else if signingInfo[kSecCodeInfoEntitlements as String] != nil {
            // Raw entitlement blob exists without a parseable standard dictionary -> fail closed.
            throw AppUpdateError.signatureVerificationFailed(errSecCSReqFailed)
        }
    }

    /// Verifies that `staticCode` satisfies Apple's `notarized` code requirement.
    internal static func verifyNotarization(staticCode: SecStaticCode) throws {
        var notarizedRequirement: SecRequirement?
        let reqStatus = SecRequirementCreateWithString("notarized" as CFString, SecCSFlags(), &notarizedRequirement)
        guard reqStatus == errSecSuccess, let notarizedRequirement else {
            throw AppUpdateError.signatureVerificationFailed(reqStatus)
        }

        let notarizationFlags = SecCSFlags(
            rawValue: kSecCSCheckAllArchitectures
                | kSecCSStrictValidate
                | kSecCSCheckNestedCode
                | kSecCSAllowNetworkAccess
        )
        let status = SecStaticCodeCheckValidity(staticCode, notarizationFlags, notarizedRequirement)
        guard status == errSecSuccess else {
            throw AppUpdateError.signatureVerificationFailed(status)
        }
    }

    /// Verifies bundle structure, `Info.plist` metadata, Developer ID code signature across all
    /// architectures, certificate revocation (fail-closed when revoked, offline-tolerant on
    /// unreachable revocation servers), Apple Notarization (when `requireNotarization` is `true`),
    /// Team ID match, Hardened Runtime flag, trusted secure timestamp, and strict entitlements
    /// allowlist for an extracted `.app` bundle.
    public static func verifyDownloadedApp(
        at appURL: URL,
        expectedBundleID: String,
        expectedVersion: AppSemanticVersion,
        expectedTeamID: String?,
        requireNotarization: Bool = true
    ) throws {
        guard PrivateFileSecurity.isOwnedRealDirectory(at: appURL) else {
            throw AppUpdateError.invalidBundleMetadata
        }

        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        let infoPlistURL = contentsURL.appendingPathComponent("Info.plist", isDirectory: false)
        guard PrivateFileSecurity.isOwnedRealDirectory(at: contentsURL),
              PrivateFileSecurity.isOwnedRegularFile(at: infoPlistURL)
        else {
            throw AppUpdateError.invalidBundleMetadata
        }

        guard let infoPlistData = PrivateFileSecurity.readOwnedRegularFile(
            at: infoPlistURL,
            maxBytes: 1024 * 1024,
            selfHealPermissions: false
        ) else {
            throw AppUpdateError.invalidBundleMetadata
        }

        guard let plistObject = try? PropertyListSerialization.propertyList(from: infoPlistData, format: nil),
              let plist = plistObject as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String,
              bundleID == expectedBundleID,
              let shortVersion = plist["CFBundleShortVersionString"] as? String,
              shortVersion == expectedVersion.description,
              let executableName = plist["CFBundleExecutable"] as? String,
              PrivateFileSecurity.isValidSinglePathComponent(executableName)
        else {
            throw AppUpdateError.invalidBundleMetadata
        }

        let macOSDirURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        let executableURL = macOSDirURL.appendingPathComponent(executableName, isDirectory: false)
        guard PrivateFileSecurity.isOwnedRealDirectory(at: macOSDirURL),
              PrivateFileSecurity.isOwnedRegularFile(at: executableURL, requireExecutable: true)
        else {
            throw AppUpdateError.invalidBundleMetadata
        }

        guard let expectedTeamID, isValidTeamID(expectedTeamID) else {
            throw AppUpdateError.unsignedCurrentApp
        }

        guard let requirementString = buildDeveloperIDRequirementString(
            bundleID: expectedBundleID,
            teamID: expectedTeamID
        ) else {
            throw AppUpdateError.invalidBundleMetadata
        }

        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(appURL as CFURL, SecCSFlags(), &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            throw AppUpdateError.signatureVerificationFailed(createStatus)
        }

        var requirement: SecRequirement?
        let reqStatus = SecRequirementCreateWithString(requirementString as CFString, SecCSFlags(), &requirement)
        guard reqStatus == errSecSuccess, let requirement else {
            throw AppUpdateError.signatureVerificationFailed(reqStatus)
        }

        let baseFlags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let revocationFlags = SecCSFlags(
            rawValue: baseFlags.rawValue
                | SecCSFlags.enforceRevocationChecks.rawValue
                | kSecCSAllowNetworkAccess
        )
        let offlineFlags = SecCSFlags(
            rawValue: baseFlags.rawValue | SecCSFlags.noNetworkAccess.rawValue
        )

        let revocationStatus = SecStaticCodeCheckValidity(staticCode, revocationFlags, requirement)
        try evaluateRevocationCheckStatus(revocationStatus) {
            SecStaticCodeCheckValidity(staticCode, offlineFlags, requirement)
        }

        if requireNotarization {
            try verifyNotarization(staticCode: staticCode)
        }

        var infoCF: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        let infoStatus = SecCodeCopySigningInformation(staticCode, infoFlags, &infoCF)
        guard infoStatus == errSecSuccess,
              let signingInfo = infoCF as? [String: Any]
        else {
            throw AppUpdateError.signatureVerificationFailed(infoStatus == errSecSuccess ? errSecCSReqFailed : infoStatus)
        }

        try validateSigningInformation(
            signingInfo,
            expectedBundleID: expectedBundleID,
            expectedVersion: expectedVersion,
            expectedTeamID: expectedTeamID,
            expectedExecutableName: executableName
        )
    }

    private static func extractStrictBool(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID()
        else {
            return nil
        }
        return number.boolValue
    }
}
