import AppKit
import CCXCore
import Darwin
import Foundation

/// Relaunches CCX so macOS applies a freshly granted Screen Recording permission.
@MainActor
enum AppRelauncher {
    /// Returns the normalized path to the running `.app` bundle when it is a real, non-symlink
    /// directory and the process has a valid PID.
    static func validatedBundlePath(
        for bundleURL: URL = Bundle.main.bundleURL,
        pid: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> String? {
        guard bundleURL.isFileURL else { return nil }
        let path = PrivateFileSecurity.normalizedPath(bundleURL.path)
        guard !path.isEmpty else { return nil }
        let normalizedURL = URL(fileURLWithPath: path, isDirectory: true)
        var st = stat()
        guard normalizedURL.pathExtension == "app",
              Darwin.lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              pid > 1
        else {
            return nil
        }
        return path
    }

    static let sanitizedHelperEnvironment: [String: String] = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "LC_ALL": "C",
    ]

    /// Builds a detached relaunch helper `Process` configured with a sanitized minimal environment.
    static func makeRelaunchProcess(
        bundlePath: String,
        pid: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.environment = sanitizedHelperEnvironment
        // Wait for this process to exit (bounded to 5s) before reopening via LaunchServices,
        // exiting quietly if the process is still alive.
        process.arguments = [
            "-c",
            "pid=$1; app=$2; i=0; while /bin/kill -0 \"$pid\" 2>/dev/null && [ \"$i\" -lt 50 ]; do /bin/sleep 0.1; i=$((i+1)); done; if /bin/kill -0 \"$pid\" 2>/dev/null; then exit 0; fi; exec /usr/bin/open -- \"$app\"",
            "ccx-relaunch",
            String(pid),
            bundlePath,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    /// Spawns the detached relaunch helper without calling `NSApp.terminate(nil)`.
    /// Call only once termination is confirmed (e.g. inside `applicationWillTerminate`).
    @discardableResult
    static func spawnRelaunchHelper() -> Bool {
        guard let path = validatedBundlePath() else {
            return false
        }
        let process = makeRelaunchProcess(bundlePath: path)
        do {
            try process.run()
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    static func relaunch() -> Bool {
        guard spawnRelaunchHelper() else {
            NSSound.beep()
            return false
        }
        NSApp.terminate(nil)
        return true
    }
}
