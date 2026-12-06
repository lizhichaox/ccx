import AppKit
import CCXAnnotate
import CCXCore
import os
import ScreenCaptureKit

/// Borderless, non-activating overlay panel that can still become key for keyboard shortcuts.
final class SnipOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Owns one `SnipOverlayPanel` per display for the duration of a snip session.
@MainActor
final class SnipOverlayController {
    static let silhouetteCommitTimeoutNanoseconds: UInt64 = 120_000_000
    static let maxCachedSilhouettes = 8
    static let maxCachedSilhouetteBytes = 64 * 1024 * 1024

    private struct ObserverBox: Sendable {
        let center: UncheckedSendableBox<NotificationCenter>
        let token: UncheckedSendableBox<NSObjectProtocol>
    }

    var snapshots: [DisplaySnapshot]
    let detector: SmartElementDetector
    var shareableWindows: [CGWindowID: UncheckedSendableBox<SCWindow>]
    let silhouetteProvider: (@Sendable (CGWindowID, CGFloat) async -> CapturedWindowSilhouette?)?
    let selectionMode: SnipSelectionMode
    private let initialStyle: AnnotationStyle
    private let previousSelections: [CGDirectDisplayID: CGRect]
    private let initialSelection: (displayID: CGDirectDisplayID, localRect: CGRect)?
    private let notificationCenter: NotificationCenter
    private let onStyleUpdated: ((AnnotationStyle) -> Void)?
    let onSelectionCommitted: ((CGDirectDisplayID, CGRect) -> Void)?
    private let onRequestScrollCapture: ((ScrollCaptureRequest) -> Void)?
    let onFinish: (SnipOutcome) -> Void
    var panels: [SnipOverlayPanel] = []
    private var views: [SnipOverlayView] = []
    private let screenParametersObserverLock = OSAllocatedUnfairLock<ObserverBox?>(initialState: nil)
    var silhouetteTasks: [CGWindowID: Task<CapturedWindowSilhouette?, Never>] = [:]
    var resolvedSilhouettes: [CGWindowID: CapturedWindowSilhouette?] = [:]
    var resolvedSilhouetteBytes: [CGWindowID: Int] = [:]
    var totalCachedSilhouetteBytes = 0
    var resolvedSilhouetteOrder: [CGWindowID] = []
    var previewUpdateTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    var finishTask: Task<Void, Never>?
    var isFinishing = false
    private var isScrollConfirmationInFlight = false
    var isClosed = false
    internal var confirmScrollDiscardAnnotationsHandler: ((Int) -> Bool)?

    init(
        snapshots: [DisplaySnapshot],
        detector: SmartElementDetector,
        shareableWindows: [CGWindowID: UncheckedSendableBox<SCWindow>] = [:],
        silhouetteProvider: (@Sendable (CGWindowID, CGFloat) async -> CapturedWindowSilhouette?)? = nil,
        selectionMode: SnipSelectionMode = .snip,
        initialStyle: AnnotationStyle = AnnotationStyle(),
        previousSelections: [CGDirectDisplayID: CGRect] = [:],
        initialSelection: (displayID: CGDirectDisplayID, localRect: CGRect)? = nil,
        notificationCenter: NotificationCenter = .default,
        onStyleUpdated: ((AnnotationStyle) -> Void)? = nil,
        onSelectionCommitted: ((CGDirectDisplayID, CGRect) -> Void)? = nil,
        onRequestScrollCapture: ((ScrollCaptureRequest) -> Void)? = nil,
        onFinish: @escaping (SnipOutcome) -> Void
    ) {
        self.snapshots = snapshots
        self.detector = detector
        self.shareableWindows = shareableWindows
        self.silhouetteProvider = silhouetteProvider
        self.selectionMode = selectionMode
        self.initialStyle = initialStyle
        self.previousSelections = previousSelections
        self.initialSelection = initialSelection
        self.notificationCenter = notificationCenter
        self.onStyleUpdated = onStyleUpdated
        self.onSelectionCommitted = onSelectionCommitted
        self.onRequestScrollCapture = onRequestScrollCapture
        self.onFinish = onFinish
    }

    deinit {
        removeScreenParametersObserver()
    }

