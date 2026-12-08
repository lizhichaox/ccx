import AppKit
import CCXCore
import os
import SwiftUI

enum OnboardingStep: Int, CaseIterable {
    case welcome = 0
    case permissions = 1
    case ready = 2
}

enum OnboardingAnchor: Equatable, Sendable {
    case belowMenuBar(NSRect)
    case centeredOnWindow(NSRect)
    case centeredOnActiveScreen
}

@MainActor
final class OnboardingFlowState: ObservableObject {
    static let springAnimation = Animation.spring(response: 0.30, dampingFraction: 0.86)

    @Published var step: OnboardingStep = .welcome
    @Published var requestedScreenRecording = false
    @Published var swipeOffset: CGFloat = 0
    @Published var snipCombo: HotKeyCombo = .defaultSnip
    @Published private(set) var languageRevision: UInt64 = 0

    func bumpLanguageRevision() {
        languageRevision &+= 1
    }

    func goNext() {
        guard let next = OnboardingStep(rawValue: step.rawValue + 1) else { return }
        step = next
    }

    func goPrevious() {
        guard let previous = OnboardingStep(rawValue: step.rawValue - 1) else { return }
        step = previous
    }
}

/// Hosts the compact 3-page Guide & Permissions flow with native horizontal swipe paging.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    static let windowSize = NSSize(width: 464, height: 344)

    private enum GestureAxis {
        case horizontal
        case vertical
    }

    private let model: PermissionStatusModel
    private let flow = OnboardingFlowState()
    private let onComplete: () -> Void
    private let onTrySnip: () -> Void
    private let onRelaunch: () -> Void
    private let onPermissionReset: @MainActor (Bool) -> Void
    private var window: NSWindow?

    var onWindowVisibilityChanged: ((Bool) -> Void)?
    private(set) var isWindowVisible = false

    private let eventMonitorLock = OSAllocatedUnfairLock<UncheckedSendableBox<Any>?>(initialState: nil)
    private let teardownBag = TeardownBag()
    private var accumulatedScrollX: CGFloat = 0
    private var accumulatedScrollY: CGFloat = 0
    private var lastHorizontalDelta: CGFloat = 0
    private var activeAxis: GestureAxis?
    private var lastDiscreteSwipeTime: TimeInterval = 0

    init(
        permissions: PermissionStatusModel = PermissionStatusModel(),
        snipCombo: HotKeyCombo = .defaultSnip,
        onComplete: @escaping () -> Void,
        onTrySnip: @escaping () -> Void,
        onRelaunch: @escaping () -> Void = {},
        onPermissionReset: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        self.model = permissions
        self.onComplete = onComplete
        self.onTrySnip = onTrySnip
        self.onRelaunch = onRelaunch
        self.onPermissionReset = onPermissionReset
        super.init()
        self.flow.snipCombo = snipCombo

        let consumerID = ObjectIdentifier(self)
        let eventMonitorLock = self.eventMonitorLock
        teardownBag.registerMainActor {
            permissions.stopPolling(consumerID: consumerID)
            let monitor = eventMonitorLock.withLock { box -> UncheckedSendableBox<Any>? in
                let current = box
                box = nil
                return current
            }
            if let monitor {
                NSEvent.removeMonitor(monitor.value)
            }
        }
    }

    func updateSnipCombo(_ combo: HotKeyCombo) {
        if flow.snipCombo != combo {
            flow.snipCombo = combo
        }
    }

    func handleLanguageChanged() {
        flow.bumpLanguageRevision()
    }

    func show(
        startingAt step: OnboardingStep = .welcome,
        anchor: OnboardingAnchor = .centeredOnActiveScreen,
        detectedStaleScreenRecording: Bool = false
    ) {
        flow.swipeOffset = 0
        flow.step = step

        let window = self.window ?? makeWindow()
        self.window = window
        model.refresh()
        if detectedStaleScreenRecording {
            flow.requestedScreenRecording = true
            model.markSuspectedStaleScreenRecordingGrant()
        }
        model.startPolling(for: self)

        let targetScreen = Self.targetScreen(for: anchor)
        let currentScreen = window.screen ?? WindowScreenLocator.screen(for: window.frame)
        let isOnDifferentScreen = targetScreen != nil && !WindowScreenLocator.isSameScreen(currentScreen, targetScreen)
        if !window.isVisible || isOnDifferentScreen {
            position(window: window, anchor: anchor, targetScreen: targetScreen)
        }
        installEventMonitor()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        if !isWindowVisible {
            isWindowVisible = true
            onWindowVisibilityChanged?(true)
        }
    }

    private func makeWindow() -> NSWindow {
        let view = OnboardingView(
            model: model,
            flow: flow,
            onDone: { [weak self] in
                self?.onComplete()
                self?.window?.close()
            },
            onTrySnip: { [weak self] in
                guard let self else { return }
                self.onComplete()
                self.window?.orderOut(nil)
                self.model.stopPolling(for: self)
                self.removeEventMonitor()
                if self.isWindowVisible {
                    self.isWindowVisible = false
                    self.onWindowVisibilityChanged?(false)
                }
                self.onTrySnip()
            },
            onRelaunch: { [weak self] in
                self?.onRelaunch()
            },
            onPermissionReset: { [weak self] succeeded in
                self?.onPermissionReset(succeeded)
            }
        )
        let hosting = NSHostingController(rootView: view)
        hosting.safeAreaRegions = []
        let window = DismissibleWindow(contentViewController: hosting)
        window.title = "CCX"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(Self.windowSize)
        return window
    }

    private static func targetScreen(for anchor: OnboardingAnchor) -> NSScreen? {
        switch anchor {
        case .belowMenuBar(let anchorRect):
            WindowScreenLocator.screen(for: anchorRect)
        case .centeredOnWindow(let parentFrame):
            WindowScreenLocator.screen(for: parentFrame)
        case .centeredOnActiveScreen:
            WindowScreenLocator.activeCursorScreen()
        }
    }

    private func position(window: NSWindow, anchor: OnboardingAnchor, targetScreen: NSScreen?) {
        let size = window.frame.size
        let screen = targetScreen ?? Self.targetScreen(for: anchor)

        var origin: NSPoint
        switch anchor {
        case .belowMenuBar(let anchorRect):
            origin = NSPoint(
                x: (anchorRect.midX - size.width / 2).rounded(),
                y: (anchorRect.minY - 6 - size.height).rounded()
            )
        case .centeredOnWindow(let parentFrame):
            origin = NSPoint(
                x: (parentFrame.midX - size.width / 2).rounded(),
                y: (parentFrame.midY - size.height / 2).rounded()
            )
        case .centeredOnActiveScreen:
            guard let visibleFrame = screen?.visibleFrame else {
                window.center()
                return
            }
            origin = NSPoint(
                x: (visibleFrame.midX - size.width / 2).rounded(),
                y: (visibleFrame.midY - size.height / 2).rounded()
            )
        }

        if let visibleFrame = screen?.visibleFrame {
            origin = WindowScreenLocator.clampOrigin(origin, windowSize: size, to: visibleFrame)
        }

        window.setFrame(NSRect(origin: origin, size: size), display: window.isVisible)
    }

    func windowWillClose(_ notification: Notification) {
        if flow.step == .ready || model.status.screenRecording {
            onComplete()
        }
        model.stopPolling(for: self)
        removeEventMonitor()
        if isWindowVisible {
            isWindowVisible = false
            onWindowVisibilityChanged?(false)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        withAnimation(OnboardingFlowState.springAnimation) {
            resetSwipeTracking()
        }
    }

    // MARK: - Swipe & Keyboard Navigation

    private func matchesWindow(windowNumber: Int, mouseLocation: NSPoint) -> Bool {
        guard let window, window.isVisible else { return false }
        return windowNumber == window.windowNumber || (windowNumber == 0 && window.frame.contains(mouseLocation))
    }

    private func installEventMonitor() {
        removeEventMonitor()
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .swipe, .keyDown]) { [weak self] event in
            let windowNumber = event.windowNumber
            let mouseLocation = NSEvent.mouseLocation

            switch event.type {
            case .scrollWheel:
                let phase = event.phase
                let momentumPhase = event.momentumPhase
                let precise = event.hasPreciseScrollingDeltas
                let scrollDeltaX = event.scrollingDeltaX
                let scrollDeltaY = event.scrollingDeltaY
                let timestamp = event.timestamp
                let consumed = MainActor.assumeIsolated {
                    guard let self, self.matchesWindow(windowNumber: windowNumber, mouseLocation: mouseLocation) else {
                        return false
                    }
                    return self.handleScrollWheel(
                        phase: phase,
                        momentumPhase: momentumPhase,
                        hasPreciseDeltas: precise,
                        deltaX: scrollDeltaX,
                        deltaY: scrollDeltaY,
                        timestamp: timestamp
                    )
                }
                return consumed ? nil : event

            case .swipe:
                let swipeDeltaX = event.deltaX
                let consumed = MainActor.assumeIsolated {
                    guard let self, self.matchesWindow(windowNumber: windowNumber, mouseLocation: mouseLocation) else {
                        return false
                    }
                    return self.handleSwipeGesture(deltaX: swipeDeltaX)
                }
                return consumed ? nil : event

            case .keyDown:
                let keyCode = event.keyCode
                let modifiers = event.modifierFlags
                    .intersection(.deviceIndependentFlagsMask)
                    .subtracting([.capsLock, .numericPad, .function])
                let consumed = MainActor.assumeIsolated {
                    guard let self, self.matchesWindow(windowNumber: windowNumber, mouseLocation: mouseLocation) else {
                        return false
                    }
                    guard modifiers.intersection([.command, .option, .control]).isEmpty else { return false }
                    if keyCode == 123 {
                        withAnimation(OnboardingFlowState.springAnimation) { self.flow.goPrevious() }
                        return true
                    }
                    if keyCode == 124 {
                        withAnimation(OnboardingFlowState.springAnimation) { self.flow.goNext() }
                        return true
                    }
                    return false
                }
                return consumed ? nil : event

            default:
                return event
            }
        }
        let boxedMonitor = monitor.map(UncheckedSendableBox.init)
        eventMonitorLock.withLock { $0 = boxedMonitor }
    }

    private func removeEventMonitor() {
        let monitor = eventMonitorLock.withLock { box -> UncheckedSendableBox<Any>? in
            let current = box
            box = nil
            return current
        }
        if let monitor {
            NSEvent.removeMonitor(monitor.value)
        }
        resetSwipeTracking()
    }

    private func resetSwipeTracking() {
        accumulatedScrollX = 0
        accumulatedScrollY = 0
        lastHorizontalDelta = 0
        activeAxis = nil
        if flow.swipeOffset != 0 { flow.swipeOffset = 0 }
    }

    private func handleSwipeGesture(deltaX: CGFloat) -> Bool {
        if deltaX < 0 {
            withAnimation(OnboardingFlowState.springAnimation) { flow.goNext() }
            return true
        }
        if deltaX > 0 {
            withAnimation(OnboardingFlowState.springAnimation) { flow.goPrevious() }
            return true
        }
        return false
    }

    private func handleScrollWheel(
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        hasPreciseDeltas: Bool,
        deltaX: CGFloat,
        deltaY: CGFloat,
        timestamp: TimeInterval
    ) -> Bool {
        guard momentumPhase.isEmpty else { return false }

        if hasPreciseDeltas && !phase.isEmpty {
            if phase.contains(.mayBegin) || phase.contains(.began) {
                accumulatedScrollX = 0
                accumulatedScrollY = 0
                lastHorizontalDelta = 0
                activeAxis = nil
            }

            if phase.contains(.began) || phase.contains(.changed) {
                accumulatedScrollX += deltaX
                accumulatedScrollY += deltaY
                if deltaX != 0 {
                    lastHorizontalDelta = deltaX
                }

                if activeAxis == nil, abs(accumulatedScrollX) + abs(accumulatedScrollY) >= 2.5 {
                    activeAxis = abs(accumulatedScrollX) >= abs(accumulatedScrollY) ? .horizontal : .vertical
                }

                if activeAxis == .horizontal {
                    let atStartBoundary = flow.step == .welcome && accumulatedScrollX > 0
                    let atEndBoundary = flow.step == .ready && accumulatedScrollX < 0
                    if atStartBoundary || atEndBoundary {
                        flow.swipeOffset = min(max(accumulatedScrollX * 0.25, -48), 48)
                    } else {
                        let limit = Self.windowSize.width * 0.85
                        flow.swipeOffset = min(max(accumulatedScrollX, -limit), limit)
                    }
                    return true
                }
                return false
            }

            if phase.contains(.ended) || phase.contains(.cancelled) {
                let wasHorizontal = activeAxis == .horizontal
                let totalX = accumulatedScrollX + deltaX
                let velocityX = deltaX != 0 ? deltaX : lastHorizontalDelta
                accumulatedScrollX = 0
                accumulatedScrollY = 0
                lastHorizontalDelta = 0
                activeAxis = nil

                guard wasHorizontal else { return false }
                withAnimation(OnboardingFlowState.springAnimation) {
                    if phase.contains(.ended) {
                        if totalX <= -28 || (totalX <= -12 && velocityX <= -4) {
                            flow.goNext()
                        } else if totalX >= 28 || (totalX >= 12 && velocityX >= 4) {
                            flow.goPrevious()
                        }
                    }
                    flow.swipeOffset = 0
                }
                return true
            }
            return false
        }

        // Discrete horizontal mouse wheel / Magic Mouse flick without gesture phases.
        guard abs(deltaX) > abs(deltaY), abs(deltaX) >= 2 else { return false }
        guard timestamp - lastDiscreteSwipeTime >= 0.28 else { return true }
        lastDiscreteSwipeTime = timestamp
        withAnimation(OnboardingFlowState.springAnimation) {
            if deltaX < 0 {
                flow.goNext()
            } else {
                flow.goPrevious()
            }
        }
        return true
    }
}
