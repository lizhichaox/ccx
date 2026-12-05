@testable import CCXCore
import Darwin
import Foundation
import XCTest

final class PrivateFileSecurityTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ccx-private-sec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func posixMode(at url: URL) throws -> mode_t {
        var st = stat()
        guard Darwin.lstat(PrivateFileSecurity.normalizedPath(url.path), &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return st.st_mode & 0o777
    }

    func testNormalizedPathStripsTrailingSlashesAndPreservesRoot() {
        XCTAssertEqual(PrivateFileSecurity.normalizedPath("/"), "/")
        XCTAssertEqual(PrivateFileSecurity.normalizedPath("///"), "/")
        XCTAssertEqual(PrivateFileSecurity.normalizedPath("/tmp/ccx/"), "/tmp/ccx")
        XCTAssertEqual(PrivateFileSecurity.normalizedPath("/tmp/ccx///"), "/tmp/ccx")
        XCTAssertEqual(PrivateFileSecurity.normalizedPath(""), "")
    }

    func testEnsurePrivateDirectoryCreatesSelfHeals0700AndRejectsSymlinksAndFiles() throws {
        let root = try makeTempDir()

        // Creates nested directory with 0o700 permissions.
        let nestedDir = root.appendingPathComponent("a/b/private", isDirectory: true)
        XCTAssertTrue(PrivateFileSecurity.ensurePrivateDirectory(at: nestedDir))
        XCTAssertTrue(PrivateFileSecurity.isOwnedRealDirectory(at: nestedDir))
        XCTAssertEqual(try posixMode(at: nestedDir), 0o700)

        // Loosening permissions to 0o755 is self-healed back to 0o700 via fd-anchored fchmod.
        XCTAssertEqual(Darwin.chmod(nestedDir.path, 0o755), 0)
        XCTAssertEqual(try posixMode(at: nestedDir), 0o755)
        XCTAssertTrue(PrivateFileSecurity.ensurePrivateDirectory(at: nestedDir))
        XCTAssertEqual(try posixMode(at: nestedDir), 0o700)

        // Rejects symlink to real directory without mutating target permissions.
        let targetDir = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(targetDir.path, 0o755), 0)
        let symlinkDir = root.appendingPathComponent("symlink-dir", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: targetDir)

        XCTAssertFalse(PrivateFileSecurity.ensurePrivateDirectory(at: symlinkDir))
        XCTAssertFalse(PrivateFileSecurity.isOwnedRealDirectory(at: symlinkDir))
        XCTAssertEqual(try posixMode(at: targetDir), 0o755)

