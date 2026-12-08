import AppKit
import CCXCore
import CoreGraphics
import Foundation
import os
import Testing
@testable import CCXCapture

@Suite("ScrollLifecycleTeardown")
@MainActor
struct ScrollLifecycleTeardownTests {
    private final class TrackingNotificationCenter: NotificationCenter, @unchecked Sendable {
        let counts = OSAllocatedUnfairLock<(added: Int, removed: Int)>(initialState: (0, 0))

        override func addObserver(
            forName name: NSNotification.Name?,
            object obj: Any?,
            queue: OperationQueue?,
            using block: @escaping @Sendable (Notification) -> Void
        ) -> any NSObjectProtocol {
            counts.withLock { $0.added += 1 }
            return super.addObserver(forName: name, object: obj, queue: queue, using: block)
        }

        override func removeObserver(_ observer: Any) {
            counts.withLock { $0.removed += 1 }
            super.removeObserver(observer)
        }
    }

    private func makeSolidImage(width: Int = 200, height: Int = 160) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.15, green: 0.25, blue: 0.35, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    @Test func autoScrollDriverDeinitBreaksRetainCycleAndCancelsLoopTask() async throws {
        let captureRect = CGRect(x: 100, y: 100, width: 400, height: 600)

        // 1. Deallocating while suspended inside the periodic tick sleep cancels loopTask immediately.
        var warpCount = 0
        var scrollCount = 0
        weak var weakTickDriver: AutoScrollDriver?
        var tickTask: Task<Void, Never>?

        do {
            let driver = AutoScrollDriver(
                trustChecker: { true },
                pointerLocationProvider: { CGPoint(x: 300, y: 400) },
                pointerWarper: { _ in warpCount += 1 },
                scrollPoster: { _, _ in scrollCount += 1 },
                startDelay: 0,
                tickInterval: 60
            )
            weakTickDriver = driver
            driver.start(
                captureScreenRect: captureRect,
                primaryScreenHeight: 900,
                currentPixelHeight: 1200
            )
            tickTask = driver.activeLoopTaskForTesting
            #expect(driver.isRunning)
            #expect(warpCount == 1)
            #expect(tickTask != nil)
            // Yield once so the Task starts executing and suspends on its 60s Task.sleep.
            await Task.yield()
        }

        #expect(weakTickDriver == nil)
        #expect(tickTask?.isCancelled == true)
        #expect(scrollCount == 0)

        // 2. Deallocating while suspended inside startDelay also deallocates and never warps or scrolls.
        var delayedWarpCount = 0
        var delayedScrollCount = 0
        weak var weakDelayedDriver: AutoScrollDriver?
        var delayedTask: Task<Void, Never>?

        do {
            let driver = AutoScrollDriver(
                trustChecker: { true },
                pointerLocationProvider: { CGPoint(x: 300, y: 400) },
                pointerWarper: { _ in delayedWarpCount += 1 },
                scrollPoster: { _, _ in delayedScrollCount += 1 },
                startDelay: 60,
                tickInterval: 60
            )
            weakDelayedDriver = driver
            driver.start(
                captureScreenRect: captureRect,
                primaryScreenHeight: 900,
                currentPixelHeight: 1200
            )
            delayedTask = driver.activeLoopTaskForTesting
            #expect(driver.isRunning)
            #expect(delayedTask != nil)
            await Task.yield()
        }

        #expect(weakDelayedDriver == nil)
        #expect(delayedTask?.isCancelled == true)
        #expect(delayedWarpCount == 0)
        #expect(delayedScrollCount == 0)
    }