    func show() {
        let screensByID = Dictionary(
            NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, NSScreen)? in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return nil
                }
                return (CGDirectDisplayID(number.uint32Value), screen)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let mouse = NSEvent.mouseLocation
        let activeIndex = Self.matchingSnapshotIndex(for: mouse, in: snapshots.map(\.screenFrame))
        var keyPanel: SnipOverlayPanel?

        var initialSelectionIndex: Int?
        if let initialSelection, selectionMode == .snip {
            initialSelectionIndex = snapshots.firstIndex(where: { $0.displayID == initialSelection.displayID })
        }
        let targetKeyIndex = initialSelectionIndex ?? activeIndex

        for (index, snapshot) in snapshots.enumerated() {
            let screen = screensByID[snapshot.displayID]
            let topInset = screen?.safeAreaInsets.top ?? 0
            let panel = SnipOverlayPanel(
                contentRect: snapshot.screenFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            Self.configurePanel(panel, frame: snapshot.screenFrame)

            let view = SnipOverlayView(
                snapshot: snapshot,
                topInset: topInset,
                selectionMode: selectionMode,
                initialStyle: initialStyle,
                previousSelectionRect: previousSelections[snapshot.displayID]
            )
            view.hoverTargetProvider = { [weak self] global in
                self?.detector.hoverLookup(at: global) ?? (nil, false)
            }
            view.hoverRectProvider = { [weak self] global in self?.detector.windowRect(at: global) }
            view.shouldQueryElementRect = { [weak self] global in
                self?.detector.shouldRequestElementRect(at: global) ?? false
            }
            view.elementRectRequester = { [weak self, weak view] global in
                guard let self, let view else { return }
                let epoch = view.axEpoch
                self.detector.requestElementRect(at: global) { rect, point, isOverlay in
                    view.applyRefinedElementRect(
                        rect,
                        forGlobalPoint: point,
                        isOverlayElement: isOverlay,
                        epoch: epoch
                    )
                }
            }
            view.cancelElementRectRequests = { [weak self] in
                self?.detector.cancelPendingRequests()
            }
            view.onStyleUpdated = { [weak self] style in
                self?.onStyleUpdated?(style)
            }
            view.onHoverActive = { [weak self, weak view] in
                guard let self, let view else { return }
                for other in self.views where other !== view && other.machine.isHovering {
                    other.clearHover()
                }
            }
            view.hasSiblingSelection = { [weak self, weak view] in
                guard let self, let view else { return false }
                return self.views.contains { $0 !== view && !$0.machine.isHovering }
            }
            view.onBeginInteraction = { [weak self, weak view] in
                guard let self, let view else { return }
                for other in self.views where other !== view { other.resetSelection() }
            }
            view.shouldBecomeKeyOnHover = { [weak self] in
                guard let self else { return true }
                return !self.views.contains { !$0.machine.isHovering }
            }
            view.onSelectionChanged = { [weak self, weak view] localRect in
                guard let self, let view else { return }
                self.handleSelectionChanged(localRect, on: view)
            }
            view.onFinish = { [weak self, weak view] action in
                guard let self, let view else { return }
                self.finish(action, from: view)
            }
            panel.contentView = view
            panel.initialFirstResponder = view
            panel.makeFirstResponder(view)
            panels.append(panel)
            views.append(view)
            if index == targetKeyIndex { keyPanel = panel }
        }

        if let initialSelection, let selectedIndex = initialSelectionIndex {
            views[selectedIndex].selectInitialRect(initialSelection.localRect)
            for (index, view) in views.enumerated() where index != selectedIndex {
                view.clearHover()
            }
        } else {
            for (index, view) in views.enumerated() {
                view.primeWithMouseLocation(mouse, allowClosedEdge: index == activeIndex)
            }
        }
        for panel in panels { panel.orderFrontRegardless() }
        let key = keyPanel ?? panels.first
        key?.makeKeyAndOrderFront(nil)
        if let key, let view = key.contentView {
            key.makeFirstResponder(view)
            (view as? SnipOverlayView)?.invalidateCursor()
        }

        installScreenParametersObserver()
    }

