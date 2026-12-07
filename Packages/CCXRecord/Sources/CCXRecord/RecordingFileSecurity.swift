import CCXCore
import Darwin
import Foundation

/// Filesystem security helpers for recording staging directories and output files.
///
/// Enforces restrictive `0700` directory permissions, `0600` output file permissions,
/// `lstat`-based symlink/ownership validation, and scoped temporary-file cleanup.
enum RecordingFileSecurity {
    static let stagedFilePrefix = "CCX-Rec-"
    static let tempSessionDirectorySuffix = ".tmp"

    /// Ensures `url` exists as a user-owned, non-symlink directory with `0700` permissions.
    /// Uses `open(..., O_DIRECTORY | O_NOFOLLOW)` + `fstat`/`fchmod` to eliminate symlink TOCTOU races.
    static func ensureSecureStagingDirectory(at url: URL) throws {
        guard url.isFileURL else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Invalid staging directory URL.", zh: "暂存目录路径无效。")
            )
        }
        let path = PrivateFileSecurity.normalizedPath(url.path)
        let existingFD = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if existingFD >= 0 {
            defer { Darwin.close(existingFD) }
            try verifyAndSecureDirectoryFD(existingFD)
            return
        }

        let openErr = errno
        if openErr == ELOOP || openErr == ENOTDIR {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Recording staging path is not a directory.", zh: "录屏暂存路径不是目录。")
            )
        }
        guard openErr == ENOENT else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Could not access the temporary recordings folder.", zh: "无法访问临时录屏文件夹。")
            )
        }

        do {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text(
                    "Could not create recording staging directory: \(error.localizedDescription)",
                    zh: "无法创建录屏暂存目录：\(error.localizedDescription)"
                )
            )
        }

        let createdFD = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard createdFD >= 0 else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Created recording staging directory failed security verification.", zh: "录屏暂存目录安全校验失败。")
            )
        }
        defer { Darwin.close(createdFD) }
        try verifyAndSecureDirectoryFD(createdFD)
    }

    private static func verifyAndSecureDirectoryFD(_ fd: Int32) throws {
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Recording staging path is not a directory.", zh: "录屏暂存路径不是目录。")
            )
        }
        guard st.st_uid == getuid() else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Recording staging directory is not owned by the current user.", zh: "录屏暂存目录不属于当前用户。")
            )
        }
        if (st.st_mode & 0o777) != 0o700 {
            guard fchmod(fd, 0o700) == 0 else {
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text("Could not secure recording staging directory permissions.", zh: "无法设置录屏暂存目录权限。")
                )
            }
        }
    }

    /// Opens the immediate parent directory of `url` with `O_NOFOLLOW` and extracts its validated
    /// leaf filename, rejecting symlinks on both the immediate parent directory and the leaf entry.
    private static func openParentDirectory(for url: URL) throws -> (parentFD: Int32, fileName: String) {
        guard url.isFileURL, !url.path.isEmpty else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Invalid recording output URL.", zh: "录屏输出路径无效。")
            )
        }
        guard !url.pathComponents.contains("..") else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Output path must not contain traversal segments.", zh: "输出路径不能包含上级目录跳转。")
            )
        }

        let cleanPath = PrivateFileSecurity.normalizedPath(url.path)
        guard cleanPath != "/" else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Recording output path is not a regular file.", zh: "录屏输出路径不是常规文件。")
            )
        }
        let cleanURL = URL(fileURLWithPath: cleanPath)
        let fileName = cleanURL.lastPathComponent
        guard PrivateFileSecurity.isValidSinglePathComponent(fileName) else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Recording output path is not a regular file.", zh: "录屏输出路径不是常规文件。")
            )
        }

        let parentPath = PrivateFileSecurity.normalizedPath(cleanURL.deletingLastPathComponent().path)
        let parentFD = Darwin.open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Could not access the recording output location.", zh: "无法访问录屏输出位置。")
            )
        }
        return (parentFD, fileName)
    }

    /// Validates an output file URL before creating a writer/encoder, rejecting symlinks,
    /// directories, traversal segments, or foreign-owned files, and safely unlinking an existing regular file.
    static func validateOutputURLForWriting(_ url: URL) throws {
        let (parentFD, fileName) = try openParentDirectory(for: url)
        defer { Darwin.close(parentFD) }

        var st = stat()
        if fstatat(parentFD, fileName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            let fileType = st.st_mode & S_IFMT
            if fileType == S_IFLNK {
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text("Refusing to write recording to a symbolic link.", zh: "无法将录屏写入符号链接。")
                )
            }
            guard fileType == S_IFREG else {
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text("Recording output path is not a regular file.", zh: "录屏输出路径不是常规文件。")
                )
            }
            guard st.st_uid == getuid() else {
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text("Recording output file is not owned by the current user.", zh: "录屏输出文件不属于当前用户。")
                )
            }
            // `unlinkat(..., 0)` refuses to delete directories and never follows leaf symlinks.
            if unlinkat(parentFD, fileName, 0) != 0 && errno != ENOENT {
                let reason = String(cString: strerror(errno))
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text(
                        "Could not replace existing output file: \(reason)",
                        zh: "无法覆盖现有输出文件：\(reason)"
                    )
                )
            }
        } else if errno != ENOENT {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Could not access the recording output location.", zh: "无法访问录屏输出位置。")
            )
        }
    }

    /// Atomically creates an empty `0600` regular file at `url` without following symlinks
    /// (used by encoders like ImageIO that overwrite an existing path on finalize).
    static func createRestrictedEmptyFile(at url: URL) throws {
        let (parentFD, fileName) = try openParentDirectory(for: url)
        defer { Darwin.close(parentFD) }

        let fd = openat(parentFD, fileName, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let reason = String(cString: strerror(errno))
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text(
                    "Could not create recording output file: \(reason)",
                    zh: "无法创建录屏输出文件：\(reason)"
                )
            )
        }
        defer { Darwin.close(fd) }
        _ = fchmod(fd, 0o600)
    }

    /// Atomically creates an unlinked, private `0600` read/write spool file at `url` (replacing any
    /// stale regular file at that path), disables OS page-cache retention via `F_NOCACHE`, and
    /// immediately unlinks the directory entry so the kernel reclaims disk blocks automatically on
    /// close or crash with zero path exposure.
    static func createRestrictedSpoolFile(at url: URL) throws -> Int32 {
        try validateOutputURLForWriting(url)
        let (parentFD, fileName) = try openParentDirectory(for: url)
        defer { Darwin.close(parentFD) }

        let fd = openat(parentFD, fileName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let reason = String(cString: strerror(errno))
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text(
                    "Could not create recording spool file: \(reason)",
                    zh: "无法创建录屏缓存文件：\(reason)"
                )
            )
        }
        _ = fchmod(fd, 0o600)
        _ = fcntl(fd, F_NOCACHE, 1)
        if unlinkat(parentFD, fileName, 0) != 0 && errno != ENOENT {
            let reason = String(cString: strerror(errno))
            _ = Darwin.close(fd)
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text(
                    "Could not unlink recording spool file: \(reason)",
                    zh: "无法解除录屏缓存文件链接：\(reason)"
                )
            )
        }
        return fd
    }

    /// Re-validates `url` immediately before encoder finalization so a symlink or foreign file
    /// planted during a long recording session cannot be written through.
    static func verifyOutputURLForFinalize(_ url: URL) throws {
        let (parentFD, fileName) = try openParentDirectory(for: url)
        defer { Darwin.close(parentFD) }

        var st = stat()
        if fstatat(parentFD, fileName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            let fileType = st.st_mode & S_IFMT
            if fileType == S_IFLNK {
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text("Refusing to write recording to a symbolic link.", zh: "无法将录屏写入符号链接。")
                )
            }
            guard fileType == S_IFREG else {
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text("Recording output path is not a regular file.", zh: "录屏输出路径不是常规文件。")
                )
            }
            guard st.st_uid == getuid() else {
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text("Recording output file is not owned by the current user.", zh: "录屏输出文件不属于当前用户。")
                )
            }
            guard st.st_nlink == 1 else {
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text("Refusing to write recording to a hard-linked file.", zh: "无法将录屏写入硬链接文件。")
                )
            }
        } else if errno != ENOENT {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Could not access the recording output location.", zh: "无法访问录屏输出位置。")
            )
        }
    }

    /// Opens `url` for streaming encoder finalization without path TOCTOU, rejecting symlinks,
    /// directories, foreign-owned files, or hard-linked targets, and truncates/enforces `0600`.
    static func openVerifiedOutputFileForFinalize(at url: URL) throws -> Int32 {
        let (parentFD, fileName) = try openParentDirectory(for: url)
        defer { Darwin.close(parentFD) }

        let existingFD = openat(parentFD, fileName, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if existingFD >= 0 {
            var st = stat()
            guard fstat(existingFD, &st) == 0 else {
                _ = Darwin.close(existingFD)
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text("Could not access the recording output location.", zh: "无法访问录屏输出位置。")
                )
            }
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                _ = Darwin.close(existingFD)
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text("Recording output path is not a regular file.", zh: "录屏输出路径不是常规文件。")
                )
            }
            guard st.st_uid == getuid() else {
                _ = Darwin.close(existingFD)
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text("Recording output file is not owned by the current user.", zh: "录屏输出文件不属于当前用户。")
                )
            }
            guard st.st_nlink == 1 else {
                _ = Darwin.close(existingFD)
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text("Refusing to write recording to a hard-linked file.", zh: "无法将录屏写入硬链接文件。")
                )
            }
            let currentFlags = fcntl(existingFD, F_GETFL)
            if currentFlags >= 0 {
                _ = fcntl(existingFD, F_SETFL, currentFlags & ~O_NONBLOCK)
            }
            guard ftruncate(existingFD, 0) == 0 else {
                let reason = String(cString: strerror(errno))
                _ = Darwin.close(existingFD)
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text(
                        "Could not prepare recording output file: \(reason)",
                        zh: "无法准备录屏输出文件：\(reason)"
                    )
                )
            }
            _ = fchmod(existingFD, 0o600)
            return existingFD
        }

        let openErr = errno
        if openErr == ELOOP {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Refusing to write recording to a symbolic link.", zh: "无法将录屏写入符号链接。")
            )
        }
        if openErr == EISDIR {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Recording output path is not a regular file.", zh: "录屏输出路径不是常规文件。")
            )
        }
        guard openErr == ENOENT else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Could not access the recording output location.", zh: "无法访问录屏输出位置。")
            )
        }

        let createdFD = openat(parentFD, fileName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard createdFD >= 0 else {
            let reason = String(cString: strerror(errno))
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text(
                    "Could not create recording output file: \(reason)",
                    zh: "无法创建录屏输出文件：\(reason)"
                )
            )
        }
        _ = fchmod(createdFD, 0o600)
        return createdFD
    }

    /// Returns the dedicated per-session temporary directory URL paired with `outputURL`.
    static func tempSubdirectoryURL(for outputURL: URL) -> URL {
        outputURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(outputURL.lastPathComponent)\(tempSessionDirectorySuffix)", isDirectory: true)
    }

    /// Creates and verifies a dedicated per-session `0700` temporary subdirectory paired with `outputURL`.
    static func createPrivateTempSubdirectory(for outputURL: URL) throws -> URL {
        let dirURL = tempSubdirectoryURL(for: outputURL)
        let (parentFD, dirName) = try openParentDirectory(for: dirURL)
        defer { Darwin.close(parentFD) }

        if mkdirat(parentFD, dirName, 0o700) != 0 && errno != EEXIST {
            let reason = String(cString: strerror(errno))
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text(
                    "Could not create recording temporary directory: \(reason)",
                    zh: "无法创建录屏临时目录：\(reason)"
                )
            )
        }

        let dirFD = openat(parentFD, dirName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Recording temporary path failed security verification.", zh: "录屏临时目录安全校验失败。")
            )
        }
        defer { Darwin.close(dirFD) }
        try verifyAndSecureDirectoryFD(dirFD)
        return dirURL
    }

    /// Safely removes a user-owned private temporary subdirectory and its owned contents without
    /// following symlinks.
    static func removePrivateSubdirectoryIfPresent(at dirURL: URL) {
        guard let (parentFD, dirName) = try? openParentDirectory(for: dirURL) else { return }
        defer { Darwin.close(parentFD) }
        removeOwnedDirectoryTree(parentFD: parentFD, name: dirName, maxDepth: 3)
    }

    private static func removeOwnedDirectoryTree(parentFD: Int32, name: String, maxDepth: Int) {
        var st = stat()
        guard fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid()
        else {
            return
        }

        let childFD = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard childFD >= 0 else { return }

        var fdStat = stat()
        guard fstat(childFD, &fdStat) == 0,
              (fdStat.st_mode & S_IFMT) == S_IFDIR,
              fdStat.st_uid == getuid(),
              fdStat.st_dev == st.st_dev,
              fdStat.st_ino == st.st_ino
        else {
            _ = Darwin.close(childFD)
            return
        }

        guard let dirStream = fdopendir(childFD) else {
            _ = Darwin.close(childFD)
            return
        }

        var childNames: [String] = []
        while let entryPtr = readdir(dirStream) {
            let entryName: String = withUnsafeBytes(of: &entryPtr.pointee.d_name) { raw in
                let bound = raw.bindMemory(to: CChar.self)
                guard let base = bound.baseAddress else { return "" }
                return String(cString: base)
            }
            if entryName == "." || entryName == ".." || entryName.isEmpty {
                continue
            }
            childNames.append(entryName)
        }

        let uid = getuid()
        for entryName in childNames {
            var entryStat = stat()
            guard fstatat(childFD, entryName, &entryStat, AT_SYMLINK_NOFOLLOW) == 0,
                  entryStat.st_uid == uid
            else {
                continue
            }
            let fileType = entryStat.st_mode & S_IFMT
            if fileType == S_IFDIR {
                if maxDepth > 0 {
                    removeOwnedDirectoryTree(parentFD: childFD, name: entryName, maxDepth: maxDepth - 1)
                }
            } else if fileType == S_IFREG || fileType == S_IFLNK {
                _ = unlinkat(childFD, entryName, 0)
            }
        }

        _ = closedir(dirStream)
        _ = unlinkat(parentFD, name, AT_REMOVEDIR)
    }

    /// Tightens permissions on a regular output file to `0600` (owner read/write only),
    /// using `open(..., O_NOFOLLOW | O_NONBLOCK)` + `fstat`/`fchmod` to prevent symlink TOCTOU.
    static func restrictFilePermissions(at url: URL) {
        _ = PrivateFileSecurity.restrictRegularFilePermissions(at: url, mode: 0o600, allowHardLinks: false)
    }

    /// Removes `url` only if it is an existing user-owned regular file (never follows leaf symlinks
    /// or recursively removes directories).
    static func removeRegularFileIfPresent(at url: URL) {
        guard let (parentFD, fileName) = try? openParentDirectory(for: url) else { return }
        defer { Darwin.close(parentFD) }

        var st = stat()
        guard fstatat(parentFD, fileName, &st, AT_SYMLINK_NOFOLLOW) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid()
        else {
            return
        }
        _ = unlinkat(parentFD, fileName, 0)
    }

    /// Safely removes stale `CCX-Rec-*` regular files, orphaned `.spool` files, and abandoned
    /// per-session `.tmp` subdirectories in `dir`, using fd-anchored `fdopendir` +
    /// `fstatat(AT_SYMLINK_NOFOLLOW)` + `unlinkat` and inode-matched active-file protection
    /// (immune to `/var` vs `/private/var` path aliasing and symlink swap TOCTOU).
    static func cleanupStagingDirectory(
        at dir: URL,
        olderThan maxAgeSeconds: TimeInterval,
        activeFileURLs: Set<URL> = []
    ) {
        guard dir.isFileURL else { return }
        let safeAge: TimeInterval = maxAgeSeconds.isFinite ? max(0, maxAgeSeconds) : 3600

        let dirFD = Darwin.open(PrivateFileSecurity.normalizedPath(dir.path), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { return }

        var dirStat = stat()
        guard fstat(dirFD, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == getuid()
        else {
            Darwin.close(dirFD)
            return
        }

        // Resolve active files belonging to this exact directory inode to prevent `/var` vs `/private/var` mismatches.
        let resolvedDirPath = dir.resolvingSymlinksInPath().standardizedFileURL.path
        var activeNames: Set<String> = []
        activeNames.reserveCapacity(activeFileURLs.count)
        for activeURL in activeFileURLs where activeURL.isFileURL {
            let cleanActive = URL(fileURLWithPath: PrivateFileSecurity.normalizedPath(activeURL.path))
            let parentPath = PrivateFileSecurity.normalizedPath(cleanActive.deletingLastPathComponent().path)
            var parentStat = stat()
            if stat(parentPath, &parentStat) == 0 {
                if parentStat.st_dev == dirStat.st_dev && parentStat.st_ino == dirStat.st_ino {
                    activeNames.insert(cleanActive.lastPathComponent)
                }
            } else if cleanActive.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == resolvedDirPath {
                activeNames.insert(cleanActive.lastPathComponent)
            }
        }

        guard let dirStream = fdopendir(dirFD) else {
            Darwin.close(dirFD)
            return
        }
        defer { closedir(dirStream) }

        let cutoffEpoch = Date().timeIntervalSince1970 - safeAge
        while let entryPtr = readdir(dirStream) {
            let name: String = withUnsafeBytes(of: &entryPtr.pointee.d_name) { raw in
                let bound = raw.bindMemory(to: CChar.self)
                guard let base = bound.baseAddress else { return "" }
                return String(cString: base)
            }
            let activeLookupName: String
            let expectsDirectory: Bool
            if name.hasPrefix(stagedFilePrefix) {
                activeLookupName = name
                expectsDirectory = false
            } else if name.hasPrefix(".\(stagedFilePrefix)"), name.hasSuffix(".spool") {
                activeLookupName = String(name.dropFirst().dropLast(".spool".count))
                expectsDirectory = false
            } else if name.hasPrefix(".\(stagedFilePrefix)"), name.hasSuffix(tempSessionDirectorySuffix) {
                activeLookupName = String(name.dropFirst().dropLast(tempSessionDirectorySuffix.count))
                expectsDirectory = true
            } else {
                continue
            }
            guard !activeNames.contains(activeLookupName) else { continue }

            var itemStat = stat()
            let expectedFileType = expectsDirectory ? S_IFDIR : S_IFREG
            guard fstatat(dirFD, name, &itemStat, AT_SYMLINK_NOFOLLOW) == 0,
                  (itemStat.st_mode & S_IFMT) == expectedFileType,
                  itemStat.st_uid == getuid()
            else {
                continue
            }

            let isExpired: Bool
            if safeAge == 0 {
                isExpired = true
            } else {
                let birth = TimeInterval(itemStat.st_birthtimespec.tv_sec)
                    + TimeInterval(itemStat.st_birthtimespec.tv_nsec) / 1_000_000_000
                let mtime = TimeInterval(itemStat.st_mtimespec.tv_sec)
                    + TimeInterval(itemStat.st_mtimespec.tv_nsec) / 1_000_000_000
                let effectiveTimestamp = birth > 0 ? max(birth, mtime) : mtime
                isExpired = effectiveTimestamp < cutoffEpoch
            }
            guard isExpired else { continue }

            if expectsDirectory {
                removeOwnedDirectoryTree(parentFD: dirFD, name: name, maxDepth: 3)
            } else {
                _ = unlinkat(dirFD, name, 0)
            }
        }
    }
}