    @Test func scrollCaptureControllerDeinitCancelsTasksStopsAutoScrollCancelsEngineAndClosesPanels() async throws {
        let image = try makeSolidImage(width: 240, height: 180)
        let request = ScrollCaptureRequest(
            displayID: 1,
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            localRect: CGRect(x: 120, y: 160, width: 240, height: 180),
            screenRect: CGRect(x: 120, y: 160, width: 240, height: 180),
            scale: 1,
            initialImage: image
        )

        let trackingCenter = TrackingNotificationCenter()
        let autoScroll = AutoScrollDriver(
            trustChecker: { true },
            pointerLocationProvider: { CGPoint(x: 240, y: 250) },
            pointerWarper: { _ in },
            scrollPoster: { _, _ in },
            startDelay: 0,
            tickInterval: 60
        )

        var starterEntered = false
        var finishOutcomes: [SnipOutcome] = []
        weak var weakController: ScrollCaptureController?
        var capturedStartTask: Task<Void, Never>?
        var capturedEngine: ScrollCaptureEngine?
        var capturedBorderPanel: NSPanel?
        var capturedHUDPanel: ScrollCaptureHUDPanel?
        var capturedPreviewPanel: NSPanel?

        do {
            let controller = ScrollCaptureController(
                request: request,
                notificationCenter: trackingCenter,
                autoScroll: autoScroll,
                engineStarterForTesting: { _ in
                    starterEntered = true
                    try await Task.sleep(for: .seconds(60))
                },
                onFinish: { outcome in
                    finishOutcomes.append(outcome)
                }
            )
            weakController = controller
            controller.start(presentPanels: false)

            // Wait briefly for `startTask` to enter the suspended mock engine starter.
            for _ in 0..<40 where !starterEntered {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(starterEntered)

            // Also spin up autoScroll to confirm `deinit` stops it and clears all callbacks.
            autoScroll.start(
                captureScreenRect: request.screenRect,
                primaryScreenHeight: 900,
                currentPixelHeight: 180
            )
            #expect(autoScroll.isRunning)

            capturedStartTask = controller.startTaskForTesting
            capturedEngine = controller.engineForTesting
            capturedBorderPanel = controller.borderPanelForTesting
            capturedHUDPanel = controller.hudPanelForTesting
            capturedPreviewPanel = controller.previewPanelForTesting

            #expect(capturedStartTask != nil)
            #expect(capturedBorderPanel != nil)
            #expect(capturedHUDPanel != nil)
            #expect(trackingCenter.counts.withLock { $0.added } == 1)
            #expect(trackingCenter.counts.withLock { $0.removed } == 0)
        }

        // Controller deallocated without calling cancel() or finish(): deinit must clean everything up.
        #expect(weakController == nil)
        #expect(capturedStartTask?.isCancelled == true)
        #expect(!autoScroll.isRunning)
        #expect(autoScroll.onStateChanged == nil)
        #expect(autoScroll.onReachedBottom == nil)
        #expect(autoScroll.onAccessibilityRequired == nil)
        #expect(capturedEngine?.isStoppedForTesting == true)
        #expect(capturedBorderPanel?.contentView == nil)
        #expect(capturedHUDPanel?.contentView == nil)
        #expect(capturedHUDPanel?.delegate == nil)
        #expect(capturedHUDPanel?.onCancel == nil)
        #expect(capturedHUDPanel?.onPin == nil)
        if let preview = capturedPreviewPanel {
            #expect(preview.contentView == nil)
        }
        #expect(trackingCenter.counts.withLock { $0.removed } == 1)

        // Posting a screen parameter notification after deinit must be a no-op.
        trackingCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(finishOutcomes.isEmpty)
    }

    @Test func previewPanelGatesShadowInvalidationToActualFrameSizeChanges() throws {
        // Use a 420pt tall capture rect so maxPanelHeight == 420 and preview height grows across updates.
        let captureRect = CGRect(x: 120, y: 200, width: 420, height: 420)
        let visibleFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let preview = try #require(ScrollCapturePreviewPanel.makeIfRoom(
            captureRect: captureRect,
            visibleFrame: visibleFrame,
            scale: 2
        ))
        defer {
            preview.clearImage()
            preview.close()
        }

        // 1. First update sets preview height to 200pt; repeated 12 Hz updates with same aspect never invalidate shadow.
        let initialImg = try makeSolidImage(width: 124, height: 192)
        preview.update(image: initialImg, heightRatio: 1.0)
        #expect(abs(preview.frame.height - 200) < 1)
        let baselineInvalidations = preview.shadowInvalidationCountForTesting
        for step in 1...10 {
            preview.update(image: initialImg, heightRatio: 1.0 + CGFloat(step) * 0.05)
        }
        #expect(preview.shadowInvalidationCountForTesting == baselineInvalidations)

        // 2. Growing height (200pt -> 308pt) triggers exactly one shadow invalidation when frame size actually changes.
        let tallerImg = try makeSolidImage(width: 124, height: 300)
        preview.update(image: tallerImg, heightRatio: 1.6)
        #expect(abs(preview.frame.height - 308) < 1)
        #expect(preview.shadowInvalidationCountForTesting == baselineInvalidations + 1)

