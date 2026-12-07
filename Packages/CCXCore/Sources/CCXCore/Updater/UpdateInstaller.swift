import Darwin
import Foundation
import Security

/// Manages private staging directories, archive extraction, sibling staging, and detached
/// atomic swap-and-relaunch execution.
public enum AppUpdateInstaller {
    /// Minimal sanitized environment passed to `/usr/bin/ditto` and the detached `/bin/sh` swap helper.
    public static let sanitizedProcessEnvironment: [String: String] = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "LC_ALL": "C",
    ]

    /// Detached `/bin/sh` swap script receiving all paths and designated requirement strictly as
    /// positional arguments (`$1`..`$7`) with zero shell interpolation.
    internal static let atomicReplaceHelperScript = """
    pid=$1
    staged=$2
    target=$3
    backup=$4
    cleanup=$5
    relaunch=$6
    req=$7
    i=0
    while /bin/kill -0 "$pid" 2>/dev/null && [ "$i" -lt 100 ]; do
      /bin/sleep 0.1
      i=$((i + 1))
    done
    if /bin/kill -0 "$pid" 2>/dev/null; then
      /bin/rm -rf -- "$staged" "$cleanup"
      exit 0
    fi
    if [ -L "$target" ] || [ ! -d "$target" ] || [ -L "$staged" ] || [ ! -d "$staged" ] || [ ! -O "$staged" ] || [ -e "$backup" ] || [ -L "$backup" ]; then
      /bin/rm -rf -- "$staged" "$cleanup"
      exit 1
    fi
    if [ -n "$req" ]; then
      if ! /usr/bin/codesign --verify --deep --strict -R "=$req" -- "$staged" >/dev/null 2>&1; then
        /bin/rm -rf -- "$staged" "$cleanup"
        exit 1
      fi
    fi
    if ! /bin/mv -- "$target" "$backup"; then
      /bin/rm -rf -- "$staged" "$cleanup"
      exit 1
    fi
    if ! /bin/mv -- "$staged" "$target"; then
      /bin/mv -- "$backup" "$target" 2>/dev/null || true
      /bin/rm -rf -- "$staged" "$cleanup"
      exit 1
    fi
    /bin/rm -rf -- "$backup" "$cleanup"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f -- "$target" >/dev/null 2>&1 || true
    if [ "$relaunch" = "1" ]; then
      exec /usr/bin/open -- "$target"
    fi
    exit 0
    """

    internal enum Messages {
        static var moveToApplicationsFirst: String {
            CCXL10n.text("Move CCX.app to Applications first.", zh: "请先将 CCX.app 移至「应用程序」")
        }

        static var appFolderNotWritable: String {
            CCXL10n.text("App folder not writable. Use GitHub.", zh: "应用目录无写入权限，请去 GitHub 下载")
        }

        static var prepareUpdateFolderFailed: String {
            CCXL10n.text("Couldn't prepare update folder.", zh: "无法创建更新临时目录")
        }

        static var validateAppBundleFailed: String {
            CCXL10n.text("Couldn't validate app bundle.", zh: "无法校验目标应用包")
        }

        static var writeUpdateToFolderFailed: String {
            CCXL10n.text("Couldn't write update to folder.", zh: "无法写入更新到目标目录")
        }

        static var verifyStagedBundleFailed: String {
            CCXL10n.text("Couldn't verify staged bundle.", zh: "无法校验暂存更新包")
        }

        static var verifyUpdateBundleFailed: String {
            CCXL10n.text("Couldn't verify update bundle.", zh: "重启前应用包校验失败")
        }

        static var startUpdaterHelperFailed: String {
            CCXL10n.text("Couldn't start updater helper.", zh: "无法启动更新辅助进程")
        }

        static var createTempDownloadFileFailed: String {
            CCXL10n.text("Couldn't create temp download file.", zh: "无法创建临时下载文件")
        }

        static var writeDownloadedUpdateFailed: String {
            CCXL10n.text("Couldn't write downloaded update.", zh: "写入更新文件失败")
        }

        static var genericUpdateFailed: String {
            CCXL10n.text("Update failed. Try again or GitHub.", zh: "更新失败，请重试或前往 GitHub")
        }

        static var allAuxiliaryMessages: [String] {
            [
                prepareUpdateFolderFailed,
                validateAppBundleFailed,
                writeUpdateToFolderFailed,
                verifyStagedBundleFailed,
                verifyUpdateBundleFailed,
                startUpdaterHelperFailed,
                createTempDownloadFileFailed,
                writeDownloadedUpdateFailed,
                genericUpdateFailed,
            ]
        }
    }

    public static func updatesRootDirectoryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("CCXUpdates", isDirectory: true)
    }

    /// Evaluates whether `bundleURL` is a real, writable, non-translocated `.app` bundle suitable
    /// for in-place atomic replacement.
    public static func installEligibility(
        for bundleURL: URL,
        isWritable: (String) -> Bool = { FileManager.default.isWritableFile(atPath: $0) }
    ) -> AppInstallEligibility {
        let normalizedBundlePath = PrivateFileSecurity.normalizedPath(bundleURL.path)
        let normalizedBundleURL = URL(fileURLWithPath: normalizedBundlePath, isDirectory: true)

        guard normalizedBundleURL.pathExtension == "app" else {
            return .manualRequired(reason: Messages.moveToApplicationsFirst)
        }

        if normalizedBundlePath.contains("/AppTranslocation/") || normalizedBundlePath.hasPrefix("/Volumes/") {
            return .manualRequired(reason: Messages.moveToApplicationsFirst)
        }

        var st = stat()
        guard Darwin.lstat(normalizedBundlePath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR
        else {
            return .manualRequired(reason: Messages.moveToApplicationsFirst)
        }

        let parentPath = PrivateFileSecurity.normalizedPath(normalizedBundleURL.deletingLastPathComponent().path)
        guard isWritable(parentPath), isWritable(normalizedBundlePath) else {
            return .manualRequired(reason: Messages.appFolderNotWritable)
        }

        return .canInstallInPlace(targetAppURL: normalizedBundleURL)
    }

    /// Creates a new user-private (`0700`) staging directory inside `<tmp>/CCXUpdates`.
    public static func createPrivateStagingDirectory() throws -> URL {
        let rootURL = updatesRootDirectoryURL()
        guard PrivateFileSecurity.ensurePrivateDirectory(at: rootURL) else {
            throw AppUpdateError.installFailed(Messages.prepareUpdateFolderFailed)
        }
        let stagingURL = rootURL.appendingPathComponent("update-\(UUID().uuidString)", isDirectory: true)
        guard PrivateFileSecurity.ensurePrivateDirectory(at: stagingURL) else {
            throw AppUpdateError.installFailed(Messages.prepareUpdateFolderFailed)
        }
        return stagingURL
    }

    /// Removes stale temporary update directories from `<tmp>/CCXUpdates` safely without following symlinks.
    public static func cleanupStaleStagingDirectories(olderThan maxAge: TimeInterval = 86_400) {
        let rootURL = updatesRootDirectoryURL()
        let uid = Darwin.getuid()
        guard PrivateFileSecurity.isOwnedRealDirectory(at: rootURL) else { return }

        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }

        let cutoff = Date().addingTimeInterval(-maxAge)
        for entry in entries {
            let entryPath = PrivateFileSecurity.normalizedPath(entry.path)
            var st = stat()
            guard Darwin.lstat(entryPath, &st) == 0, st.st_uid == uid else { continue }

            let shouldRemove: Bool
            if maxAge <= 0 {
                shouldRemove = true
            } else {
                let ts = st.st_mtimespec.tv_sec > 0 ? st.st_mtimespec : st.st_birthtimespec
                let timestamp: Date = ts.tv_sec > 0
                    ? Date(timeIntervalSince1970: TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000)
                    : .distantPast
                shouldRemove = timestamp < cutoff
            }

            guard shouldRemove else { continue }
            if (st.st_mode & S_IFMT) == S_IFLNK {
                _ = PrivateFileSecurity.removeOwnedEntryIfPresent(at: entry)
            } else {
                try? fm.removeItem(at: entry)
            }
        }
    }

    /// Safely removes a user-owned staging directory strictly inside `<tmp>/CCXUpdates`.
    /// If the path is a symlink strictly inside `<tmp>/CCXUpdates`, unlinks only the symlink
    /// without following it. Refuses paths outside `<tmp>/CCXUpdates` or the root directory itself.
    public static func removeOwnedStagingDirectoryIfPresent(at url: URL) {
        let uid = Darwin.getuid()
        let path = PrivateFileSecurity.normalizedPath(url.path)
        guard isStrictlyInsideUpdatesRoot(path: path) else {
            return
        }

        var st = stat()
        guard Darwin.lstat(path, &st) == 0, st.st_uid == uid else {
            return
        }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            _ = PrivateFileSecurity.removeOwnedEntryIfPresent(at: url)
        } else if fileType == S_IFDIR {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// Pre-inspects and extracts a downloaded `.zip` archive using `/usr/bin/ditto` and validates
    /// that `CCX.app` is present as a real, non-symlink directory owned by the current user.
    public static func extractZip(at zipURL: URL, to destinationDir: URL) throws -> URL {
        let zipPath = PrivateFileSecurity.normalizedPath(zipURL.path)
        guard PrivateFileSecurity.isOwnedRegularFile(at: zipURL),
              PrivateFileSecurity.isOwnedRealDirectory(at: destinationDir)
        else {
            throw AppUpdateError.extractionFailed
        }

        try AppUpdateArchiveValidator.validateZipArchive(at: zipURL)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", "--norsrc", "--noextattr", "--noqtn", "--", zipPath, PrivateFileSecurity.normalizedPath(destinationDir.path)]
        process.environment = Self.sanitizedProcessEnvironment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            throw AppUpdateError.extractionFailed
        }

        if exitSemaphore.wait(timeout: .now() + .seconds(60)) == .timedOut {
            terminateProcessWithKillFallback(process, exitSemaphore: exitSemaphore)
            throw AppUpdateError.extractionFailed
        }

        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw AppUpdateError.extractionFailed
        }

        let extractedAppURL = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
        guard PrivateFileSecurity.isOwnedRealDirectory(at: extractedAppURL) else {
            throw AppUpdateError.extractionFailed
        }
        return extractedAppURL
    }

    /// Terminates a timed-out child process with `SIGTERM` and escalates to a bounded `SIGKILL`
    /// fallback if the child ignores `SIGTERM`.
    internal static func terminateProcessWithKillFallback(
        _ process: Process,
        exitSemaphore: DispatchSemaphore,
        gracePeriod: DispatchTimeInterval = .seconds(2),
        killWait: DispatchTimeInterval = .seconds(1)
    ) {
        let pid = process.processIdentifier
        process.terminate()
        if exitSemaphore.wait(timeout: .now() + gracePeriod) == .timedOut,
           process.isRunning,
           pid > 0,
           process.processIdentifier == pid
        {
            _ = Darwin.kill(pid, SIGKILL)
            _ = exitSemaphore.wait(timeout: .now() + killWait)
        }
    }

    /// Stages the verified `.app` bundle next to `targetAppURL` (on the same volume) BEFORE quitting
    /// so permission or disk-space errors are caught safely while CCX is still running.
    public static func stageSiblingApp(from verifiedAppURL: URL, nextTo targetAppURL: URL) throws -> URL {
        let normalizedTargetPath = PrivateFileSecurity.normalizedPath(targetAppURL.path)
        var targetStat = stat()
        guard PrivateFileSecurity.isOwnedRealDirectory(at: verifiedAppURL),
              Darwin.lstat(normalizedTargetPath, &targetStat) == 0,
              (targetStat.st_mode & S_IFMT) == S_IFDIR
        else {
            throw AppUpdateError.installFailed(Messages.validateAppBundleFailed)
        }

        let parentDir = URL(fileURLWithPath: normalizedTargetPath, isDirectory: true).deletingLastPathComponent()
        let stagedURL = parentDir.appendingPathComponent(".CCX-update-\(UUID().uuidString).app", isDirectory: true)
        let fm = FileManager.default

        do {
            try fm.moveItem(at: verifiedAppURL, to: stagedURL)
        } catch {
            do {
                try fm.copyItem(at: verifiedAppURL, to: stagedURL)
            } catch {
                try? fm.removeItem(at: stagedURL)
                throw AppUpdateError.installFailed(Messages.writeUpdateToFolderFailed)
            }
        }

        guard PrivateFileSecurity.isOwnedRealDirectory(at: stagedURL) else {
            try? fm.removeItem(at: stagedURL)
            throw AppUpdateError.installFailed(Messages.verifyStagedBundleFailed)
        }

        return stagedURL
    }

    /// Spawns a detached `/bin/sh` helper using positional arguments (`$1`..`$7`, zero shell
    /// interpolation) that waits for `currentPID` to exit, verifies staged ownership (`-O`) and
    /// code signature against `designatedRequirement` (`$7`), atomically swaps the staged bundle
    /// into place with rollback protection, refreshes LaunchServices, and optionally relaunches.
    public static func launchAtomicReplaceAndRelaunch(
        stagedSiblingAppURL: URL,
        targetAppURL: URL,
        cleanupDirectoryURL: URL,
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        relaunch: Bool = true,
        designatedRequirement: String? = nil
    ) throws {
        guard currentPID > 1 else {
            throw AppUpdateError.installFailed(Messages.verifyUpdateBundleFailed)
        }

        let requirementArgument = try validatedDesignatedRequirementArgument(designatedRequirement)
        let stagedPath = PrivateFileSecurity.normalizedPath(stagedSiblingAppURL.path)
        let targetPath = PrivateFileSecurity.normalizedPath(targetAppURL.path)
        let cleanupPath = PrivateFileSecurity.normalizedPath(cleanupDirectoryURL.path)

        let normalizedStagedURL = URL(fileURLWithPath: stagedPath, isDirectory: true)
        let normalizedTargetURL = URL(fileURLWithPath: targetPath, isDirectory: true)
        let normalizedCleanupURL = URL(fileURLWithPath: cleanupPath, isDirectory: true)

        var targetStat = stat()
        guard !stagedPath.split(separator: "/").contains(".."),
              !targetPath.split(separator: "/").contains(".."),
              !cleanupPath.split(separator: "/").contains(".."),
              PrivateFileSecurity.isOwnedRealDirectory(at: normalizedStagedURL),
              normalizedStagedURL.lastPathComponent.hasPrefix(".CCX-update-"),
              normalizedStagedURL.pathExtension == "app",
              Darwin.lstat(targetPath, &targetStat) == 0,
              (targetStat.st_mode & S_IFMT) == S_IFDIR,
              normalizedTargetURL.pathExtension == "app",
              normalizedStagedURL.lastPathComponent != normalizedTargetURL.lastPathComponent
        else {
            throw AppUpdateError.installFailed(Messages.verifyUpdateBundleFailed)
        }

        let resolvedStagedParent = PrivateFileSecurity.normalizedPath(
            normalizedStagedURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        )
        let resolvedTargetParent = PrivateFileSecurity.normalizedPath(
            normalizedTargetURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        )
        guard resolvedStagedParent == resolvedTargetParent else {
            throw AppUpdateError.installFailed(Messages.verifyUpdateBundleFailed)
        }

        guard PrivateFileSecurity.isOwnedRealDirectory(at: normalizedCleanupURL),
              isStrictlyInsideUpdatesRoot(path: cleanupPath)
        else {
            throw AppUpdateError.installFailed(Messages.verifyUpdateBundleFailed)
        }

        let resolvedRootPath = PrivateFileSecurity.normalizedPath(
            updatesRootDirectoryURL().resolvingSymlinksInPath().standardizedFileURL.path
        )
        let resolvedCleanupPath = PrivateFileSecurity.normalizedPath(
            normalizedCleanupURL.resolvingSymlinksInPath().standardizedFileURL.path
        )
        let rootPrefix = resolvedRootPath.hasSuffix("/") ? resolvedRootPath : resolvedRootPath + "/"
        guard resolvedCleanupPath != resolvedRootPath,
              resolvedCleanupPath.hasPrefix(rootPrefix)
        else {
            throw AppUpdateError.installFailed(Messages.verifyUpdateBundleFailed)
        }

        let parentDir = URL(fileURLWithPath: resolvedTargetParent, isDirectory: true)
        let canonicalStagedPath = PrivateFileSecurity.normalizedPath(
            parentDir.appendingPathComponent(normalizedStagedURL.lastPathComponent, isDirectory: true).path
        )
        let canonicalTargetPath = PrivateFileSecurity.normalizedPath(
            parentDir.appendingPathComponent(normalizedTargetURL.lastPathComponent, isDirectory: true).path
        )
        let backupPath = PrivateFileSecurity.normalizedPath(
            parentDir.appendingPathComponent(".CCX-backup-\(UUID().uuidString).app", isDirectory: true).path
        )

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = buildAtomicReplaceHelperArguments(
            currentPID: currentPID,
            stagedPath: canonicalStagedPath,
            targetPath: canonicalTargetPath,
            backupPath: backupPath,
            cleanupPath: resolvedCleanupPath,
            relaunch: relaunch,
            designatedRequirement: requirementArgument
        )
        process.environment = Self.sanitizedProcessEnvironment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw AppUpdateError.installFailed(Messages.startUpdaterHelperFailed)
        }
    }

    internal static func buildAtomicReplaceHelperArguments(
        currentPID: Int32,
        stagedPath: String,
        targetPath: String,
        backupPath: String,
        cleanupPath: String,
        relaunch: Bool,
        designatedRequirement: String
    ) -> [String] {
        [
            "-c",
            atomicReplaceHelperScript,
            "ccx-updater",
            String(currentPID),
            stagedPath,
            targetPath,
            backupPath,
            cleanupPath,
            relaunch ? "1" : "0",
            designatedRequirement,
        ]
    }

    private static func validatedDesignatedRequirementArgument(_ designatedRequirement: String?) throws -> String {
        guard let designatedRequirement else {
            return ""
        }
        guard !designatedRequirement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !designatedRequirement.hasPrefix("="),
              !designatedRequirement.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else {
            throw AppUpdateError.installFailed(Messages.verifyUpdateBundleFailed)
        }
        var compiledRequirement: SecRequirement?
        guard SecRequirementCreateWithString(designatedRequirement as CFString, SecCSFlags(), &compiledRequirement) == errSecSuccess,
              compiledRequirement != nil
        else {
            throw AppUpdateError.installFailed(Messages.verifyUpdateBundleFailed)
        }
        return designatedRequirement
    }

    private static func isStrictlyInsideUpdatesRoot(path: String) -> Bool {
        let rootURL = updatesRootDirectoryURL()
        guard PrivateFileSecurity.isOwnedRealDirectory(at: rootURL) else {
            return false
        }

        let normalizedCandidate = PrivateFileSecurity.normalizedPath(path)
        guard !normalizedCandidate.isEmpty,
              normalizedCandidate != "/"
        else {
            return false
        }
        let rawComponents = normalizedCandidate.split(separator: "/")
        guard !rawComponents.contains("."), !rawComponents.contains("..") else {
            return false
        }

        let candidateURL = URL(fileURLWithPath: normalizedCandidate, isDirectory: false)
        let leafName = candidateURL.lastPathComponent
        guard !leafName.isEmpty, leafName != ".", leafName != "..", leafName != "/" else {
            return false
        }

        let resolvedRoot = PrivateFileSecurity.normalizedPath(rootURL.resolvingSymlinksInPath().standardizedFileURL.path)
        let rootPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
        let resolvedParent = PrivateFileSecurity.normalizedPath(
            candidateURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        )
        guard resolvedParent == resolvedRoot || resolvedParent.hasPrefix(rootPrefix) else {
            return false
        }

        let canonicalCandidate = resolvedParent == "/" ? "/\(leafName)" : "\(resolvedParent)/\(leafName)"
        return canonicalCandidate != resolvedRoot && canonicalCandidate.hasPrefix(rootPrefix)
    }
}