    internal func installScreenParametersObserver() {
        removeScreenParametersObserver()
        let observer = notificationCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenParametersChanged()
            }
        }
        let box = ObserverBox(
            center: UncheckedSendableBox(notificationCenter),
            token: UncheckedSendableBox(observer)
        )
        screenParametersObserverLock.withLock { $0 = box }
    }

    private nonisolated func removeScreenParametersObserver() {
        let existing = screenParametersObserverLock.withLock { state -> ObserverBox? in
            let current = state
            state = nil
            return current
        }
        if let existing {
            existing.center.value.removeObserver(existing.token.value)
        }
    }

    private func handleScreenParametersChanged() {
        guard !isClosed, !isFinishing else { return }
        close()
        onFinish(.cancelled)
    }

    /// Finds the display index containing `globalPoint`, preferring strict half-open containment
    /// and falling back to inclusive edges so top Menu Bar / right-edge points still match.
    nonisolated static func matchingSnapshotIndex(for globalPoint: CGPoint, in frames: [CGRect]) -> Int? {
        if let strict = frames.firstIndex(where: { $0.contains(globalPoint) }) {
            return strict
        }
        return frames.firstIndex { frame in
            globalPoint.x >= frame.minX && globalPoint.x <= frame.maxX &&
            globalPoint.y >= frame.minY && globalPoint.y <= frame.maxY
        }
    }

    static func configurePanel(_ panel: SnipOverlayPanel, frame: CGRect) {
        // Setting `isFloatingPanel` resets `level` to `.floating`, so assign `.screenSaver` afterward.
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.becomesKeyOnlyIfNeeded = false
        panel.worksWhenModal = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = true
        panel.backgroundColor = .black
        panel.hasShadow = false
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        panel.animationBehavior = .none
        panel.setFrame(frame, display: false)
    }

    /// Wires a view directly to this controller without ordering screen-covering panels on screen.
    internal func attachViewForTesting(_ view: SnipOverlayView) {
        view.hoverRectProvider = { [weak self] global in self?.detector.windowRect(at: global) }
        view.onSelectionChanged = { [weak self, weak view] localRect in
            guard let self, let view else { return }
            self.handleSelectionChanged(localRect, on: view)
        }
        view.onFinish = { [weak self, weak view] action in
            guard let self, let view else { return }
            self.finish(action, from: view)
        }
        views.append(view)
    }

    /// Tears down all panels without reporting an outcome.
    func close() {
        isClosed = true
        isFinishing = true
        finishTask?.cancel()
        finishTask = nil
        for task in previewUpdateTasks.values { task.cancel() }
        previewUpdateTasks.removeAll()
        for task in silhouetteTasks.values { task.cancel() }
        silhouetteTasks.removeAll()
        resolvedSilhouettes.removeAll()
        resolvedSilhouetteBytes.removeAll()
        totalCachedSilhouetteBytes = 0
        resolvedSilhouetteOrder.removeAll()
        shareableWindows.removeAll()
        snapshots.removeAll()

        removeScreenParametersObserver()
        confirmScrollDiscardAnnotationsHandler = nil
        detector.cancelPendingRequests()
        NSCursor.arrow.set()
        for view in views {
            view.tearDown()
            view.onFinish = nil
            view.onSelectionChanged = nil
            view.onBeginInteraction = nil
            view.onHoverActive = nil
            view.hasSiblingSelection = nil
            view.shouldBecomeKeyOnHover = nil
            view.hoverTargetProvider = nil
            view.hoverRectProvider = nil
            view.shouldQueryElementRect = nil
            view.elementRectRequester = nil
            view.cancelElementRectRequests = nil
            view.onStyleUpdated = nil
        }
        for panel in panels {
            panel.makeFirstResponder(nil)
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        panels.removeAll()
        views.removeAll()
    }

    // MARK: - Action Dispatch

    private func finish(_ action: OverlayAction, from view: SnipOverlayView) {
        guard !isClosed, !isFinishing, !isScrollConfirmationInFlight else { return }

        let renderError = CCXL10n.text("Could not render selected region", zh: "无法渲染选区图像")

        switch action {
        case let .pin(rect):
            finishImageExport(rect: rect, from: view, renderError: renderError, buildOutcome: SnipOutcome.pin)
        case let .copy(rect):
            finishImageExport(rect: rect, from: view, renderError: renderError, buildOutcome: SnipOutcome.copy)
        case let .save(rect):
            finishImageExport(rect: rect, from: view, renderError: renderError, buildOutcome: SnipOutcome.save)
        case let .quickSave(rect):
            finishImageExport(rect: rect, from: view, renderError: renderError, buildOutcome: SnipOutcome.quickSave)
        case let .scroll(rect):
            let annotationCount = view.annotations.items.count
            if annotationCount > 0 {
                isScrollConfirmationInFlight = true
                let confirmed = confirmScrollDiscardAnnotationsHandler?(annotationCount)
                    ?? Self.presentScrollDiscardAnnotationsAlert()
                isScrollConfirmationInFlight = false
                guard !isClosed, !isFinishing else { return }
                guard confirmed else {
                    if let panel = view.window {
                        panel.makeKeyAndOrderFront(nil)
                        panel.makeFirstResponder(view)
                        view.invalidateCursor()
                    }
                    return
                }
            }
            let initialResult = Self.makeResult(localRect: rect, snapshot: view.snapshot, detachFromSnapshot: true)
            if initialResult != nil {
                onSelectionCommitted?(view.snapshot.displayID, rect)
            }
            close()
            if let initialResult, let onRequestScrollCapture {
                let request = ScrollCaptureRequest(
                    displayID: view.snapshot.displayID,
                    displayFrame: view.snapshot.screenFrame,
                    localRect: rect,
                    screenRect: initialResult.screenRect,
                    scale: initialResult.scale,
                    initialImage: initialResult.image
                )
                onRequestScrollCapture(request)
            } else {
                onFinish(.failed(renderError))
            }
        case let .ocr(rect):
            let result = Self.makeResult(
                localRect: rect,
                snapshot: view.snapshot,
                document: view.annotations,
                mosaicCache: view.mosaicCache
            )
            if result != nil {
                onSelectionCommitted?(view.snapshot.displayID, rect)
            }
            let outcome = result.map(SnipOutcome.ocr) ?? .failed(renderError)
            close()
            onFinish(outcome)
        case let .record(rect):
            let standardized = rect.standardized
            let localBounds = CGRect(origin: .zero, size: view.snapshot.screenFrame.size)
            let clipped = standardized.intersection(localBounds)
            let effectiveLocal = (!clipped.isNull && clipped.width >= 1 && clipped.height >= 1) ? clipped : standardized
            let scale = view.snapshot.screenFrame.width > 0
                ? CGFloat(view.snapshot.image.width) / view.snapshot.screenFrame.width
                : view.snapshot.backingScaleFactor
            let screenRect = effectiveLocal.offsetBy(dx: view.snapshot.screenFrame.minX, dy: view.snapshot.screenFrame.minY)
            onSelectionCommitted?(view.snapshot.displayID, effectiveLocal)
            close()
            onFinish(.record(RecordRegionRequest(
                displayID: view.snapshot.displayID,
                displayFrame: view.snapshot.screenFrame,
                localRect: effectiveLocal,
                screenRect: screenRect,
                scale: scale
            )))
        case let .copyColor(sample, format):
            close()
            onFinish(.copiedColor(sample, format))
        case .cancel:
            close()
            onFinish(.cancelled)
        }
    }

    private static func presentScrollDiscardAnnotationsAlert() -> Bool {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = CCXL10n.text(
            "Discard Annotations for Scroll Capture?",
            zh: "进入长截屏并丢弃标注？"
        )
        alert.informativeText = CCXL10n.text(
            "Scroll Capture stitches live scrolling frames without existing overlay annotations.",
            zh: "长截屏会拼接实时滚动画面，当前选区上的标注将被丢弃。"
        )
        _ = alert.addButton(withTitle: CCXL10n.text("Cancel", zh: "取消"))
        let continueButton = alert.addButton(withTitle: CCXL10n.text("Continue", zh: "继续"))
        continueButton.hasDestructiveAction = true
        alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        return alert.runModal() == .alertSecondButtonReturn
    }
}
