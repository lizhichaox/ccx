import AppKit
@testable import CCX
import CCXCore
import CCXRecord
import Darwin
import Foundation
import XCTest

@MainActor
final class AppRecordingSaveQueueTests: XCTestCase {
    private var tempRoot: URL!
    private var defaultsSuiteName: String!
    private var userDefaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CCXSaveQueueTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defaultsSuiteName = "com.lizhichaox.ccx.tests.savequeue.\(UUID().uuidString)"
        userDefaults = UserDefaults(suiteName: defaultsSuiteName)!
    }

    override func tearDown() async throws {
        if let defaultsSuiteName {
            userDefaults?.removePersistentDomain(forName: defaultsSuiteName)
        }
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    private func makeRecordingResult(
        name: String,
        format: RecordingFormat = .mp4,
        contents: String
    ) throws -> RecordingResult {
        let url = tempRoot.appendingPathComponent(name)
        let data = Data(contents.utf8)
        try data.write(to: url)
        return RecordingResult(
            fileURL: url,
            format: format,
            duration: 3.0,
            fileSizeBytes: Int64(data.count),
            pixelSize: CGSize(width: 640, height: 480),
            screenRect: CGRect(x: 0, y: 0, width: 320, height: 240)
        )
    }

    private func waitUntil(timeoutSeconds: TimeInterval = 2.0, condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() && Date() < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testRecordingSaveQueueSerializesSavesWithoutOverwrite() async throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let clipboardStore = ClipboardStore(pasteboard: pasteboard, userDefaults: userDefaults)
        let arbiter = ActivityArbiter()

        var presentedResults: [RecordingResult] = []
        var completions: [@MainActor (URL?) -> Void] = []
        var notices: [String] = []

        let coordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            pasteboardDirectoryProvider: { [tempRoot] in
                tempRoot!.appendingPathComponent("Pasteboard", isDirectory: true)
            },
            recordingSavePanelPresenter: { result, _, _, completion in
                presentedResults.append(result)
                completions.append(completion)
                return nil
            }
        )
        coordinator.onNotice = { message, _ in
            notices.append(message)
        }

        let first = try makeRecordingResult(name: "first.mp4", format: .mp4, contents: "VIDEO-ONE")
        let second = try makeRecordingResult(name: "second.mov", format: .mov, contents: "VIDEO-TWO")
        let dest1 = tempRoot.appendingPathComponent("saved-first.mp4")
        let dest2 = tempRoot.appendingPathComponent("saved-second.mov")

        var firstCompleted: Bool?
        var secondCompleted: Bool?

        coordinator.presentSavePanel(for: first) { firstCompleted = $0 }
        coordinator.presentSavePanel(for: second) { secondCompleted = $0 }

        // Second recording must queue rather than overwriting the active save panel.
        XCTAssertEqual(presentedResults.count, 1)
        XCTAssertEqual(presentedResults.first, first)
        XCTAssertEqual(coordinator.activeRecordingSave, first)
        XCTAssertEqual(coordinator.pendingRecordingSaveCount, 1)
        XCTAssertTrue(coordinator.isPresentingSavePanel)
        XCTAssertTrue(arbiter.isActive(.savePanel))
        XCTAssertFalse(arbiter.canTerminateNow)
        XCTAssertFalse(notices.isEmpty)

        // Complete save #1 and wait for background move + automatic dequeue of save #2.
        completions[0](dest1)
        await waitUntil { presentedResults.count == 2 }

        XCTAssertEqual(firstCompleted, true)
        XCTAssertEqual(try Data(contentsOf: dest1), Data("VIDEO-ONE".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.fileURL.path))
        XCTAssertEqual(presentedResults[1], second)
        XCTAssertEqual(coordinator.activeRecordingSave, second)
        XCTAssertEqual(coordinator.pendingRecordingSaveCount, 0)

        // Complete save #2 and confirm both files remain intact with zero overwrite.
        completions[1](dest2)
        await waitUntil { !coordinator.isPresentingSavePanel && arbiter.canTerminateNow }

        XCTAssertEqual(secondCompleted, true)
        XCTAssertEqual(try Data(contentsOf: dest1), Data("VIDEO-ONE".utf8))
        XCTAssertEqual(try Data(contentsOf: dest2), Data("VIDEO-TWO".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.fileURL.path))
        XCTAssertNil(coordinator.activeRecordingSave)
        XCTAssertTrue(arbiter.canTerminateNow)
    }

    func testCancelPreservesFileWithCompletionAndCleansOwnedRegularFileWithoutCompletion() async throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let clipboardStore = ClipboardStore(pasteboard: pasteboard, userDefaults: userDefaults)
        let arbiter = ActivityArbiter()

        var completions: [@MainActor (URL?) -> Void] = []
        let coordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            recordingSavePanelPresenter: { _, _, _, completion in
                completions.append(completion)
                return nil
            }
        )

        // 1. With onComplete callback (from RecordingCoordinator): Cancel preserves source file.
        let preserved = try makeRecordingResult(name: "preserved.mp4", contents: "KEEP-ME")
        var preservedResult: Bool?
        coordinator.presentSavePanel(for: preserved) { preservedResult = $0 }
        completions[0](nil)

        XCTAssertEqual(preservedResult, false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: preserved.fileURL.path))
        XCTAssertFalse(coordinator.isPresentingSavePanel)
        XCTAssertTrue(arbiter.canTerminateNow)

        // 2. Without onComplete callback (standalone fallback): Cancel unlinks owned regular file.
        let disposable = try makeRecordingResult(name: "disposable.mp4", contents: "DELETE-ME")
        coordinator.presentSavePanel(for: disposable, onComplete: nil)
        completions[1](nil)

        XCTAssertFalse(FileManager.default.fileExists(atPath: disposable.fileURL.path))
        XCTAssertTrue(arbiter.canTerminateNow)

        // 3. Symlink path must NOT be unlinked or followed by PrivateFileSecurity cleanup.
        let victimTarget = tempRoot.appendingPathComponent("victim.txt")
        try Data("DO-NOT-DELETE".utf8).write(to: victimTarget)
        let symlinkURL = tempRoot.appendingPathComponent("symlink.mp4")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: victimTarget)
        let symlinkRecording = RecordingResult(
            fileURL: symlinkURL,
            format: .mp4,
            duration: 1.0,
            fileSizeBytes: 13,
            pixelSize: CGSize(width: 100, height: 100),
            screenRect: CGRect(x: 0, y: 0, width: 100, height: 100)
        )
        coordinator.presentSavePanel(for: symlinkRecording, onComplete: nil)
        completions[2](nil)

        var st = stat()
        XCTAssertEqual(Darwin.lstat(symlinkURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(try Data(contentsOf: victimTarget), Data("DO-NOT-DELETE".utf8))
    }

    func testSaveFailureDiscardCleansUpAndDrainsNextQueuedRecording() async throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let clipboardStore = ClipboardStore(pasteboard: pasteboard, userDefaults: userDefaults)
        let arbiter = ActivityArbiter()

        var presented: [RecordingResult] = []
        var completions: [@MainActor (URL?) -> Void] = []
        var failurePromptCalled = false

        let coordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            recordingSavePanelPresenter: { result, _, _, completion in
                presented.append(result)
                completions.append(completion)
                return nil
            },
            recordingSaveFailurePrompt: { _, _ in
                failurePromptCalled = true
                return false // Discard Recording
            }
        )

        let failing = try makeRecordingResult(name: "failing.mp4", contents: "FAIL-DATA")
        let queued = try makeRecordingResult(name: "queued.gif", format: .gif, contents: "GIF-DATA")
        let missingParentTarget = tempRoot
            .appendingPathComponent("nonexistent-dir", isDirectory: true)
            .appendingPathComponent("out.mp4")
        let validTarget = tempRoot.appendingPathComponent("out.gif")

        coordinator.presentSavePanel(for: failing)
        coordinator.presentSavePanel(for: queued)
        XCTAssertEqual(presented.count, 1)

        completions[0](missingParentTarget)
        await waitUntil { presented.count == 2 }

        XCTAssertTrue(failurePromptCalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failing.fileURL.path))
        XCTAssertEqual(presented[1], queued)

        completions[1](validTarget)
        await waitUntil { !coordinator.isPresentingSavePanel && arbiter.canTerminateNow }
        XCTAssertEqual(try Data(contentsOf: validTarget), Data("GIF-DATA".utf8))
    }

    func testTerminationCleanupRemovesOwnedFilesAndPreservesSymlinkTargets() throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let clipboardStore = ClipboardStore(pasteboard: pasteboard, userDefaults: userDefaults)
        let arbiter = ActivityArbiter()

        let coordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            recordingSavePanelPresenter: { _, _, _, _ in nil }
        )

        let active = try makeRecordingResult(name: "active.mp4", contents: "ACTIVE")
        let queued = try makeRecordingResult(name: "queued.mp4", contents: "QUEUED")
        let victim = tempRoot.appendingPathComponent("keep-victim.dat")
        try Data("SAFE".utf8).write(to: victim)
        let link = tempRoot.appendingPathComponent("link-queued.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: victim)
        let symlinkQueued = RecordingResult(
            fileURL: link,
            format: .mp4,
            duration: 1.0,
            fileSizeBytes: 4,
            pixelSize: CGSize(width: 64, height: 64),
            screenRect: CGRect(x: 0, y: 0, width: 64, height: 64)
        )

        coordinator.presentSavePanel(for: active)
        coordinator.presentSavePanel(for: queued)
        coordinator.presentSavePanel(for: symlinkQueued)
        XCTAssertEqual(coordinator.pendingRecordingSaveCount, 2)

        coordinator.cleanupPendingRecordingSavesOnTerminate()

        XCTAssertNil(coordinator.activeRecordingSave)
        XCTAssertEqual(coordinator.pendingRecordingSaveCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: active.fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: queued.fileURL.path))
        XCTAssertEqual(try Data(contentsOf: victim), Data("SAFE".utf8))
    }

    func testCopyRecordingToPasteboardAndOwnedOnlyClipboardClear() async throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let clipboardStore = ClipboardStore(pasteboard: pasteboard, userDefaults: userDefaults)
        let arbiter = ActivityArbiter()
        let pasteDir = tempRoot.appendingPathComponent("PrivatePasteboard", isDirectory: true)

        var updatedCount = 0
        let coordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            pasteboardDirectoryProvider: { pasteDir }
        )
        coordinator.onClipboardOrHistoryUpdated = {
            updatedCount += 1
        }

        let recording = try makeRecordingResult(name: "clip.mp4", format: .mp4, contents: "CLIP-BYTES")
        coordinator.copyRecordingToPasteboard(recording)

        await waitUntil { updatedCount == 1 && arbiter.canTerminateNow }

        XCTAssertTrue(clipboardStore.ownsCurrentPasteboardContent)
        XCTAssertTrue(PrivateFileSecurity.isOwnedRealDirectory(at: pasteDir))
        let stagedFiles = try FileManager.default.contentsOfDirectory(at: pasteDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(stagedFiles.count, 1)
        XCTAssertTrue(PrivateFileSecurity.isOwnedRegularFile(at: stagedFiles[0], requireMode: 0o600))

        // Clearing owned clipboard removes CCX's own item.
        clipboardStore.clearHistoryAndOwnedClipboard()
        XCTAssertFalse(clipboardStore.ownsCurrentPasteboardContent)
        XCTAssertFalse(clipboardStore.hasPasteboardContent)

        // External app writes to pasteboard: clearHistoryAndOwnedClipboard MUST preserve it.
        pasteboard.writeString("External App Secret Note")
        XCTAssertFalse(clipboardStore.ownsCurrentPasteboardContent)
        XCTAssertTrue(clipboardStore.hasPasteboardContent)

        clipboardStore.clearHistoryAndOwnedClipboard()
        XCTAssertTrue(clipboardStore.hasPasteboardContent)
        XCTAssertEqual(pasteboard.string(), "External App Secret Note")
    }

    func testFileNamingAndUserFriendlyErrorScrubbing() {
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let pngName = AppFileSaveCoordinator.defaultPNGFileName(for: fixedDate)
        let mp4Name = AppFileSaveCoordinator.defaultRecordingFileName(for: fixedDate, format: .mp4)
        let gifName = AppFileSaveCoordinator.defaultRecordingFileName(for: fixedDate, format: .gif)

        XCTAssertTrue(pngName.hasPrefix("CCX-"))
        XCTAssertTrue(pngName.hasSuffix(".png"))
        XCTAssertTrue(mp4Name.hasSuffix(".mp4"))
        XCTAssertTrue(gifName.hasSuffix(".gif"))

        CCXL10n.withLanguageForTesting(.en) {
            let scrubbed = AppFileSaveCoordinator.userFriendlyNotice(
                "Error Domain=NSCocoaErrorDomain Code=513"
            )
            XCTAssertFalse(scrubbed.contains("NSCocoaErrorDomain"))
            XCTAssertFalse(scrubbed.contains("Error Domain="))

            let permMsg = AppFileSaveCoordinator.userFriendlySaveError(CocoaError(.fileWriteNoPermission))
            XCTAssertTrue(permMsg.contains("permission"))
        }
    }
}
