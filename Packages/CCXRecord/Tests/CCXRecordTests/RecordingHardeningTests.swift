import AppKit
import CCXCore
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import os
import ScreenCaptureKit
import Testing
@testable import CCXRecord

@Suite("CCXRecord Hardening")
struct RecordingHardeningTests {
    // MARK: - P0: Eliminate Keyboard Hijack During Recording/Paused

    @Test @MainActor func borderAndControlPanelsResignKeyDuringCaptureAndKeepReadyCountdownCompletedShortcuts() throws {
        let suiteName = "CCXRecordKeyFocus-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let region = makeRegion()
        let coordinator = RecordingCoordinator(settingsStore: RecordingSettingsStore(defaults: defaults))
        var outcomes: [RecordingOutcome] = []
        coordinator.startSession(region: region) { outcomes.append($0) }
        defer { coordinator.cancelActiveSession() }

        let borderPanel = try #require(coordinator.borderPanelForTesting)
        let controlPanel = try #require(coordinator.controlPanelForTesting)

        // 1. In `.ready`, both border and control panels can become key so ready shortcuts work.
        #expect(borderPanel.isInteractive)
        #expect(borderPanel.canBecomeKey)
        #expect(controlPanel.canBecomeKey)

        let originalLocalRect = borderPanel.currentRegion.localRect
        let controlWin = controlPanel.windowNumber
        if controlWin > 0 {
            // Arrow key nudges frame in `.ready`.
            #expect(coordinator.handleLocalKeyDown(keyCode: 124, modifiers: [], chars: "", windowNumber: controlWin, isEditingText: false))
            #expect(borderPanel.currentRegion.localRect.minX > originalLocalRect.minX)
        }

        // 2. Entering capture chrome resigns key focus on `borderPanel` and makes it click-through.
        borderPanel.makeKey()
        borderPanel.prepareForCapture(region: borderPanel.currentRegion)
        #expect(!borderPanel.isInteractive)
        #expect(borderPanel.ignoresMouseEvents)
        #expect(!borderPanel.canBecomeKey)
        #expect(!borderPanel.isKeyWindow)

        // 3. In `.countdown`, `controlPanel` can still become key so Return/Space skip & Esc cancel work.
        coordinator.setPhaseForTesting(.countdown(remaining: 3))
        coordinator.refreshChromeForTesting()
        #expect(controlPanel.canBecomeKey)
        #expect(!borderPanel.canBecomeKey)

        // 4. Entering `.recording` resigns key focus from `controlPanel` and prevents re-acquisition.
        coordinator.setPhaseForTesting(.recording)
        coordinator.refreshChromeForTesting()
        #expect(!controlPanel.canBecomeKey)
        #expect(!controlPanel.isKeyWindow)
        #expect(!borderPanel.canBecomeKey)
        #expect(!borderPanel.isKeyWindow)
        controlPanel.makeKey()
        #expect(!controlPanel.isKeyWindow)

        // 5. Entering `.paused` and resuming back to `.recording` never grants key focus.
        coordinator.togglePause()
        #expect(coordinator.phase == .paused)
        #expect(!controlPanel.canBecomeKey)
        #expect(!controlPanel.isKeyWindow)
        controlPanel.makeKey()
        #expect(!controlPanel.isKeyWindow)

        coordinator.togglePause()
        #expect(coordinator.phase == .recording)
        #expect(!controlPanel.canBecomeKey)
        #expect(!controlPanel.isKeyWindow)

        // 6. `.finalizing` also forbids key focus.
        coordinator.setPhaseForTesting(.finalizing)
        coordinator.refreshChromeForTesting()
        #expect(!controlPanel.canBecomeKey)
        #expect(!controlPanel.isKeyWindow)

        // 7. `.completed` restores `canBecomeKey` so completion shortcuts (Cmd+C, Cmd+S, Return) work.
        let fakeResult = RecordingResult(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("ccx-key-focus-\(UUID().uuidString).mp4"),
            format: .mp4,
            duration: 3.0,
            fileSizeBytes: 64_000,
            pixelSize: CGSize(width: 800, height: 600),
            screenRect: region.screenRect
        )
        coordinator.setPhaseForTesting(.completed(fakeResult))
        coordinator.refreshChromeForTesting()
        #expect(controlPanel.canBecomeKey)
        #expect(!borderPanel.canBecomeKey)

        if controlWin > 0 {
            #expect(coordinator.handleLocalKeyDown(keyCode: 8, modifiers: [.command], chars: "c", windowNumber: controlWin, isEditingText: false))
            #expect(!coordinator.isSessionActive)
            if case .copy(let copied)? = outcomes.last {
                #expect(copied == fakeResult)
            } else {
                Issue.record("Expected .copy outcome from Cmd+C in .completed phase")
            }
        }
    }

