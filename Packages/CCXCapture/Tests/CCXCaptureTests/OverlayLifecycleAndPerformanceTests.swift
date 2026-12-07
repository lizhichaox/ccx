import AppKit
@testable import CCXAnnotate
import CCXCore
import CoreGraphics
import Foundation
import os
import Testing
@testable import CCXCapture

@Suite("OverlayLifecycleAndPerformance")
@MainActor
struct OverlayLifecycleAndPerformanceTests {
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

    private func makeSnapshot(
        displayID: CGDirectDisplayID = 1,
        origin: CGPoint = .zero,
        size: CGSize = CGSize(width: 240, height: 140),
        scale: CGFloat = 2
    ) throws -> DisplaySnapshot {
        let width = Int(size.width * scale)
        let height = Int(size.height * scale)
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.18, green: 0.36, blue: 0.62, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        return DisplaySnapshot(
            displayID: displayID,
            screenFrame: CGRect(origin: origin, size: size),
            backingScaleFactor: scale,
            image: image
        )
    }

    private func makeMouseEvent(type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
    }

    private func waitOnBackground(_ semaphore: DispatchSemaphore) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                _ = semaphore.wait(timeout: .now() + 3)
                continuation.resume()
            }
        }
    }

    // MARK: - P0: Off-Main-Thread NSView Deallocation Hazard

    @Test func axQueryCompletionWeaklyCapturesSnipOverlayViewSoDeallocNeverHappensOffMainThread() async throws {
        let ipcStarted = DispatchSemaphore(value: 0)
        let releaseIPC = DispatchSemaphore(value: 0)
        defer { releaseIPC.signal() }

        let worker = AXQueryWorker(excludedPID: 1, minimumInterval: 0) { _, _ in
            ipcStarted.signal()
            _ = releaseIPC.wait(timeout: .now() + 3)
            return AXQueryWorker.QueryResult(
                rect: CGRect(x: 30, y: 30, width: 100, height: 60),
                isOverlay: false,
                timedOut: false
            )
        }

        let detector = SmartElementDetector(customAXWorker: worker)
        let targetWindow = DetectedWindow(
            windowID: 501,
            ownerPID: 7777,
            ownerName: "TestTarget",
            layer: 0,
            frame: CGRect(x: 0, y: 0, width: 240, height: 140),
            allowsTier2Refinement: true
        )
        detector.setDetectedStateForTesting(
            regularWindows: [targetWindow],
            windows: [targetWindow],
            fallbackOverlayWindows: []
        )

        weak var weakView: SnipOverlayView?
        do {
            let snapshot = try makeSnapshot()
            let controller = SnipOverlayController(
                snapshots: [snapshot],
                detector: detector,
                onFinish: { _ in }
            )
            let view = SnipOverlayView(snapshot: snapshot, topInset: 0)
            weakView = view
            controller.attachViewForTesting(view)

            // Trigger an AX query on AXQueryWorker's background queue and wait until IPC is actively blocked.
            view.mouseMoved(with: try makeMouseEvent(type: .mouseMoved, at: CGPoint(x: 80, y: 70)))
            await waitOnBackground(ipcStarted)

            // Close overlay while AXQueryWorker still holds the completion closure off the main thread.
            controller.close()
        }

        // `SnipOverlayView` must deallocate immediately on `@MainActor` BEFORE `releaseIPC` fires,
        // proving `AXQueryWorker` never strongly retains an `NSView` across queues.
        #expect(weakView == nil)
    }

    // MARK: - P0: Full-Screen Alert Space Behavior & Previous App Focus Restoration

    @Test func scrollDiscardAnnotationsAlertUsesSafeFullScreenCollectionBehaviorAndRestoresPreviousApp() {
        let alert = SnipOverlayController.makeScrollDiscardAnnotationsAlert()
        #expect(alert.window.collectionBehavior == [.canJoinAllSpaces, .fullScreenAuxiliary])
        #expect(!alert.window.collectionBehavior.contains(.moveToActiveSpace))
        #expect(alert.window.level.rawValue == NSWindow.Level.screenSaver.rawValue + 1)

        // When frontmost app is NOT ownPID, `runScrollDiscardAnnotationsAlert` activates self,
        // runs the modal, and reactivates the previous app on both confirm and cancel.
        let currentApp = NSRunningApplication.current
        let otherOwnPID = currentApp.processIdentifier + 1
        for (response, expectedConfirmed) in [
            (NSApplication.ModalResponse.alertSecondButtonReturn, true),
            (NSApplication.ModalResponse.alertFirstButtonReturn, false),
        ] {
            var events: [String] = []
            let confirmed = SnipOverlayController.runScrollDiscardAnnotationsAlert(
                ownPID: otherOwnPID,
                frontmostApplication: { currentApp },
                activateSelf: { events.append("activateSelf") },
                runModal: { presentedAlert in
                    #expect(presentedAlert.window.collectionBehavior == [.canJoinAllSpaces, .fullScreenAuxiliary])
                    events.append("runModal")
                    return response
                },
                reactivatePrevious: { app in
                    #expect(app === currentApp)
                    events.append("reactivatePrevious")
                }
            )
            #expect(confirmed == expectedConfirmed)
            #expect(events == ["activateSelf", "runModal", "reactivatePrevious"])
        }

        // When CCX itself is already frontmost, no redundant reactivation is attempted.
        var selfEvents: [String] = []
        let cancelled = SnipOverlayController.runScrollDiscardAnnotationsAlert(
            ownPID: currentApp.processIdentifier,
            frontmostApplication: { currentApp },
            activateSelf: { selfEvents.append("activateSelf") },
            runModal: { _ in
                selfEvents.append("runModal")
                return .alertFirstButtonReturn
            },
            reactivatePrevious: { _ in
                selfEvents.append("reactivatePrevious")
            }
        )
        #expect(!cancelled)
        #expect(selfEvents == ["activateSelf", "runModal"])
    }

    // MARK: - P0 + P1: Conditional Cursor Reset & GPU Cache Clearing in close()

    @Test func closeRestoresCursorOnlyWhenCustomNonArrowCursorWasAppliedAndClearsGPUCaches() throws {
        // 1. No custom cursor applied (headless view without panel): close() must NOT clobber cursor.
        let snapshot1 = try makeSnapshot()
        let controller1 = SnipOverlayController(
            snapshots: [snapshot1],
            detector: SmartElementDetector(enableAccessibility: false),
            onFinish: { _ in }
        )
        let headlessView = SnipOverlayView(snapshot: snapshot1, topInset: 0)
        controller1.attachViewForTesting(headlessView)
        var resetCount1 = 0
        controller1.cursorResetHandlerForTesting = { resetCount1 += 1 }
        controller1.close()
        #expect(resetCount1 == 0)

        // 2. Active panel view hovered and applied `.crosshair`: close() resets cursor once, idempotently.
        let snapshot2 = try makeSnapshot()
        let controller2 = SnipOverlayController(
            snapshots: [snapshot2],
            detector: SmartElementDetector(enableAccessibility: false),
            onFinish: { _ in }
        )
        let panel = SnipOverlayPanel(
            contentRect: snapshot2.screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        SnipOverlayController.configurePanel(panel, frame: snapshot2.screenFrame)
        let hostedView = SnipOverlayView(snapshot: snapshot2, topInset: 0)
        panel.contentView = hostedView
        controller2.panels = [panel]
        controller2.attachViewForTesting(hostedView)

        hostedView.mouseMoved(with: try makeMouseEvent(type: .mouseMoved, at: CGPoint(x: 60, y: 60)))
        #expect(hostedView.didSetSystemCursor)
        #expect(hostedView.lastAppliedCursor === NSCursor.crosshair)

        var resetCount2 = 0
        controller2.cursorResetHandlerForTesting = { resetCount2 += 1 }

        // Ensure shared GPU cache clear is invoked during close() when CIContext was initialized.
        let mosaicCache = MosaicImageCache(baseImage: snapshot2.image)
        _ = mosaicCache.filteredImage(mode: .blur, size: .medium, backingScale: 2)
        let clearsBefore = MosaicImageCache.sharedGPUCacheClearCountForTesting

        controller2.close()
        #expect(resetCount2 == 1)
        #expect(MosaicImageCache.sharedGPUCacheClearCountForTesting == clearsBefore + 1)

        // Repeated close() must not clobber cursor again.
        controller2.close()
        #expect(resetCount2 == 1)
    }

    // MARK: - P0: Defensive deinit Cleanup When close() Is Skipped

    @Test func overlayControllerDeinitWithoutCloseCancelsTasksRemovesObserverAndClosesPanels() async throws {
        let trackingCenter = TrackingNotificationCenter()
        weak var weakController: SnipOverlayController?
        weak var weakView: SnipOverlayView?
        var capturedPanel: SnipOverlayPanel?
        var capturedFinishTask: Task<Void, Never>?
        var capturedPreviewTask: Task<Void, Never>?
        var capturedSilhouetteTask: Task<CapturedWindowSilhouette?, Never>?

        var controller: SnipOverlayController?
        try autoreleasepool {
            let snapshot = try makeSnapshot()
            let created = SnipOverlayController(
                snapshots: [snapshot],
                detector: SmartElementDetector(enableAccessibility: false),
                notificationCenter: trackingCenter,
                onFinish: { _ in }
            )
            controller = created
            weakController = created
            created.installScreenParametersObserver()

            let panel = SnipOverlayPanel(
                contentRect: snapshot.screenFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            SnipOverlayController.configurePanel(panel, frame: snapshot.screenFrame)
            let view = SnipOverlayView(snapshot: snapshot, topInset: 0)
            panel.contentView = view
            created.panels = [panel]
            created.attachViewForTesting(view)
            weakView = view
            capturedPanel = panel

            let finishTask = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
            let previewTask = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
            let silhouetteTask = Task<CapturedWindowSilhouette?, Never> {
                try? await Task.sleep(for: .seconds(60))
                return nil
            }
            created.finishTask = finishTask
            created.previewUpdateTasks[ObjectIdentifier(view)] = previewTask
            created.silhouetteTasks[42] = silhouetteTask
            capturedFinishTask = finishTask
            capturedPreviewTask = previewTask
            capturedSilhouetteTask = silhouetteTask
        }
        await Task.yield()
        #expect(controller != nil)
        // Drop the controller without calling `close()` inside an autorelease pool so AppKit's
        // autoreleased `contentView` reference drains deterministically.
        autoreleasepool {
            controller = nil
        }

        #expect(weakController == nil)
        #expect(capturedPanel?.contentView == nil)
        autoreleasepool {
            capturedPanel = nil
        }
        #expect(weakView == nil)
        #expect(capturedFinishTask?.isCancelled == true)
        #expect(capturedPreviewTask?.isCancelled == true)
        #expect(capturedSilhouetteTask?.isCancelled == true)
        let observerCounts = trackingCenter.counts.withLock { $0 }
        #expect(observerCounts.added == 1 && observerCounts.removed == 1)
    }

    // MARK: - P1: Multi-Display 120 Hz Hover Cursor IPC Non-Interference

    @Test func multiDisplayHoverAvoidsRedundantClearHoverAndSiblingCursorIPCStorm() throws {
        let snapA = try makeSnapshot(displayID: 1, origin: CGPoint(x: 0, y: 0), size: CGSize(width: 240, height: 140))
        let snapB = try makeSnapshot(displayID: 2, origin: CGPoint(x: 240, y: 0), size: CGSize(width: 240, height: 140))
        let controller = SnipOverlayController(
            snapshots: [snapA, snapB],
            detector: SmartElementDetector(enableAccessibility: false),
            onFinish: { _ in }
        )
        defer { controller.close() }

        let panelA = SnipOverlayPanel(
            contentRect: snapA.screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let panelB = SnipOverlayPanel(
            contentRect: snapB.screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        SnipOverlayController.configurePanel(panelA, frame: snapA.screenFrame)
        SnipOverlayController.configurePanel(panelB, frame: snapB.screenFrame)

        let viewA = SnipOverlayView(snapshot: snapA, topInset: 0)
        let viewB = SnipOverlayView(snapshot: snapB, topInset: 0)
        panelA.contentView = viewA
        panelB.contentView = viewB
        controller.panels = [panelA, panelB]
        controller.attachViewForTesting(viewA)
        controller.attachViewForTesting(viewB)

        // Hover Display B first so it has active hover state.
        viewB.mouseMoved(with: try makeMouseEvent(type: .mouseMoved, at: CGPoint(x: 80, y: 60)))
        #expect(viewB.hasActiveHoverState)
        let siblingCursorSetsBefore = viewB.systemCursorSetCountForTesting

        // Now stream 20 hover updates on Display A: Display B must clear once and NEVER send cursor IPCs.
        for step in 0..<20 {
            let point = CGPoint(x: 30 + CGFloat(step * 4), y: 50)
            viewA.mouseMoved(with: try makeMouseEvent(type: .mouseMoved, at: point))
        }

        #expect(!viewB.hasActiveHoverState)
        #expect(viewB.systemCursorSetCountForTesting == siblingCursorSetsBefore)

        // Repeated clearHover() on an already-clear sibling is a strict no-op.
        for _ in 0..<5 {
            viewB.clearHover()
        }
        #expect(viewB.systemCursorSetCountForTesting == siblingCursorSetsBefore)
        #expect(!viewB.hasActiveHoverState)
    }

    // MARK: - P1 + P2: SnipCoordinator Cache Purge & Mid-Capture Overlay Prep Cancellation

    @Test func snipCoordinatorPurgeCachedResourcesClearsSelectionsTextBrushAndGPUCaches() throws {
        let coordinator = SnipCoordinator()
        coordinator.recordSelectionForTesting(displayID: 1, rect: CGRect(x: 10, y: 20, width: 100, height: 80))
        #expect(coordinator.lastSelectionCountForTesting == 1)

        // Seed BrushCursorCache, text measure cache, and shared GPU cache.
        _ = BrushCursorCache.shared.cursor(diameter: 18, kind: .freehand)
        #expect(BrushCursorCache.shared.cachedCountForTesting() >= 1)

        let textItem = AnnotationItem(
            kind: .text(origin: .zero, content: "sensitive-purge-check"),
            style: AnnotationStyle()
        )
        _ = textItem.boundingBox
        #expect(AnnotationItem.textMeasureCacheCountForTesting >= 1)

        let snapshot = try makeSnapshot()
        let mosaicCache = MosaicImageCache(baseImage: snapshot.image)
        _ = mosaicCache.filteredImage(mode: .blur, size: .medium, backingScale: 2)
        let gpuClearsBefore = MosaicImageCache.sharedGPUCacheClearCountForTesting

        coordinator.purgeCachedResources()

        #expect(coordinator.lastSelectionCountForTesting == 0)
        #expect(AnnotationItem.textMeasureCacheCountForTesting == 0)
        #expect(BrushCursorCache.shared.cachedCountForTesting() == 0)
        #expect(MosaicImageCache.sharedGPUCacheClearCountForTesting == gpuClearsBefore + 1)
    }

    @Test func cancelActiveSnipCancelsOverlayPrepTaskImmediatelyWhileCaptureSessionIsInFlight() async throws {
        let coordinator = SnipCoordinator()
        let captureEntered = DispatchSemaphore(value: 0)
        let captureContinuationBox = OSAllocatedUnfairLock<CheckedContinuation<ScreenSnapshotEngine.DisplayCaptureSession, Error>?>(initialState: nil)

        coordinator.sessionCapturerForTesting = {
            try await withCheckedThrowingContinuation { continuation in
                captureContinuationBox.withLock { $0 = continuation }
                captureEntered.signal()
            }
        }
        coordinator.overlayPrepRunnerForTesting = { _ in
            try? await Task.sleep(for: .seconds(60))
        }

        var outcomes: [SnipOutcome] = []
        coordinator.startSnip { outcome in
            outcomes.append(outcome)
        }

        await waitOnBackground(captureEntered)
        let activePrepTask = try #require(coordinator.overlayPrepTaskForTesting)
        #expect(!activePrepTask.isCancelled)
        #expect(coordinator.isSessionActive)

        // Cancel BEFORE captureSession() resumes: overlayPrepTask must cancel immediately.
        coordinator.cancelActiveSnip()
        #expect(activePrepTask.isCancelled)
        #expect(!coordinator.isSessionActive)
        #expect(coordinator.overlayPrepTaskForTesting == nil)
        #expect(outcomes.count == 1)
        if case .cancelled? = outcomes.first {
            // Expected.
        } else {
            Issue.record("Expected .cancelled outcome on immediate cancelActiveSnip()")
        }

        // Release suspended capture continuation cleanly so the cancelled Task finishes without leaking.
        let continuation = captureContinuationBox.withLock { existing -> CheckedContinuation<ScreenSnapshotEngine.DisplayCaptureSession, Error>? in
            let current = existing
            existing = nil
            return current
        }
        continuation?.resume(throwing: ScreenSnapshotError.captureFailed)
        await Task.yield()
        #expect(outcomes.count == 1)
    }
}