        // 3. Subsequent updates at the same taller size do not invalidate shadow again.
        for _ in 0..<5 {
            preview.update(image: tallerImg, heightRatio: 1.7)
        }
        #expect(preview.shadowInvalidationCountForTesting == baselineInvalidations + 1)

        // 4. Growing to maxPanelHeight (420pt) invalidates once, and further capped tall previews never invalidate again.
        let cappedImgA = try makeSolidImage(width: 124, height: 700)
        preview.update(image: cappedImgA, heightRatio: 3.5)
        #expect(abs(preview.frame.height - 420) < 1)
        let afterCappedInvalidations = preview.shadowInvalidationCountForTesting
        #expect(afterCappedInvalidations == baselineInvalidations + 2)

        let cappedImgB = try makeSolidImage(width: 124, height: 1200)
        for step in 0..<12 {
            preview.update(image: cappedImgB, heightRatio: 4.0 + CGFloat(step) * 0.2)
        }
        #expect(preview.shadowInvalidationCountForTesting == afterCappedInvalidations)
    }

    @Test func scrollControllerShowsStitchingFeedbackBeforeTeardownAndAccessibilityPillOpensSettings() async throws {
        let initial = try makeSolidImage(width: 240, height: 180)
        let stitched = try makeSolidImage(width: 240, height: 540)
        let request = ScrollCaptureRequest(
            displayID: 1,
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            localRect: CGRect(x: 120, y: 160, width: 240, height: 180),
            screenRect: CGRect(x: 120, y: 160, width: 240, height: 180),
            scale: 1,
            initialImage: initial
        )

        var openSettingsCalls = 0
        var outcomes: [SnipOutcome] = []
        var finishEntered = false
        var releaseFinish: CheckedContinuation<CGImage?, Never>?

        let untrustedAutoScroll = AutoScrollDriver(
            trustChecker: { false },
            pointerLocationProvider: { CGPoint(x: 240, y: 250) },
            pointerWarper: { _ in },
            scrollPoster: { _, _ in },
            startDelay: 0,
            tickInterval: 60
        )

        let controller = ScrollCaptureController(
            request: request,
            autoScroll: untrustedAutoScroll,
            openAccessibilitySettings: { openSettingsCalls += 1 },
            engineStarterForTesting: { _ in },
            engineFinisherForTesting: {
                await withCheckedContinuation { continuation in
                    finishEntered = true
                    releaseFinish = continuation
                }
            },
            onFinish: { outcomes.append($0) }
        )

        controller.start(presentPanels: false)
        // Let startTask mark `isStreamReady = true`.
        for _ in 0..<20 {
            await Task.yield()
        }

        let hud = try #require(controller.hudPanelForTesting)

        // 1. First Auto click without Accessibility surfaces "Needs Accessibility" / "需要辅助功能".
        hud.onToggleAutoScroll?()
        let expectedNeedsAX = CCXL10n.text("Needs Accessibility", zh: "需要辅助功能")
        #expect(hud.statusLabelTextForTesting == expectedNeedsAX)
        #expect(openSettingsCalls == 0)
        #expect(hud.autoButtonForTesting.accessibilityLabel() == CCXL10n.text("Open Accessibility Settings", zh: "打开辅助功能设置"))
        #expect(hud.autoButtonForTesting.accessibilityValue() as? String == expectedNeedsAX)

        // 2. Clicking the Auto pill while showing "Needs Accessibility" opens Accessibility System Settings directly.
        hud.onToggleAutoScroll?()
        #expect(openSettingsCalls == 1)

        // 3. Finishing displays explicit "Stitching…" / "正在拼接…" on the HUD BEFORE tearing down panels.
        hud.onPin?()
        let expectedFinalizing = CCXL10n.text("Stitching…", zh: "正在拼接…")
        #expect(hud.statusLabelTextForTesting == expectedFinalizing)
        #expect(controller.hudPanelForTesting != nil)
        #expect(controller.borderPanelForTesting != nil)
        #expect(!hud.autoButtonForTesting.isEnabled)
        let unavailable = CCXL10n.text("Unavailable", zh: "不可用")
        let available = CCXL10n.text("Available", zh: "可用")
        // First 4 icon buttons (OCR, Pin, Save, Copy) disable during finalizing; Cancel remains available.
        #expect(hud.actionButtonsForTesting.count == 5)
        for finishBtn in hud.actionButtonsForTesting.prefix(4) {
            #expect(!finishBtn.isEnabled)
            #expect(finishBtn.accessibilityValue() as? String == unavailable)
        }
        #expect(hud.actionButtonsForTesting[4].isEnabled)
        #expect(hud.actionButtonsForTesting[4].accessibilityValue() as? String == available)

        for _ in 0..<40 where !finishEntered {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(finishEntered)
        #expect(outcomes.isEmpty)

        // 4. Completing stitching tears down panels and delivers the stitched outcome.
        releaseFinish?.resume(returning: stitched)
        for _ in 0..<40 where outcomes.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(outcomes.count == 1)
        if case let .pin(result)? = outcomes.first {
            #expect(result.image.height == 540)
        } else {
            Issue.record("Expected .pin outcome")
        }
        #expect(controller.hudPanelForTesting == nil)
        #expect(controller.borderPanelForTesting == nil)
        #expect(controller.previewPanelForTesting == nil)
    }

    @Test func scrollHUDButtonsExposeVoiceOverLabelsAndValuesAcrossStatesAndLanguages() {
        let visibleFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        for language in CCXLanguage.allCases {
            CCXL10n.withLanguageForTesting(language) {
                let hud = ScrollCaptureHUDPanel(
                    captureRect: CGRect(x: 200, y: 240, width: 480, height: 420),
                    visibleFrame: visibleFrame
                )
                defer { hud.close() }

                let available = language == .zhHans ? "可用" : "Available"
                let unavailable = language == .zhHans ? "不可用" : "Unavailable"

                // Icon buttons expose localized label, help tooltip, and availability value.
                #expect(hud.actionButtonsForTesting.count == 5)
                for button in hud.actionButtonsForTesting {
                    #expect(button.accessibilityRole() == .button)
                    #expect(button.accessibilityLabel()?.isEmpty == false)
                    #expect(button.accessibilityHelp()?.isEmpty == false)
                    #expect(button.accessibilityValue() as? String == available)
                }
                hud.actionButtonsForTesting[0].isEnabled = false
                #expect(hud.actionButtonsForTesting[0].accessibilityValue() as? String == unavailable)
                hud.actionButtonsForTesting[0].isEnabled = true
                #expect(hud.actionButtonsForTesting[0].accessibilityValue() as? String == available)

                // Auto pill updates VoiceOver label and value across idle, running, needs-AX, and limit states.
                let pill = hud.autoButtonForTesting
                #expect(pill.imagePosition == .imageLeading)
                #expect(pill.imageHugsTitle)
                #expect(!pill.attributedTitle.string.hasPrefix(" "))
                #expect(pill.accessibilityRole() == .button)
                #expect(pill.accessibilityLabel() == (language == .zhHans ? "向下自动滚动" : "Auto-Scroll Down"))
                #expect(pill.accessibilityValue() as? String == (language == .zhHans ? "未开启" : "Off"))

                hud.updateAutoScroll(
                    isRunning: true,
                    status: CCXL10n.text("Auto-scrolling", zh: "滚动中…"),
                    accent: .autoScroll
                )
                #expect(pill.accessibilityLabel() == (language == .zhHans ? "暂停自动滚动" : "Pause Auto-Scroll"))
                #expect(pill.accessibilityValue() as? String == (language == .zhHans ? "运行中" : "Running"))

                hud.updateAutoScroll(
                    isRunning: false,
                    status: CCXL10n.text("Needs Accessibility", zh: "需要辅助功能"),
                    accent: .warning
                )
                #expect(pill.accessibilityLabel() == (language == .zhHans ? "打开辅助功能设置" : "Open Accessibility Settings"))
                #expect(pill.accessibilityValue() as? String == (language == .zhHans ? "需要辅助功能" : "Needs Accessibility"))

                hud.updateAutoScroll(
                    isRunning: false,
                    status: CCXL10n.text("Max height", zh: "已达最大高度"),
                    accent: .warning,
                    isAtHeightLimit: true
                )
                #expect(pill.accessibilityLabel() == (language == .zhHans ? "自动滚动" : "Auto-Scroll"))
                #expect(pill.accessibilityValue() as? String == (language == .zhHans ? "已达最大高度" : "Maximum height reached"))

                // Finalizing status fits without overlap inside HUD bounds.
                hud.showFinalizing(status: CCXL10n.text("Stitching…", zh: "正在拼接…"))
                #expect(hud.statusLabelTextForTesting == (language == .zhHans ? "正在拼接…" : "Stitching…"))
                let frames = hud.hudControlFrames
                #expect(frames.count == 9)
                #expect(frames.allSatisfy { hud.hudContentBounds.contains($0) })
            }
        }
    }

    @Test func scrollCaptureStartOrdersHUDWithoutStealingKeyFocusAndButtonsAcceptFirstMouse() throws {
        let image = try makeSolidImage(width: 240, height: 180)
        let request = ScrollCaptureRequest(
            displayID: 1,
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            localRect: CGRect(x: 120, y: 160, width: 240, height: 180),
            screenRect: CGRect(x: 120, y: 160, width: 240, height: 180),
            scale: 1,
            initialImage: image
        )

        var outcomes: [SnipOutcome] = []
        let controller = ScrollCaptureController(
            request: request,
            engineStarterForTesting: { _ in },
            onFinish: { outcomes.append($0) }
        )
        defer { controller.cancel() }

        controller.start(presentPanels: true)
        let hud = try #require(controller.hudPanelForTesting)
        // HUD must order front without making itself key so immediate Down Arrow / Page Down / Space
        // scrolling stays with the underlying document until the user clicks the HUD.
        #expect(!hud.isKeyWindow)
        #expect(hud.canBecomeKey)
        #expect(!hud.canBecomeMain)
        #expect(hud.autoButtonForTesting.acceptsFirstMouse(for: nil))
        #expect(hud.actionButtonsForTesting.count == 5)
        for button in hud.actionButtonsForTesting {
            #expect(button.acceptsFirstMouse(for: nil))
        }
        CCXL10n.withLanguageForTesting(.en) {
            let orderedHUD = ScrollCaptureHUDPanel(
                captureRect: CGRect(x: 100, y: 100, width: 420, height: 320),
                visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
            )
            defer { orderedHUD.close() }
            let tooltips = orderedHUD.actionButtonsForTesting.map { $0.toolTip ?? "" }
            #expect(tooltips == [
                "Copy Text (OCR) (T)",
                "Save PNG (⌘S)",
                "Pin (Return)",
                "Copy (⌘C)",
                "Cancel (Esc)",
            ])
        }
    }

    @Test func scrollControllerGlobalEscapeCancelsActiveIgnoresModifiersAndFinalizingAndRemovesMonitors() async throws {
        let initial = try makeSolidImage(width: 240, height: 180)
        let stitched = try makeSolidImage(width: 240, height: 420)
        let request = ScrollCaptureRequest(
            displayID: 1,
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            localRect: CGRect(x: 120, y: 160, width: 240, height: 180),
            screenRect: CGRect(x: 120, y: 160, width: 240, height: 180),
            scale: 1,
            initialImage: initial
        )

        // 1. Active session accepts bare/ignored-flag Escape and rejects modified Escape.
        var outcomes: [SnipOutcome] = []
        let activeController = ScrollCaptureController(
            request: request,
            engineStarterForTesting: { _ in },
            onFinish: { outcomes.append($0) }
        )
        activeController.start(presentPanels: false)
        #expect(activeController.hasLocalKeyMonitorForTesting)

        #expect(activeController.shouldHandleGlobalEscape(modifiers: []))
        #expect(activeController.shouldHandleGlobalEscape(modifiers: [.capsLock, .numericPad, .function]))
        #expect(!activeController.shouldHandleGlobalEscape(modifiers: [.command]))
        #expect(!activeController.shouldHandleGlobalEscape(modifiers: [.shift]))
        #expect(!activeController.shouldHandleGlobalEscape(modifiers: [.option]))
        #expect(!activeController.shouldHandleGlobalEscape(modifiers: [.control]))

        #expect(!activeController.handleGlobalEscapeKeyDown(modifiers: [.command]))
        #expect(outcomes.isEmpty)

        #expect(activeController.handleGlobalEscapeKeyDown(modifiers: []))
        #expect(outcomes.count == 1)
        if case .cancelled? = outcomes.first {
            // Expected.
        } else {
            Issue.record("Expected .cancelled outcome from global Escape, got \(outcomes)")
        }
        #expect(!activeController.hasGlobalKeyMonitorForTesting)
        #expect(!activeController.hasLocalKeyMonitorForTesting)
        #expect(!activeController.shouldHandleGlobalEscape(modifiers: []))
        #expect(!activeController.handleGlobalEscapeKeyDown(modifiers: []))

        // 2. Finalizing session removes monitors and ignores global Escape until completion.
        var finishingOutcomes: [SnipOutcome] = []
        var finishEntered = false
        var releaseFinish: CheckedContinuation<CGImage?, Never>?
        let finishingController = ScrollCaptureController(
            request: request,
            engineStarterForTesting: { _ in },
            engineFinisherForTesting: {
                await withCheckedContinuation { continuation in
                    finishEntered = true
                    releaseFinish = continuation
                }
            },
            onFinish: { finishingOutcomes.append($0) }
        )
        finishingController.start(presentPanels: false)
        let hud = try #require(finishingController.hudPanelForTesting)
        hud.onPin?()

        for _ in 0..<40 where !finishEntered {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(finishEntered)
        #expect(!finishingController.hasGlobalKeyMonitorForTesting)
        #expect(!finishingController.hasLocalKeyMonitorForTesting)
        #expect(!finishingController.shouldHandleGlobalEscape(modifiers: []))
        #expect(!finishingController.handleGlobalEscapeKeyDown(modifiers: []))
        #expect(finishingOutcomes.isEmpty)

        releaseFinish?.resume(returning: stitched)
        for _ in 0..<40 where finishingOutcomes.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard case let .pin(result)? = finishingOutcomes.first else {
            Issue.record("Expected .pin outcome after finalizing, got \(finishingOutcomes)")
            return
        }
        #expect(result.image.height == 420)
    }

    @Test func scrollControllerMakesHUDKeyWhenReachingBottomOrHeightLimitOnce() throws {
        let initial = try makeSolidImage(width: 240, height: 180)
        let request = ScrollCaptureRequest(
            displayID: 1,
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            localRect: CGRect(x: 120, y: 160, width: 240, height: 180),
            screenRect: CGRect(x: 120, y: 160, width: 240, height: 180),
            scale: 1,
            initialImage: initial
        )

        let autoScroll = AutoScrollDriver(
            trustChecker: { true },
            pointerLocationProvider: { CGPoint(x: 240, y: 250) },
            pointerWarper: { _ in },
            scrollPoster: { _, _ in },
            startDelay: 0,
            tickInterval: 60
        )
        let controller = ScrollCaptureController(
            request: request,
            autoScroll: autoScroll,
            engineStarterForTesting: { _ in },
            onFinish: { _ in }
        )
        defer { controller.cancel() }

        controller.start(presentPanels: false)
        let hud = try #require(controller.hudPanelForTesting)
        #expect(hud.makeKeyCallCountForTesting == 0)

        // Reaching bottom via Auto-Scroll focuses the HUD so completion shortcuts work immediately.
        autoScroll.onReachedBottom?()
        #expect(hud.statusLabelTextForTesting == CCXL10n.text("Reached bottom", zh: "已到底部"))
        #expect(hud.makeKeyCallCountForTesting == 1)

        // Normal progress does not call makeKey().
        controller.engineForTesting.onProgress?(ScrollCaptureProgress(
            pixelWidth: 240,
            pixelHeight: 360,
            frameCount: 2,
            previewImage: nil,
            reachedLimit: false
        ))
        #expect(hud.makeKeyCallCountForTesting == 1)

        // Hitting height limit focuses the HUD once on transition (and does not spam on subsequent frames).
        controller.engineForTesting.onProgress?(ScrollCaptureProgress(
            pixelWidth: 240,
            pixelHeight: 16_000,
            frameCount: 10,
            previewImage: nil,
            reachedLimit: true
        ))
        #expect(hud.statusLabelTextForTesting == CCXL10n.text("Max height", zh: "已达最大高度"))
        #expect(hud.makeKeyCallCountForTesting == 2)

        controller.engineForTesting.onProgress?(ScrollCaptureProgress(
            pixelWidth: 240,
            pixelHeight: 16_000,
            frameCount: 11,
            previewImage: nil,
            reachedLimit: true
        ))
        #expect(hud.makeKeyCallCountForTesting == 2)
    }
}