    // MARK: - P0: Discard Confirmation Pause/Resume & Full-Screen Safe NSAlert

    @Test @MainActor func discardConfirmationPausesActiveRecordingAndTimerConfiguresAlertSpacesAndResumesOnKeep() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccx-discard-pause-\(UUID().uuidString)", isDirectory: true)
        try RecordingFileSecurity.ensureSecureStagingDirectory(at: root)
        defer { try? fm.removeItem(at: root) }

        let suiteName = "CCXRecordDiscardPause-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let region = makeRegion()

        // 1. Discard alert uses [.canJoinAllSpaces, .fullScreenAuxiliary] and NEVER combines .moveToActiveSpace.
        let fakeResult = RecordingResult(
            fileURL: root.appendingPathComponent("CCX-Rec-done.mp4"),
            format: .mp4,
            duration: 4,
            fileSizeBytes: 128_000,
            pixelSize: CGSize(width: 800, height: 600),
            screenRect: region.screenRect
        )
        for alertPhase in [RecordingPhase.recording, RecordingPhase.paused, RecordingPhase.finalizing, RecordingPhase.completed(fakeResult)] {
            let alert = RecordingCoordinator.makeDiscardConfirmationAlert(for: alertPhase)
            let behavior = alert.window.collectionBehavior
            #expect(behavior.contains(.canJoinAllSpaces))
            #expect(behavior.contains(.fullScreenAuxiliary))
            #expect(!behavior.contains(.moveToActiveSpace))
            #expect(alert.window.level.rawValue == NSWindow.Level.statusBar.rawValue + 2)
        }

        // 2. While `.recording` (>= 2s), requestUserDiscard pauses engine & timer BEFORE confirmation,
        //    keeps elapsed frozen during the prompt, and resumes cleanly + reactivates previous app on "Keep".
        do {
            let coordinator = RecordingCoordinator(settingsStore: RecordingSettingsStore(defaults: defaults))
            let stagedURL = root.appendingPathComponent("CCX-Rec-live.mp4")
            try Data("live".utf8).write(to: stagedURL)
            let engine = ScreenRecordingEngine(region: region, settings: RecordingSettings(), outputURL: stagedURL)

            var phaseInsidePrompt: RecordingPhase?
            var timerActiveInsidePrompt: Bool?
            var enginePausedInsidePrompt: Bool?
            var elapsedDeltaInsidePrompt: TimeInterval = -1
            var reactivateCalls = 0

            coordinator.reactivatePreviousAppHandlerForTesting = { _ in
                reactivateCalls += 1
            }
            coordinator.confirmDiscardHandler = {
                phaseInsidePrompt = coordinator.phase
                timerActiveInsidePrompt = coordinator.hasActiveElapsedTimerForTesting
                enginePausedInsidePrompt = engine.isStreamPausedForTesting
                let t0 = coordinator.currentElapsedSeconds()
                Thread.sleep(forTimeInterval: 0.03)
                let t1 = coordinator.currentElapsedSeconds()
                elapsedDeltaInsidePrompt = t1 - t0
                return false
            }

            coordinator.startSession(region: region) { _ in }
            defer { coordinator.cancelActiveSession() }
            coordinator.setStagedFileURLForTesting(stagedURL)
            coordinator.setEngineForTesting(engine)
            coordinator.setPhaseForTesting(.recording)
            coordinator.setElapsedSecondsForTesting(3.5)
            coordinator.startElapsedTimerForTesting()
            coordinator.refreshChromeForTesting()

            #expect(coordinator.hasActiveElapsedTimerForTesting)
            #expect(!engine.isStreamPausedForTesting)

            coordinator.requestDiscardActiveSession()

            // Verified paused BEFORE & DURING modal.
            #expect(phaseInsidePrompt == .paused)
            #expect(timerActiveInsidePrompt == false)
            #expect(enginePausedInsidePrompt == true)
            #expect(elapsedDeltaInsidePrompt == 0)

            // Verified resumed AFTER user chose "Keep", without stealing controlPanel key focus.
            #expect(coordinator.isSessionActive)
            #expect(coordinator.phase == .recording)
            #expect(coordinator.hasActiveElapsedTimerForTesting)
            #expect(!engine.isStreamPausedForTesting)
            #expect(reactivateCalls == 1)
            #expect(coordinator.controlPanelForTesting?.canBecomeKey == false)
            #expect(coordinator.controlPanelForTesting?.isKeyWindow == false)
            #expect(fm.fileExists(atPath: stagedURL.path))
        }

