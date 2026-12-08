import AppKit
import CCXCore
import CoreGraphics
import Foundation
import Testing
@testable import CCXRecord

@Suite("CCXRecord UX & Interaction Polish")
struct RecordingUXPolishTests {
    // MARK: - 1 & 2. Tooltips, Finalizing Copy & Discard Protection

    @Test @MainActor func recordingPausedAndFinalizingTooltipsAndCopyAreAccurateInBothLanguages() throws {
        for language in CCXLanguage.allCases {
            try CCXL10n.withLanguageForTesting(language) {
                let settings = RecordingSettings(format: .mp4, capturesSystemAudio: true, capturesMicrophone: true)
                let panel = RecordingControlPanel(
                    captureRect: CGRect(x: 200, y: 200, width: 500, height: 340),
                    visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                    settings: settings
                )
                defer { panel.tearDown() }

                // .recording: Pause / Stop / Cancel tooltips contain no unreachable keyboard shortcuts.
                panel.update(phase: .recording, settings: settings, elapsedSeconds: 3)
                assertCleanHUDLayout(in: panel)
                let recRow = try #require(panel.activeRowView)
                let recButtons = collectButtons(in: recRow)
                let pauseBtn = try #require(recButtons.first { $0 is HUDIconToggleButton })
                let stopBtn = try #require(recButtons.first { $0 is PrimaryPillButton })
                let cancelRecBtn = try #require(recButtons.first { $0 is CloseIconButton })

                #expect(pauseBtn.toolTip == (language == .en ? "Pause" : "暂停"))
                #expect(stopBtn.toolTip == (language == .en ? "Stop Recording" : "停止录制"))
                #expect(cancelRecBtn.toolTip == (language == .en ? "Cancel Recording" : "取消录制"))
                for tip in [pauseBtn.toolTip, stopBtn.toolTip, cancelRecBtn.toolTip].compactMap({ $0 }) {
                    #expect(!tip.contains("Space"))
                    #expect(!tip.contains("Return"))
                    #expect(!tip.contains("Esc"))
                }

                // .paused: Resume tooltip contains no unreachable (Space) hint.
                panel.update(phase: .paused, settings: settings, elapsedSeconds: 3)
                #expect(pauseBtn.toolTip == (language == .en ? "Resume" : "继续"))
                #expect(pauseBtn.toolTip?.contains("Space") == false)

                // .finalizing: accurate "Finalizing MP4..." / "正在生成 MP4…" copy & "Discard Recording" tooltip.
                panel.update(phase: .finalizing, settings: settings, elapsedSeconds: 3)
                assertCleanHUDLayout(in: panel)
                #expect(panel.finalizingTextForTesting == (language == .en ? "Finalizing MP4..." : "正在生成 MP4…"))
                let finRow = try #require(panel.activeRowView)
                let finCloseBtn = try #require(collectButtons(in: finRow).first { $0 is CloseIconButton })
                #expect(finCloseBtn.toolTip == (language == .en ? "Discard Recording" : "丢弃录屏"))

                var movSettings = settings
                movSettings.format = .mov
                panel.update(phase: .finalizing, settings: movSettings, elapsedSeconds: 3)
                #expect(panel.finalizingTextForTesting == (language == .en ? "Finalizing MOV..." : "正在生成 MOV…"))

                var gifSettings = settings
                gifSettings.format = .gif
                panel.update(phase: .finalizing, settings: gifSettings, elapsedSeconds: 3)
                #expect(panel.finalizingTextForTesting == (language == .en ? "Encoding GIF..." : "正在生成 GIF…"))
            }
        }
    }

    @Test @MainActor func finalizingRequiresDiscardConfirmationAndPreservesNonKeyFocusOnDecline() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccx-fin-discard-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let suiteName = "CCXRecordFinalizingDiscard-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let region = makeRegion()

