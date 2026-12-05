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
}