        // 3. When already `.paused` (>= 2s), declining discard keeps recording paused and reactivates previous app.
        do {
            let coordinator = RecordingCoordinator(settingsStore: RecordingSettingsStore(defaults: defaults))
            let stagedURL = root.appendingPathComponent("CCX-Rec-paused.mp4")
            try Data("paused".utf8).write(to: stagedURL)
            let engine = ScreenRecordingEngine(region: region, settings: RecordingSettings(), outputURL: stagedURL)
            engine.pause()

            var reactivateCalls = 0
            coordinator.reactivatePreviousAppHandlerForTesting = { _ in reactivateCalls += 1 }
            coordinator.confirmDiscardHandler = { false }

            coordinator.startSession(region: region) { _ in }
            defer { coordinator.cancelActiveSession() }
            coordinator.setStagedFileURLForTesting(stagedURL)
            coordinator.setEngineForTesting(engine)
            coordinator.setPhaseForTesting(.paused)
            coordinator.setElapsedSecondsForTesting(4.0)
            coordinator.refreshChromeForTesting()

            coordinator.requestDiscardActiveSession()

            #expect(coordinator.isSessionActive)
            #expect(coordinator.phase == .paused)
            #expect(!coordinator.hasActiveElapsedTimerForTesting)
            #expect(engine.isStreamPausedForTesting)
            #expect(reactivateCalls == 1)
        }