        // Rejects regular file and non-file URLs.
        let regularFile = root.appendingPathComponent("file.txt", isDirectory: false)
        try Data("hello".utf8).write(to: regularFile)
        XCTAssertFalse(PrivateFileSecurity.ensurePrivateDirectory(at: regularFile))
        XCTAssertFalse(PrivateFileSecurity.isOwnedRealDirectory(at: regularFile))
        XCTAssertFalse(PrivateFileSecurity.ensurePrivateDirectory(at: URL(string: "https://example.com")!))
    }

    func testRemoveOwnedRegularFileIfPresentEnforcesFDAnchoredChecks() throws {
        let root = try makeTempDir()

        // Unlinks owned single-link regular file.
        let regular = root.appendingPathComponent("regular.bin", isDirectory: false)
        try Data("payload".utf8).write(to: regular)
        XCTAssertTrue(PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: regular))
        XCTAssertFalse(FileManager.default.fileExists(atPath: regular.path))

        // Already-absent file in a real directory returns true.
        let missing = root.appendingPathComponent("missing.bin", isDirectory: false)
        XCTAssertTrue(PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: missing))

        // Refuses leaf symlink and leaves both symlink and target untouched.
        let victim = root.appendingPathComponent("victim.txt", isDirectory: false)
        try Data("keep".utf8).write(to: victim)
        let symlink = root.appendingPathComponent("link.txt", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: victim)
        XCTAssertFalse(PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: symlink))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))
        var linkStat = stat()
        XCTAssertEqual(Darwin.lstat(symlink.path, &linkStat), 0)
        XCTAssertEqual(linkStat.st_mode & S_IFMT, S_IFLNK)

        // Refuses directory.
        let subdir = root.appendingPathComponent("subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        XCTAssertFalse(PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: subdir))
        XCTAssertTrue(FileManager.default.fileExists(atPath: subdir.path))

        // Refuses hard-linked file by default (st_nlink > 1), allows when allowHardLinks: true.
        let hardOrigin = root.appendingPathComponent("hard-origin.txt", isDirectory: false)
        let hardAlias = root.appendingPathComponent("hard-alias.txt", isDirectory: false)
        try Data("shared".utf8).write(to: hardOrigin)
        XCTAssertEqual(Darwin.link(hardOrigin.path, hardAlias.path), 0)

        XCTAssertFalse(PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: hardAlias))
        XCTAssertTrue(FileManager.default.fileExists(atPath: hardAlias.path))
        XCTAssertTrue(PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: hardAlias, allowHardLinks: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: hardAlias.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: hardOrigin.path))

        // Refuses file addressed through a symlinked immediate parent directory.
        let realChildDir = root.appendingPathComponent("real-parent", isDirectory: true)
        try FileManager.default.createDirectory(at: realChildDir, withIntermediateDirectories: true)
        let protectedFile = realChildDir.appendingPathComponent("protected.txt", isDirectory: false)
        try Data("protected".utf8).write(to: protectedFile)
        let symlinkParent = root.appendingPathComponent("symlink-parent", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkParent, withDestinationURL: realChildDir)
        let viaSymlinkParent = symlinkParent.appendingPathComponent("protected.txt", isDirectory: false)

        XCTAssertFalse(PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: viaSymlinkParent))
        XCTAssertTrue(FileManager.default.fileExists(atPath: protectedFile.path))

        // Refuses path traversal segments.
        let traversalURL = URL(fileURLWithPath: root.path + "/real-parent/../victim.txt")
        XCTAssertFalse(PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: traversalURL))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victim.path))
    }

    func testReadOwnedRegularFileSelfHeals0600EnforcesCapAndRejectsSymlinks() throws {
        let root = try makeTempDir()
        let file = root.appendingPathComponent("secret.dat", isDirectory: false)
        let payload = Data("top-secret-bytes".utf8)
        try payload.write(to: file)
        XCTAssertEqual(Darwin.chmod(file.path, 0o644), 0)

        // Read without self-healing preserves existing mode.
        let readNoHeal = PrivateFileSecurity.readOwnedRegularFile(
            at: file,
            maxBytes: payload.count,
            selfHealPermissions: false
        )
        XCTAssertEqual(readNoHeal, payload)
        XCTAssertEqual(try posixMode(at: file), 0o644)

        // Read with self-healing tightens mode to 0o600 via fd-anchored fchmod.
        let readHeal = PrivateFileSecurity.readOwnedRegularFile(
            at: file,
            maxBytes: payload.count,
            selfHealPermissions: true
        )
        XCTAssertEqual(readHeal, payload)
        XCTAssertEqual(try posixMode(at: file), 0o600)

        // Enforces strict maxBytes cap.
        XCTAssertNil(PrivateFileSecurity.readOwnedRegularFile(
            at: file,
            maxBytes: payload.count - 1,
            selfHealPermissions: false
        ))

        // Rejects symlink without modifying target permissions.
        let other = root.appendingPathComponent("other.dat", isDirectory: false)
        try payload.write(to: other)
        XCTAssertEqual(Darwin.chmod(other.path, 0o644), 0)
        let link = root.appendingPathComponent("link.dat", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        XCTAssertNil(PrivateFileSecurity.readOwnedRegularFile(
            at: link,
            maxBytes: 1024,
            selfHealPermissions: true
        ))
        XCTAssertEqual(try posixMode(at: other), 0o644)

        // Rejects directory.
        XCTAssertNil(PrivateFileSecurity.readOwnedRegularFile(
            at: root,
            maxBytes: 1024,
            selfHealPermissions: false
        ))
    }

    func testWritePrivateRegularFileAtomicallyEnforces0600AndRefusesSymlinks() throws {
        let root = try makeTempDir()
        let dest = root.appendingPathComponent("index.json", isDirectory: false)
        let initial = Data("{\"v\":1}".utf8)
        let updated = Data("{\"v\":2}".utf8)

        XCTAssertTrue(PrivateFileSecurity.writePrivateRegularFileAtomically(initial, to: dest))
        XCTAssertEqual(try posixMode(at: dest), 0o600)
        XCTAssertEqual(try Data(contentsOf: dest), initial)

        XCTAssertTrue(PrivateFileSecurity.writePrivateRegularFileAtomically(updated, to: dest))
        XCTAssertEqual(try posixMode(at: dest), 0o600)
        XCTAssertEqual(try Data(contentsOf: dest), updated)

        // Refuses to overwrite a symlink destination.
        let victim = root.appendingPathComponent("victim.json", isDirectory: false)
        try initial.write(to: victim)
        let symlinkDest = root.appendingPathComponent("symlink.json", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkDest, withDestinationURL: victim)
        XCTAssertFalse(PrivateFileSecurity.writePrivateRegularFileAtomically(updated, to: symlinkDest))
        XCTAssertEqual(try Data(contentsOf: victim), initial)
    }
}