        // Dedicated finalizing alert copy in both languages.
        for language in CCXLanguage.allCases {
            CCXL10n.withLanguageForTesting(language) {
                let finAlert = RecordingCoordinator.makeDiscardConfirmationAlert(for: .finalizing)
                let recAlert = RecordingCoordinator.makeDiscardConfirmationAlert(for: .recording)
                let fakeResult = RecordingResult(
                    fileURL: root.appendingPathComponent("done.mp4"),
                    format: .mp4,
                    duration: 2,
                    fileSizeBytes: 100,
                    pixelSize: CGSize(width: 800, height: 600),
                    screenRect: region.screenRect
                )
                let doneAlert = RecordingCoordinator.makeDiscardConfirmationAlert(for: .completed(fakeResult))

                #expect(finAlert.messageText == (language == .en ? "Discard Recording?" : "丢弃录屏？"))
                #expect(finAlert.informativeText != recAlert.informativeText)
                #expect(finAlert.informativeText != doneAlert.informativeText)
                #expect(finAlert.informativeText.contains(language == .en ? "finalizing" : "生成中"))
                #expect(finAlert.window.collectionBehavior.contains(.canJoinAllSpaces))
                #expect(finAlert.window.collectionBehavior.contains(.fullScreenAuxiliary))
                #expect(!finAlert.window.collectionBehavior.contains(.moveToActiveSpace))
            }
        }

        // Declining discard in .finalizing keeps session + staged file, resigns key focus, and reactivates prior app.
        let coordinator = RecordingCoordinator(settingsStore: RecordingSettingsStore(defaults: defaults))
        let stagedURL = root.appendingPathComponent("CCX-Rec-fin.mp4")
        try Data("finalizing-payload".utf8).write(to: stagedURL)

        var prompts = 0
        var allowDiscard = false
        var reactivateCalls = 0
        coordinator.reactivatePreviousAppHandlerForTesting = { _ in reactivateCalls += 1 }
        coordinator.confirmDiscardHandler = {
            prompts += 1
            return allowDiscard
        }

        coordinator.startSession(region: region) { _ in }
        defer { coordinator.cancelActiveSession() }
        coordinator.setStagedFileURLForTesting(stagedURL)
        coordinator.setPhaseForTesting(.finalizing)
        coordinator.refreshChromeForTesting()

        #expect(coordinator.requiresDiscardConfirmation)
        coordinator.controlPanelForTesting?.onCancel?()
        #expect(prompts == 1)
        #expect(reactivateCalls == 1)
        #expect(coordinator.isSessionActive)
        #expect(coordinator.phase == .finalizing)
        #expect(coordinator.controlPanelForTesting?.canBecomeKey == false)
        #expect(coordinator.controlPanelForTesting?.isKeyWindow == false)
        #expect(fm.fileExists(atPath: stagedURL.path))

        // If recording finishes finalizing while prompt is up and user declines, completed HUD is focused (no external reactivate).
        let completedResult = RecordingResult(
            fileURL: stagedURL,
            format: .mp4,
            duration: 3,
            fileSizeBytes: 18,
            pixelSize: CGSize(width: 800, height: 600),
            screenRect: region.screenRect
        )
        coordinator.confirmDiscardHandler = {
            prompts += 1
            coordinator.setPhaseForTesting(.completed(completedResult))
            coordinator.refreshChromeForTesting()
            return false
        }
        coordinator.requestDiscardActiveSession()
        #expect(prompts == 2)
        #expect(reactivateCalls == 1)
        #expect(coordinator.controlPanelForTesting?.canBecomeKey == true)