        // 4. Confirming discard tears down the paused engine and deletes the staged file.
        do {
            let coordinator = RecordingCoordinator(settingsStore: RecordingSettingsStore(defaults: defaults))
            let stagedURL = root.appendingPathComponent("CCX-Rec-confirm-discard.mp4")
            try Data("discard-me".utf8).write(to: stagedURL)
            let engine = ScreenRecordingEngine(region: region, settings: RecordingSettings(), outputURL: stagedURL)

            var wasPausedBeforeConfirm = false
            coordinator.confirmDiscardHandler = {
                wasPausedBeforeConfirm = (coordinator.phase == .paused) && engine.isStreamPausedForTesting
                return true
            }

            coordinator.startSession(region: region) { _ in }
            coordinator.setStagedFileURLForTesting(stagedURL)
            coordinator.setEngineForTesting(engine)
            coordinator.setPhaseForTesting(.recording)
            coordinator.setElapsedSecondsForTesting(3.0)
            coordinator.startElapsedTimerForTesting()

            coordinator.requestDiscardActiveSession()

            #expect(wasPausedBeforeConfirm)
            #expect(!coordinator.isSessionActive)
            #expect(engine.isCancelledForTesting)
            #expect(!fm.fileExists(atPath: stagedURL.path))
        }
    }

    // MARK: - P1: GIF Spool ENOSPC Fail-Fast & Engine Error Propagation

    @Test func gifEncoderSpoolWriteENOSPCFiresOnErrorOnceAndFinishFailsFastWithoutEncoding() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccx-gif-enospc-\(UUID().uuidString)", isDirectory: true)
        try RecordingFileSecurity.ensureSecureStagingDirectory(at: root)
        defer { try? fm.removeItem(at: root) }

        let gifURL = root.appendingPathComponent("CCX-Rec-enospc.gif")
        let reportedErrors = OSAllocatedUnfairLock<[NSError]>(initialState: [])
        let encoder = try GifRecordingEncoder(
            outputURL: gifURL,
            pixelSize: CGSize(width: 64, height: 48),
            fps: 30,
            onError: { error in
                reportedErrors.withLock { $0.append(error as NSError) }
            }
        )

        // Spool 5 distinct frames cleanly before disk fills up.
        for idx in 0..<5 {
            let pb = try #require(makeSolidBGRAPixelBuffer(width: 64, height: 48, frameIndex: idx))
            encoder.appendVideo(pixelBuffer: pb, pts: CMTime(value: CMTimeValue(idx), timescale: 30))
            _ = await encoder.debugMaterializedFrameCount()
        }
        #expect(await encoder.debugMaterializedFrameCount() == 5)
        #expect(reportedErrors.withLock { $0.isEmpty })

        // Simulate ENOSPC on subsequent spool writes: onError fires exactly once.
        encoder.simulatedSpoolWriteErrnoForTesting = ENOSPC
        for idx in 5..<8 {
            let pb = try #require(makeSolidBGRAPixelBuffer(width: 64, height: 48, frameIndex: idx))
            encoder.appendVideo(pixelBuffer: pb, pts: CMTime(value: CMTimeValue(idx), timescale: 30))
        }
        _ = await encoder.debugMaterializedFrameCount()

        let errors = reportedErrors.withLock { $0 }
        #expect(errors.count == 1)
        #expect(errors.first?.domain == NSPOSIXErrorDomain)
        #expect(errors.first?.code == Int(ENOSPC))

        // finish() must fail fast BEFORE reading spooled frames or running the LZW encode loop.
        let encodeIterations = OSAllocatedUnfairLock<Int>(initialState: 0)
        encoder.onBeforeEncodeFrameForTesting = { _ in
            encodeIterations.withLock { $0 += 1 }
        }

        do {
            _ = try await encoder.finish()
            Issue.record("Expected finish() to throw ENOSPC after spool write failure")
        } catch let err as NSError {
            #expect(err.domain == NSPOSIXErrorDomain)
            #expect(err.code == Int(ENOSPC))
        }
        #expect(encodeIterations.withLock { $0 } == 0)
        #expect(!fm.fileExists(atPath: gifURL.path))
        #expect(await encoder.debugIsDestinationReleased())

        // Repeated finish() deterministically re-throws the same failure without encoding.
        await #expect(throws: Error.self) {
            _ = try await encoder.finish()
        }
        #expect(encodeIterations.withLock { $0 } == 0)
    }

    @Test @MainActor func screenRecordingEngineCancelsAndReportsGifSpoolENOSPCImmediately() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccx-eng-enospc-\(UUID().uuidString)", isDirectory: true)
        try RecordingFileSecurity.ensureSecureStagingDirectory(at: root)
        defer { try? fm.removeItem(at: root) }

        let gifURL = root.appendingPathComponent("CCX-Rec-eng-enospc.gif")
        let gifSettings = RecordingSettings(format: .gif, gifFPS: 30)
        let engine = ScreenRecordingEngine(region: makeRegion(), settings: gifSettings, outputURL: gifURL)

        var reportedWriterErrors: [NSError] = []
        engine.onWriterError = { error in
            reportedWriterErrors.append(error as NSError)
        }

        try await engine.prepareOutputPipelineForTesting(for: gifSettings)
        let encoder = try #require(engine.gifEncoderForTesting)

        let pb0 = try #require(makeSolidBGRAPixelBuffer(width: 64, height: 48, frameIndex: 0))
        encoder.appendVideo(pixelBuffer: pb0, pts: CMTime(value: 0, timescale: 30))
        _ = await encoder.debugMaterializedFrameCount()

        encoder.simulatedSpoolWriteErrnoForTesting = ENOSPC
        let pb1 = try #require(makeSolidBGRAPixelBuffer(width: 64, height: 48, frameIndex: 1))
        encoder.appendVideo(pixelBuffer: pb1, pts: CMTime(value: 1, timescale: 30))

        for _ in 0..<50 where reportedWriterErrors.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(reportedWriterErrors.count == 1)
        #expect(reportedWriterErrors.first?.domain == NSPOSIXErrorDomain)
        #expect(reportedWriterErrors.first?.code == Int(ENOSPC))
        #expect(engine.isCancelledForTesting)
        #expect(!fm.fileExists(atPath: gifURL.path))
    }

    // MARK: - P1: Save As Hides Border Panel & Restores on Cancel

    @Test @MainActor func saveAsHidesBorderPanelAndRestoresOnCancelUnlessDisplayDisconnected() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccx-save-border-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let suiteName = "CCXRecordSaveBorder-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let region = RecordingRegion(
            displayID: 888_888,
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            localRect: CGRect(x: 120, y: 140, width: 400, height: 300),
            screenRect: CGRect(x: 120, y: 140, width: 400, height: 300),
            scale: 2
        )
        let stagedURL = root.appendingPathComponent("CCX-Rec-border-hide.mp4")
        try Data("video".utf8).write(to: stagedURL)
        let result = RecordingResult(
            fileURL: stagedURL,
            format: .mp4,
            duration: 5.0,
            fileSizeBytes: 5,
            pixelSize: CGSize(width: 800, height: 600),
            screenRect: region.screenRect
        )

        let coordinator = RecordingCoordinator(settingsStore: RecordingSettingsStore(defaults: defaults))
        var saveCompletions: [@MainActor (Bool) -> Void] = []
        coordinator.onRequestSavePanel = { _, complete in
            saveCompletions.append(complete)
        }

        coordinator.startSession(region: region) { _ in }
        defer { coordinator.cancelActiveSession() }
        coordinator.setStagedFileURLForTesting(stagedURL)
        coordinator.setPhaseForTesting(.completed(result))
        coordinator.refreshChromeForTesting()

        let borderPanel = try #require(coordinator.borderPanelForTesting)
        let controlPanel = try #require(coordinator.controlPanelForTesting)
        #expect(borderPanel.isVisible)
        #expect(controlPanel.isVisible)

        // Trigger Save As: both border and control panels hide so green border never floats over NSSavePanel.
        controlPanel.onSave?()
        #expect(saveCompletions.count == 1)
        #expect(!borderPanel.isVisible)
        #expect(!controlPanel.isVisible)

        // Cancel Save As: both panels restore cleanly.
        saveCompletions[0](false)
        #expect(borderPanel.isVisible)
        #expect(controlPanel.isVisible)

        // If display disconnects while Save As is in flight, cancel restores controlPanel but keeps border hidden.
        coordinator.screenLookupForTesting = { _ in nil }
        controlPanel.onSave?()
        #expect(saveCompletions.count == 2)
        #expect(!borderPanel.isVisible)
        coordinator.triggerScreenParametersChangedForTesting()
        #expect(coordinator.isBorderHiddenForDisconnectedDisplayForTesting)

        saveCompletions[1](false)
        #expect(!borderPanel.isVisible)
        #expect(controlPanel.isVisible)
    }

    // MARK: - P2: Orphaned Staged Output File Race on Async Cancel / Pipeline Init

    @Test func cancelImmediatelyBeforeDeallocRemovesStagedOutputFilesForGifAndVideo() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccx-orphan-race-\(UUID().uuidString)", isDirectory: true)
        try RecordingFileSecurity.ensureSecureStagingDirectory(at: root)
        defer { try? fm.removeItem(at: root) }

        // 1. GifRecordingEncoder: cancel() + immediate deallocation still removes outputURL.
        let gifURL = root.appendingPathComponent("CCX-Rec-gif-dealloc.gif")
        do {
            let encoder = try GifRecordingEncoder(outputURL: gifURL, pixelSize: CGSize(width: 64, height: 48), fps: 15)
            #expect(fm.fileExists(atPath: gifURL.path))
            encoder.cancel()
        }
        for _ in 0..<50 where fm.fileExists(atPath: gifURL.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!fm.fileExists(atPath: gifURL.path))

        // 2. VideoRecordingWriter (with and without audio): cancel() + immediate deallocation removes outputURL & tempDir.
        for withAudio in [false, true] {
            let mp4URL = root.appendingPathComponent("CCX-Rec-vid-dealloc-\(withAudio).mp4")
            let tempDir: URL
            do {
                let writer = try VideoRecordingWriter(
                    outputURL: mp4URL,
                    format: .mp4,
                    pixelSize: CGSize(width: 64, height: 48),
                    capturesSystemAudio: withAudio,
                    capturesMicrophone: withAudio
                )
                tempDir = writer.tempDirectoryURLForTesting
                // Simulate a staged output file created by AVAssetWriter before cancellation.
                try Data("partial-mp4".utf8).write(to: mp4URL)
                #expect(fm.fileExists(atPath: mp4URL.path))
                #expect(fm.fileExists(atPath: tempDir.path))
                writer.cancel()
            }
            for _ in 0..<50 where fm.fileExists(atPath: mp4URL.path) || fm.fileExists(atPath: tempDir.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!fm.fileExists(atPath: mp4URL.path))
            #expect(!fm.fileExists(atPath: tempDir.path))
        }
    }

    @Test @MainActor func cancellingEngineWhilePrepareOutputPipelineIsInFlightLeavesNoOrphanedFile() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccx-pipeline-race-\(UUID().uuidString)", isDirectory: true)
        try RecordingFileSecurity.ensureSecureStagingDirectory(at: root)
        defer { try? fm.removeItem(at: root) }

        let gifURL = root.appendingPathComponent("CCX-Rec-inflight-cancel.gif")
        let gifSettings = RecordingSettings(format: .gif, gifFPS: 15)
        let engine = ScreenRecordingEngine(region: makeRegion(), settings: gifSettings, outputURL: gifURL)

        let gate = OSAllocatedUnfairLock<(entered: Bool, release: CheckedContinuation<Void, Never>?)>(
            initialState: (false, nil)
        )
        engine.onBeforeCreatePipelineForTesting = {
            await withCheckedContinuation { continuation in
                gate.withLock { state in
                    state.entered = true
                    state.release = continuation
                }
            }
        }

        let prepareTask = Task { @MainActor in
            try await engine.prepareOutputPipelineForTesting(for: gifSettings)
        }

        // Wait until the detached task has entered, then cancel BEFORE GifRecordingEncoder creates `gifURL`.
        for _ in 0..<200 where !gate.withLock({ $0.entered }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(gate.withLock { $0.entered })
        engine.cancel()
        let continuation = gate.withLock { state -> CheckedContinuation<Void, Never>? in
            let next = state.release
            state.release = nil
            return next
        }
        continuation?.resume()

        await #expect(throws: CancellationError.self) {
            try await prepareTask.value
        }
        #expect(!fm.fileExists(atPath: gifURL.path))
    }

    // MARK: - P2: RecordingFileSecurity O_NOFOLLOW on Parent Directory

    @Test func fileSecurityRejectsSymlinkedParentDirectoriesWithONoFollow() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccx-parent-nofollow-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let realDir = root.appendingPathComponent("real-stage", isDirectory: true)
        try RecordingFileSecurity.ensureSecureStagingDirectory(at: realDir)
        let victimFile = realDir.appendingPathComponent("CCX-Rec-victim.mp4")
        let victimPayload = Data("do-not-touch".utf8)
        try victimPayload.write(to: victimFile)

        let symlinkParent = root.appendingPathComponent("symlink-stage")
        try fm.createSymbolicLink(at: symlinkParent, withDestinationURL: realDir)

        let existingViaSymlink = symlinkParent.appendingPathComponent("CCX-Rec-victim.mp4")
        let freshViaSymlink = symlinkParent.appendingPathComponent("CCX-Rec-fresh.gif")
        let spoolViaSymlink = symlinkParent.appendingPathComponent(".CCX-Rec-fresh.gif.spool")

        #expect(throws: Error.self) {
            try RecordingFileSecurity.validateOutputURLForWriting(existingViaSymlink)
        }
        #expect(throws: Error.self) {
            try RecordingFileSecurity.createRestrictedEmptyFile(at: freshViaSymlink)
        }
        #expect(throws: Error.self) {
            _ = try RecordingFileSecurity.createRestrictedSpoolFile(at: spoolViaSymlink)
        }
        #expect(throws: Error.self) {
            try RecordingFileSecurity.verifyOutputURLForFinalize(existingViaSymlink)
        }
        #expect(throws: Error.self) {
            _ = try RecordingFileSecurity.openVerifiedOutputFileForFinalize(at: existingViaSymlink)
        }
        #expect(throws: Error.self) {
            _ = try RecordingFileSecurity.createPrivateTempSubdirectory(for: freshViaSymlink)
        }
        RecordingFileSecurity.removeRegularFileIfPresent(at: existingViaSymlink)

        #expect(fm.fileExists(atPath: victimFile.path))
        #expect(try Data(contentsOf: victimFile) == victimPayload)
        #expect(!fm.fileExists(atPath: realDir.appendingPathComponent("CCX-Rec-fresh.gif").path))
    }

    // MARK: - P2: Pause Disables Microphone Capture & Resume Restores It

    @Test @MainActor func pauseAndResumeStreamConfigTogglesMicrophoneWhileKeepingSystemAudioSafe() {
        let region = makeRegion()

        // 1. MP4 with System Audio + Mic (60 fps): pause drops mic & throttles to 1 fps, keeps capturesAudio = true.
        let dualSettings = RecordingSettings(
            format: .mp4,
            videoFPS: 60,
            capturesSystemAudio: true,
            capturesMicrophone: true
        )
        let dualConfig = ScreenRecordingEngine.makeStreamConfiguration(
            region: region,
            targetPixelSize: region.pixelSize(for: .mp4),
            runSettings: dualSettings
        )
        let normal60 = dualConfig.minimumFrameInterval
        #expect(dualConfig.captureMicrophone)
        #expect(dualConfig.capturesAudio)

        ScreenRecordingEngine.applyPauseState(true, to: dualConfig, normalFrameInterval: normal60, runSettings: dualSettings)
        #expect(dualConfig.minimumFrameInterval == CMTime(value: 1, timescale: 1))
        #expect(!dualConfig.captureMicrophone)
        #expect(dualConfig.capturesAudio)

        ScreenRecordingEngine.applyPauseState(false, to: dualConfig, normalFrameInterval: normal60, runSettings: dualSettings)
        #expect(dualConfig.minimumFrameInterval == normal60)
        #expect(dualConfig.captureMicrophone)
        #expect(dualConfig.capturesAudio)

        // 2. MOV with Mic only (30 fps): pause disables mic, resume restores mic, capturesAudio remains false.
        let micOnlySettings = RecordingSettings(
            format: .mov,
            videoFPS: 30,
            capturesSystemAudio: false,
            capturesMicrophone: true
        )
        let micOnlyConfig = ScreenRecordingEngine.makeStreamConfiguration(
            region: region,
            targetPixelSize: region.pixelSize(for: .mov),
            runSettings: micOnlySettings
        )
        let normal30 = micOnlyConfig.minimumFrameInterval
        ScreenRecordingEngine.applyPauseState(true, to: micOnlyConfig, normalFrameInterval: normal30, runSettings: micOnlySettings)
        #expect(!micOnlyConfig.captureMicrophone)
        #expect(!micOnlyConfig.capturesAudio)
        ScreenRecordingEngine.applyPauseState(false, to: micOnlyConfig, normalFrameInterval: normal30, runSettings: micOnlySettings)
        #expect(micOnlyConfig.captureMicrophone)
        #expect(!micOnlyConfig.capturesAudio)
        #expect(micOnlyConfig.minimumFrameInterval == normal30)

        // 3. MP4 without mic & GIF (even with raw capturesMicrophone = true): never enables mic on resume.
        let sysOnlySettings = RecordingSettings(format: .mp4, capturesSystemAudio: true, capturesMicrophone: false)
        let sysOnlyConfig = ScreenRecordingEngine.makeStreamConfiguration(
            region: region,
            targetPixelSize: region.pixelSize(for: .mp4),
            runSettings: sysOnlySettings
        )
        ScreenRecordingEngine.applyPauseState(true, to: sysOnlyConfig, normalFrameInterval: normal60, runSettings: sysOnlySettings)
        #expect(!sysOnlyConfig.captureMicrophone && sysOnlyConfig.capturesAudio)
        ScreenRecordingEngine.applyPauseState(false, to: sysOnlyConfig, normalFrameInterval: normal60, runSettings: sysOnlySettings)
        #expect(!sysOnlyConfig.captureMicrophone && sysOnlyConfig.capturesAudio)

        let gifSettings = RecordingSettings(format: .gif, gifFPS: 15, capturesSystemAudio: true, capturesMicrophone: true)
        let gifConfig = ScreenRecordingEngine.makeStreamConfiguration(
            region: region,
            targetPixelSize: region.pixelSize(for: .gif),
            runSettings: gifSettings
        )
        let normal15 = gifConfig.minimumFrameInterval
        ScreenRecordingEngine.applyPauseState(true, to: gifConfig, normalFrameInterval: normal15, runSettings: gifSettings)
        #expect(!gifConfig.captureMicrophone && !gifConfig.capturesAudio)
        ScreenRecordingEngine.applyPauseState(false, to: gifConfig, normalFrameInterval: normal15, runSettings: gifSettings)
        #expect(!gifConfig.captureMicrophone && !gifConfig.capturesAudio)
    }

    // MARK: - P2: Tracking Areas Cleared on viewWillMove(toWindow: nil)

    @Test @MainActor func hudTrackingAreaViewsClearTrackingAreasWhenRemovedFromWindow() {
        func ownedTrackingAreas(of view: NSView) -> [NSTrackingArea] {
            view.trackingAreas.filter { ($0.owner as AnyObject?) === view }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        window.contentView = hostView

        let hoverButton = HUDIconOnlyButton(symbol: "doc.on.doc", tooltip: "Copy") {}
        hoverButton.frame = NSRect(x: 10, y: 10, width: 30, height: 30)
        let fpsPicker = FPSPickerControl(frame: NSRect(x: 50, y: 10, width: 80, height: 30))
        let arrowContainer = ArrowCursorContainerView(frame: NSRect(x: 0, y: 0, width: 200, height: 44))

        hostView.addSubview(arrowContainer)
        arrowContainer.addSubview(hoverButton)
        arrowContainer.addSubview(fpsPicker)

        arrowContainer.updateTrackingAreas()
        hoverButton.updateTrackingAreas()
        fpsPicker.updateTrackingAreas()
        hoverButton.isHovering = true

        #expect(ownedTrackingAreas(of: arrowContainer).count == 1)
        #expect(ownedTrackingAreas(of: hoverButton).count == 1)
        #expect(ownedTrackingAreas(of: fpsPicker).count == 1)
        #expect(hoverButton.isHovering)

        // Detaching from the window triggers viewWillMove(toWindow: nil) and clears every owned tracking area.
        arrowContainer.removeFromSuperview()
        #expect(ownedTrackingAreas(of: arrowContainer).isEmpty)
        #expect(ownedTrackingAreas(of: hoverButton).isEmpty)
        #expect(ownedTrackingAreas(of: fpsPicker).isEmpty)
        #expect(!hoverButton.isHovering)

        // Calling updateTrackingAreas while detached does not add dangling tracking areas.
        arrowContainer.updateTrackingAreas()
        hoverButton.updateTrackingAreas()
        fpsPicker.updateTrackingAreas()
        #expect(ownedTrackingAreas(of: arrowContainer).isEmpty)
        #expect(ownedTrackingAreas(of: hoverButton).isEmpty)
        #expect(ownedTrackingAreas(of: fpsPicker).isEmpty)

        // Re-attaching restores tracking areas cleanly.
        hostView.addSubview(arrowContainer)
        arrowContainer.updateTrackingAreas()
        hoverButton.updateTrackingAreas()
        fpsPicker.updateTrackingAreas()
        #expect(ownedTrackingAreas(of: arrowContainer).count == 1)
        #expect(ownedTrackingAreas(of: hoverButton).count == 1)
        #expect(ownedTrackingAreas(of: fpsPicker).count == 1)
    }

    // MARK: - Helpers

    private func makeRegion() -> RecordingRegion {
        RecordingRegion(
            displayID: 1,
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            localRect: CGRect(x: 120, y: 140, width: 400, height: 300),
            screenRect: CGRect(x: 120, y: 140, width: 400, height: 300),
            scale: 2
        )
    }

    private func makeSolidBGRAPixelBuffer(width: Int, height: Int, frameIndex: Int) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pb = pixelBuffer else { return nil }
        guard CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        var pixel: [UInt8] = [
            UInt8((frameIndex * 53 + 20) % 256),
            UInt8((220 - frameIndex * 31) & 0xFF),
            UInt8((frameIndex * 41 + 60) % 256),
            255,
        ]
        memset_pattern4(base, &pixel, bytesPerRow * height)
        return pb
    }
}
