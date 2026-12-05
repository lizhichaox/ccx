import Foundation
import Security

/// Cryptographically verifies extracted `.app` bundles against Apple's Developer ID chain,
/// dynamically matching the currently running app's Bundle ID and Team ID.
public enum AppCodeSignatureVerifier {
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
    public static func currentAppSigningIdentity() -> AppSigningIdentity? {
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

    /// Verifies bundle structure, `Info.plist` metadata, Developer ID code signature across all
    /// architectures, Team ID match, and Hardened Runtime flag for an extracted `.app` bundle.
    public static func verifyDownloadedApp(
        at appURL: URL,
        expectedBundleID: String,
        expectedVersion: AppSemanticVersion,
        expectedTeamID: String?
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

        let checkFlags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let validityStatus = SecStaticCodeCheckValidity(staticCode, checkFlags, requirement)
        guard validityStatus == errSecSuccess else {
            throw AppUpdateError.signatureVerificationFailed(validityStatus)
        }

        var infoCF: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        let infoStatus = SecCodeCopySigningInformation(staticCode, infoFlags, &infoCF)
        guard infoStatus == errSecSuccess,
              let signingInfo = infoCF as? [String: Any],
              let signedIdentifier = signingInfo[kSecCodeInfoIdentifier as String] as? String,
              signedIdentifier == expectedBundleID,
              let signedTeamID = signingInfo[kSecCodeInfoTeamIdentifier as String] as? String,
              signedTeamID == expectedTeamID,
              let rawFlags = (signingInfo[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value,
              (rawFlags & SecCodeSignatureFlags.runtime.rawValue) != 0,
              let sealedPlist = signingInfo[kSecCodeInfoPList as String] as? [String: Any],
              (sealedPlist["CFBundleIdentifier"] as? String) == expectedBundleID,
              (sealedPlist["CFBundleShortVersionString"] as? String) == expectedVersion.description,
              (sealedPlist["CFBundleExecutable"] as? String) == executableName
        else {
            throw AppUpdateError.signatureVerificationFailed(infoStatus == errSecSuccess ? errSecCSReqFailed : infoStatus)
        }
    }
}