        // Confirming discard in .finalizing tears down and deletes staged file.
        coordinator.setPhaseForTesting(.finalizing)
        coordinator.refreshChromeForTesting()
        allowDiscard = true
        coordinator.confirmDiscardHandler = {
            prompts += 1
            return allowDiscard
        }
        coordinator.controlPanelForTesting?.onCancel?()
        #expect(prompts == 3)
        #expect(!coordinator.isSessionActive)
        #expect(!fm.fileExists(atPath: stagedURL.path))
    }

    // MARK: - 3. Public Coordinator Helpers

    @Test @MainActor func startRecordingIfReadyAndFocusCompletedHUDIfPresentGuardPhases() throws {
        let suiteName = "CCXRecordPublicHelpers-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = RecordingSettingsStore(defaults: defaults)
        store.save(RecordingSettings(format: .gif, countdownSeconds: 0))

        let coordinator = RecordingCoordinator(settingsStore: store)
        var captureStarts = 0
        coordinator.startCaptureHandlerForTesting = { _, _ in captureStarts += 1 }

        // Inactive coordinator safely ignores both helpers.
        coordinator.startRecordingIfReady()
        coordinator.focusCompletedHUDIfPresent()
        #expect(captureStarts == 0)

        let region = makeRegion()
        coordinator.startSession(region: region) { _ in }
        defer { coordinator.cancelActiveSession() }

        // Non-.ready phases do not start recording.
        coordinator.setPhaseForTesting(.recording)
        coordinator.startRecordingIfReady()
        #expect(captureStarts == 0)

        // .ready starts recording via startRecordingIfReady().
        coordinator.setPhaseForTesting(.ready)
        coordinator.startRecordingIfReady()
        #expect(captureStarts == 1)

        // focusCompletedHUDIfPresent brings hidden completed controlPanel back onscreen, but skips during Save As.
        let fakeResult = RecordingResult(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("ccx-focus-\(UUID().uuidString).gif"),
            format: .gif,
            duration: 2,
            fileSizeBytes: 2048,
            pixelSize: CGSize(width: 400, height: 300),
            screenRect: region.screenRect
        )
        coordinator.setPhaseForTesting(.completed(fakeResult))
        coordinator.refreshChromeForTesting()
        let controlPanel = try #require(coordinator.controlPanelForTesting)
        controlPanel.orderOut(nil)
        #expect(!controlPanel.isVisible)

        coordinator.focusCompletedHUDIfPresent()
        #expect(controlPanel.isVisible)
        #expect(controlPanel.canBecomeKey)

        // Save As in flight keeps HUD hidden even if focusCompletedHUDIfPresent() is called.
        var saveCompletion: (@MainActor (Bool) -> Void)?
        coordinator.onRequestSavePanel = { _, complete in saveCompletion = complete }
        controlPanel.onSave?()
        #expect(!controlPanel.isVisible)
        coordinator.focusCompletedHUDIfPresent()
        #expect(!controlPanel.isVisible)
        saveCompletion?(false)
        #expect(controlPanel.isVisible)
    }

    // MARK: - 4. .ready Size Label HUD Collision Avoidance

    @Test @MainActor func readySizeLabelAvoidsFloatingHUDAcrossFlippedAndSecondaryDisplays() throws {
        // 1. Bottom-edge selection forces control HUD above selection -> sizeLabel moves insideTop without colliding.
        let displayFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let bottomRect = CGRect(x: 300, y: 8, width: 420, height: 220)
        let region = RecordingRegion(
            displayID: 1,
            displayFrame: displayFrame,
            localRect: bottomRect,
            screenRect: bottomRect,
            scale: 2
        )
        let settings = RecordingSettings(format: .mp4)
        let border = RecordingBorderPanel(region: region, topInset: 24, settings: settings)
        let control = RecordingControlPanel(
            captureRect: region.screenRect,
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
            settings: settings
        )
        defer {
            border.tearDown()
            control.tearDown()
        }

        // Control HUD flipped above bottomRect (minY == bottomRect.maxY + 8).
        #expect(control.frame.minY > bottomRect.maxY)
        let paddedHUD = control.frame.insetBy(dx: -4, dy: -4)

        // Before HUD frame is supplied, default sizeLabel sits above bottomRect and intersects HUD.
        #expect(border.sizeLabelFrameForTesting.intersects(paddedHUD))

        // Supplying HUD frame resolves collision via insideTop.
        border.updateHUDFrame(control.visibleHUDFrameInScreen)
        let resolvedTop = border.sizeLabelFrameForTesting
        #expect(!resolvedTop.intersects(paddedHUD))
        #expect(resolvedTop.maxY <= bottomRect.maxY)
        #expect(resolvedTop.minY >= bottomRect.minY)

        // 2. When HUD covers both above-selection and insideTop, sizeLabel falls back to insideBottom.
        let coverTopHUD = CGRect(x: bottomRect.minX - 10, y: bottomRect.maxY - 34, width: 320, height: 60)
        border.updateHUDFrame(coverTopHUD)
        let resolvedBottom = border.sizeLabelFrameForTesting
        #expect(!resolvedBottom.intersects(coverTopHUD.insetBy(dx: -4, dy: -4)))
        #expect(resolvedBottom.minY < bottomRect.midY)
        #expect(resolvedBottom.minY >= bottomRect.minY)

        // 3. On a short mid-screen selection where HUD covers above + interior, sizeLabel falls back to belowSelection.
        let midRect = CGRect(x: 300, y: 400, width: 220, height: 28)
        let midRegion = region.updating(localRect: midRect)
        border.update(phase: .ready, region: midRegion, settings: settings)
        let coverInteriorHUD = CGRect(x: 280, y: 400, width: 320, height: 60)
        border.updateHUDFrame(coverInteriorHUD)
        let resolvedBelow = border.sizeLabelFrameForTesting
        #expect(!resolvedBelow.intersects(coverInteriorHUD.insetBy(dx: -4, dy: -4)))
        #expect(resolvedBelow.maxY <= midRect.minY)

        // 4. Clearing HUD frame (nil when hidden during drag) lets sizeLabel return above selection.
        border.updateHUDFrame(nil)
        #expect(border.sizeLabelFrameForTesting.minY >= midRect.maxY)

        // 5. Secondary display with negative origin converts HUD screen rect into view-local coordinates accurately.
        let negDisplay = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
        let negLocal = CGRect(x: 200, y: 10, width: 420, height: 220)
        let negScreen = CGRect(x: -1720, y: -190, width: 420, height: 220)
        let negRegion = RecordingRegion(
            displayID: 2,
            displayFrame: negDisplay,
            localRect: negLocal,
            screenRect: negScreen,
            scale: 2
        )
        let negBorder = RecordingBorderPanel(region: negRegion, topInset: 0, settings: settings)
        defer { negBorder.tearDown() }
        let negHUDInScreen = CGRect(x: -1740, y: negScreen.maxY + 8, width: 420, height: 44)
        negBorder.updateHUDFrame(negHUDInScreen)
        let negHUDLocal = CGRect(
            x: negHUDInScreen.minX - negDisplay.minX,
            y: negHUDInScreen.minY - negDisplay.minY,
            width: negHUDInScreen.width,
            height: negHUDInScreen.height
        )
        #expect(!negBorder.sizeLabelFrameForTesting.intersects(negHUDLocal.insetBy(dx: -4, dy: -4)))

        // 6. End-to-end coordinator wiring: dragging controlPanel onto sizeLabel moves sizeLabel out of the way.
        let suiteName = "CCXRecordHUDCollisionE2E-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let coordinator = RecordingCoordinator(settingsStore: RecordingSettingsStore(defaults: defaults))
        let midScreenRegion = RecordingRegion(
            displayID: 1,
            displayFrame: displayFrame,
            localRect: CGRect(x: 300, y: 260, width: 420, height: 220),
            screenRect: CGRect(x: 300, y: 260, width: 420, height: 220),
            scale: 2
        )
        coordinator.startSession(region: midScreenRegion) { _ in }
        defer { coordinator.cancelActiveSession() }
        let coordBorder = try #require(coordinator.borderPanelForTesting)
        let coordControl = try #require(coordinator.controlPanelForTesting)
        let initialLabelFrame = coordBorder.sizeLabelFrameForTesting
        #expect(initialLabelFrame.minY >= midScreenRegion.localRect.maxY)

        // Move HUD right on top of the sizeLabel -> windowDidMove notifies borderPanel to dodge.
        coordControl.setFrameOrigin(CGPoint(x: initialLabelFrame.minX - 10, y: initialLabelFrame.minY - 8))
        #expect(!coordBorder.sizeLabelFrameForTesting.intersects(coordControl.frame.insetBy(dx: -4, dy: -4)))
    }

    // MARK: - 5, 6 & 7. Cursor Slash Icon, Countdown Start Now Button & Red Close Button

    @Test @MainActor func cursorToggleUsesDistinctSlashIconAndCloseButtonHasRedRestingTint() throws {
        var settings = RecordingSettings(format: .mp4, showsCursor: true)
        let panel = RecordingControlPanel(
            captureRect: CGRect(x: 200, y: 200, width: 480, height: 320),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            settings: settings
        )
        defer { panel.tearDown() }

        #expect(panel.cursorButtonSymbolForTesting == "cursorarrow")

        settings.showsCursor = false
        panel.update(phase: .ready, settings: settings, elapsedSeconds: 0)
        #expect(panel.cursorButtonSymbolForTesting == "cursorarrow.slash")

        settings.showsCursor = true
        panel.update(phase: .ready, settings: settings, elapsedSeconds: 0)
        #expect(panel.cursorButtonSymbolForTesting == "cursorarrow")

        // CloseIconButton keeps red resting tint and 0.22 red fill on hover.
        let closeButton = CloseIconButton(tooltip: "Close") {}
        #expect(closeButton.contentTintColor == .systemRed)
        closeButton.isHovering = true
        #expect(closeButton.contentTintColor == .systemRed)
        let hoverBG = try #require(closeButton.layer?.backgroundColor)
        #expect(abs(hoverBG.alpha - 0.22) < 0.02)
        closeButton.isHovering = false
        #expect(closeButton.contentTintColor == .systemRed)
    }

    @Test @MainActor func countdownHUDExposesStartNowButtonWithShortcutHintAndSkipsCountdown() async throws {
        let suiteName = "CCXRecordCountdownStartNow-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = RecordingSettingsStore(defaults: defaults)
        store.save(RecordingSettings(format: .gif, countdownSeconds: 3))

        // 1. Verify Start Now button, tooltip, and zero-overflow layout in both en & zh-Hans.
        for language in CCXLanguage.allCases {
            try CCXL10n.withLanguageForTesting(language) {
                let panel = RecordingControlPanel(
                    captureRect: makeRegion().screenRect,
                    visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                    settings: RecordingSettings(format: .gif, countdownSeconds: 3)
                )
                defer { panel.tearDown() }

                var skipCalls = 0
                panel.onSkipCountdown = { skipCalls += 1 }
                panel.update(phase: .countdown(remaining: 3), settings: RecordingSettings(format: .gif, countdownSeconds: 3), elapsedSeconds: 0)
                #expect(panel.isCountdownContainerVisible)
                assertCleanHUDLayout(in: panel)

                let expectedTip = language == .en
                    ? "Start Now (Return / Space)"
                    : "立即开始 (Return / Space)"
                #expect(panel.countdownToolTipForTesting == expectedTip)

                let row = try #require(panel.activeRowView)
                let buttons = collectButtons(in: row)
                    .sorted { $0.convert($0.bounds, to: row).minX < $1.convert($1.bounds, to: row).minX }
                #expect(buttons.count == 2)
                let startNowBtn = try #require(buttons[0] as? HUDIconOnlyButton)
                #expect(buttons[1] is CloseIconButton)
                #expect(startNowBtn.toolTip == expectedTip)

                if let action = startNowBtn.action {
                    _ = startNowBtn.sendAction(action, to: startNowBtn.target)
                }
                #expect(skipCalls == 1)
            }
        }

        // 2. End-to-end: clicking Start Now button during coordinator countdown launches capture once immediately.
        let coordinator = RecordingCoordinator(settingsStore: store)
        coordinator.countdownStepDurationForTesting = .seconds(10)
        var captureStarts = 0
        coordinator.startCaptureHandlerForTesting = { _, _ in captureStarts += 1 }

        coordinator.startSession(region: makeRegion()) { _ in }
        defer { coordinator.cancelActiveSession() }

        let controlPanel = try #require(coordinator.controlPanelForTesting)
        controlPanel.onStart?()
        for _ in 0..<30 where coordinator.phase != .countdown(remaining: 3) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(coordinator.phase == .countdown(remaining: 3))
        let row = try #require(controlPanel.activeRowView)
        let startNowBtn = try #require(collectButtons(in: row).first { $0 is HUDIconOnlyButton })
        if let action = startNowBtn.action {
            _ = startNowBtn.sendAction(action, to: startNowBtn.target)
        }
        #expect(captureStarts == 1)
    }

    // MARK: - 8. Border Drag Ergonomics (flagsChanged 1:1, Move/1:1 Hint, Space No-Beep)

    @Test @MainActor func borderDragSupportsLiveShiftSquareMoveHintAndConsumesSpaceWithoutBeep() throws {
        let displayFrame = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let initialRect = CGRect(x: 200, y: 150, width: 400, height: 300)
        let region = RecordingRegion(
            displayID: 1,
            displayFrame: displayFrame,
            localRect: initialRect,
            screenRect: initialRect,
            scale: 2
        )
        let border = RecordingBorderPanel(region: region, topInset: 0, settings: RecordingSettings(format: .mp4))
        defer { border.tearDown() }
        let view = border.borderContentView

        let spaceDown = try makeKeyEvent(type: .keyDown, keyCode: 49, chars: " ")
        let spaceUp = try makeKeyEvent(type: .keyUp, keyCode: 49, chars: " ")
        let shiftDown = try makeFlagsEvent(modifiers: [.shift])
        let shiftUp = try makeFlagsEvent(modifiers: [])

        // Idle: Space is not consumed by border view.
        #expect(!border.handleKeyDownForTesting(spaceDown))

        // 1. Corner resize + live flagsChanged Shift toggles 1:1 square & "· 1:1" label; Space consumed without Move hint.
        view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 600, y: 450)))
        view.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, at: CGPoint(x: 700, y: 350)))
        #expect(border.currentRegion.localRect == CGRect(x: 200, y: 150, width: 500, height: 200))
        #expect(!border.sizeLabelText.contains("1:1"))

        view.flagsChanged(with: shiftDown)
        #expect(border.currentRegion.localRect == CGRect(x: 200, y: 150, width: 500, height: 500))
        #expect(border.sizeLabelText.contains("· 1:1"))

        #expect(border.handleKeyDownForTesting(spaceDown))
        #expect(!border.sizeLabelText.contains("Move"))

        view.flagsChanged(with: shiftUp)
        #expect(border.currentRegion.localRect == CGRect(x: 200, y: 150, width: 500, height: 200))
        #expect(!border.sizeLabelText.contains("1:1"))
        view.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, at: CGPoint(x: 700, y: 350)))

        // 2. Non-corner edge resize (.top) does not show "· 1:1" when Shift is pressed.
        view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 450, y: 350)))
        view.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, at: CGPoint(x: 450, y: 400)))
        view.flagsChanged(with: shiftDown)
        #expect(!border.sizeLabelText.contains("1:1"))
        view.flagsChanged(with: shiftUp)
        view.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, at: CGPoint(x: 450, y: 400)))

        // 3. Moving interior consumes Space without beep and without showing Move hint.
        view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 400, y: 250)))
        #expect(border.handleKeyDownForTesting(spaceDown))
        #expect(!border.sizeLabelText.contains("Move"))
        view.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, at: CGPoint(x: 400, y: 250)))

        // 4. Redrawing outside supports live Shift 1:1 and Space Move hint (both en and zh-Hans).
        for language in CCXLanguage.allCases {
            try CCXL10n.withLanguageForTesting(language) {
                border.update(phase: .ready, region: region, settings: RecordingSettings(format: .mp4))
                view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 40, y: 40)))
                view.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, at: CGPoint(x: 140, y: 100)))
                #expect(border.currentRegion.localRect == CGRect(x: 40, y: 40, width: 100, height: 60))

                view.flagsChanged(with: shiftDown)
                #expect(border.currentRegion.localRect == CGRect(x: 40, y: 40, width: 100, height: 100))
                #expect(border.sizeLabelText.contains("· 1:1"))

                #expect(border.handleKeyDownForTesting(spaceDown))
                let expectedMove = language == .en ? "· Move" : "· 移动"
                #expect(border.sizeLabelText.contains(expectedMove))
                #expect(!border.sizeLabelText.contains("· 1:1"))

                view.keyUp(with: spaceUp)
                #expect(!border.sizeLabelText.contains(expectedMove))
                #expect(border.sizeLabelText.contains("· 1:1"))

                view.flagsChanged(with: shiftUp)
                #expect(!border.sizeLabelText.contains("· 1:1"))
                view.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, at: CGPoint(x: 140, y: 100)))
            }
        }
    }

    // MARK: - 9. HUD Double-Click Reset, Custom Position Preservation, FPS Hover Sync & Shadow Invalidation

    @Test @MainActor func hudDoubleClickResetCustomPositionPreservationFPSHoverSyncAndShadowInvalidation() throws {
        let suiteName = "CCXRecordHUDPolish-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let region = makeRegion()
        let coordinator = RecordingCoordinator(settingsStore: RecordingSettingsStore(defaults: defaults))
        coordinator.startSession(region: region) { _ in }
        defer { coordinator.cancelActiveSession() }

        let control = try #require(coordinator.controlPanelForTesting)
        let border = try #require(coordinator.borderPanelForTesting)
        let borderView = border.borderContentView

        let anchoredFrame = control.frame
        let customOrigin = CGPoint(x: 80, y: 680)
        control.setFrameOrigin(customOrigin)
        #expect(control.hasCustomPosition)
        #expect(abs(control.frame.minX - customOrigin.x) < 0.5)

        // 1. Clicking border without changing captureRect (micro-click outside) preserves custom HUD position.
        borderView.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 30, y: 30)))
        borderView.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, at: CGPoint(x: 31, y: 31)))
        #expect(control.hasCustomPosition)
        #expect(abs(control.frame.minX - customOrigin.x) < 0.5)

        // 2. Starting a border drag and cancelling with Esc preserves custom HUD position.
        borderView.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 300, y: 250)))
        borderView.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, at: CGPoint(x: 360, y: 290)))
        _ = border.cancelActiveAdjustment()
        #expect(control.hasCustomPosition)
        #expect(abs(control.frame.minX - customOrigin.x) < 0.5)

        // 3. Double-clicking HUD background resets custom position and re-anchors HUD to captureRect.
        let doubleClick = try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 4, y: 22), clickCount: 2)
        control.contentContainerViewForTesting.mouseDown(with: doubleClick)
        #expect(!control.hasCustomPosition)
        #expect(abs(control.frame.minX - anchoredFrame.minX) < 1.0)
        #expect(abs(control.frame.minY - anchoredFrame.minY) < 1.0)

        // Also works via NSWindow.sendEvent on a background point, while double-clicking a button does NOT reset.
        control.setFrameOrigin(customOrigin)
        #expect(control.hasCustomPosition)
        let readyRow = try #require(control.activeRowView)
        let firstButton = try #require(collectButtons(in: readyRow).first)
        let buttonCenterInWindow = firstButton.convert(CGPoint(x: firstButton.bounds.midX, y: firstButton.bounds.midY), to: nil)
        control.sendEvent(try makeMouseEvent(type: .leftMouseDown, at: buttonCenterInWindow, clickCount: 2))
        #expect(control.hasCustomPosition)

        let bgPointInWindow = control.contentContainerViewForTesting.convert(CGPoint(x: 3, y: 22), to: nil)
        control.sendEvent(try makeMouseEvent(type: .leftMouseDown, at: bgPointInWindow, clickCount: 2))
        #expect(!control.hasCustomPosition)

        // 4. Actually changing the selection rect resets custom HUD position and re-anchors.
        control.setFrameOrigin(customOrigin)
        #expect(control.hasCustomPosition)
        borderView.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 300, y: 250)))
        borderView.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, at: CGPoint(x: 380, y: 310)))
        borderView.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, at: CGPoint(x: 380, y: 310)))
        #expect(!control.hasCustomPosition)

        // 5. Phase width changes invalidate the HUD window shadow.
        let shadowCountBefore = control.shadowInvalidationCountForTesting
        control.update(phase: .countdown(remaining: 3), settings: RecordingSettings(format: .mp4), elapsedSeconds: 0)
        #expect(control.shadowInvalidationCountForTesting > shadowCountBefore)

        // 6. FPSPickerControl syncHoverState clears stuck hover when cursor leaves after popup dismissal.
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 80),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer { hostWindow.close() }
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 80))
        hostWindow.contentView = host
        let fpsPicker = FPSPickerControl(frame: NSRect(x: 20, y: 20, width: 80, height: 30))
        host.addSubview(fpsPicker)

        fpsPicker.syncHoverState(windowPoint: CGPoint(x: 50, y: 35))
        #expect(fpsPicker.isHovering)
        fpsPicker.syncHoverState(windowPoint: CGPoint(x: 200, y: 70))
        #expect(!fpsPicker.isHovering)
        fpsPicker.syncHoverState(windowPoint: nil)
        #expect(!fpsPicker.isHovering)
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

    @MainActor
    private func collectButtons(in root: NSView) -> [NSButton] {
        var found: [NSButton] = []
        if let button = root as? NSButton {
            found.append(button)
        }
        for child in root.subviews {
            found.append(contentsOf: collectButtons(in: child))
        }
        return found
    }

    @MainActor
    private func assertCleanHUDLayout(in panel: RecordingControlPanel) {
        panel.contentView?.layoutSubtreeIfNeeded()
        let bounds = panel.contentContainerBounds
        let frames = panel.activeControlFramesInContent
        #expect(!frames.isEmpty)
        #expect(bounds.height == 44)
        for frame in frames {
            #expect(frame.width > 0 && frame.height > 0)
            #expect(frame.minX >= -0.5 && frame.maxX <= bounds.width + 0.5)
            #expect(frame.minY >= -0.5 && frame.maxY <= bounds.height + 0.5)
        }
        for pair in zip(frames, frames.dropFirst()) {
            #expect(pair.0.maxX <= pair.1.minX + 0.5)
        }
    }

    private func makeMouseEvent(
        type: NSEvent.EventType,
        at point: CGPoint,
        modifiers: NSEvent.ModifierFlags = [],
        clickCount: Int = 1
    ) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: clickCount,
            pressure: 1
        ))
    }

    private func makeKeyEvent(
        type: NSEvent.EventType,
        keyCode: UInt16,
        chars: String,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: chars,
            charactersIgnoringModifiers: chars,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    private func makeFlagsEvent(modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 56
        ))
    }
}
