import AppKit
import CCXCore
import Foundation
import os

/// Coordinates Delayed Snip countdown timing, persistence, and a lazy non-activating
/// floating Liquid Glass HUD that never steals focus from open menus or popups.
@MainActor
final class DelayedSnipController {
    private struct LifecycleState: Sendable {
        var activeTask: Task<Void, Never>?
        var hudPanel: UncheckedSendableBox<DelayedSnipHUDPanel>?
    }

    private let userDefaults: UserDefaults
    private let tickNanoseconds: UInt64
    private let postHideDelayNanoseconds: UInt64
    private let lifecycleLock = OSAllocatedUnfairLock(initialState: LifecycleState())
    private let teardownBag = TeardownBag()

    private var generation: UInt64 = 0
    private var hasPendingTrigger = false

    private(set) var defaultDuration: DelayedSnipDuration
    private(set) var remainingSeconds: Int?
    private(set) var pendingInitialSelection: (displayID: CGDirectDisplayID, localRect: CGRect)?
    var isCountingDown: Bool { remainingSeconds != nil }

    var onStateChanged: ((Int?) -> Void)?
    var onReadyToSnip: (() -> Void)?
    var onCancelled: (() -> Void)?

    var hudPanelForTesting: NSPanel? {
        lifecycleLock.withLock { $0.hudPanel?.value }
    }

    init(
        userDefaults: UserDefaults = .standard,
        tickNanoseconds: UInt64 = 1_000_000_000,
        postHideDelayNanoseconds: UInt64 = 50_000_000
    ) {
        self.userDefaults = userDefaults
        self.tickNanoseconds = tickNanoseconds
        self.postHideDelayNanoseconds = postHideDelayNanoseconds
        self.defaultDuration = DelayedSnipDuration.load(from: userDefaults)

        let lifecycleLock = self.lifecycleLock
        // Register panel close first and task cancellation second so LIFO teardown cancels
        // any in-flight sleep immediately before ordering out the panel on the main actor.
        teardownBag.registerMainActor {
            let panelBox = lifecycleLock.withLock { state -> UncheckedSendableBox<DelayedSnipHUDPanel>? in
                let current = state.hudPanel
                state.hudPanel = nil
                return current
            }
            panelBox?.value.hide()
            panelBox?.value.close()
        }
        teardownBag.register {
            let task = lifecycleLock.withLock { state -> Task<Void, Never>? in
                let current = state.activeTask
                state.activeTask = nil
                return current
            }
            task?.cancel()
        }
    }

    deinit {
        teardownBag.drain()
    }

    /// Updates and persists the default Delayed Snip countdown duration.
    func setDefaultDuration(_ duration: DelayedSnipDuration) {
        defaultDuration = duration
        duration.save(to: userDefaults)
    }

    /// Reloads the default duration from `UserDefaults` (e.g. after cycling via the Snip toolbar).
    @discardableResult
    func reloadDefaultDurationFromDefaults() -> DelayedSnipDuration {
        let loaded = DelayedSnipDuration.load(from: userDefaults)
        defaultDuration = loaded
        return loaded
    }

    /// Starts (or restarts) a Delayed Snip countdown.
    ///
    /// When `duration` is supplied, it is persisted as the new `defaultDuration`.
    /// When `initialSelection` is supplied (e.g. triggered from the Smart Snip toolbar),
    /// it is preserved so the recaptured session re-selects the exact same region.
    func start(
        duration: DelayedSnipDuration? = nil,
        initialSelection: (displayID: CGDirectDisplayID, localRect: CGRect)? = nil
    ) {
        let effectiveDuration: DelayedSnipDuration
        if let duration {
            setDefaultDuration(duration)
            effectiveDuration = duration
        } else {
            effectiveDuration = reloadDefaultDurationFromDefaults()
        }

        replaceActiveTask(nil)
        generation &+= 1
        let runGeneration = generation
        hasPendingTrigger = false
        pendingInitialSelection = initialSelection

        let totalSeconds = effectiveDuration.seconds
        remainingSeconds = totalSeconds

        let panel = ensureHUDPanel()
        panel.present(remainingSeconds: totalSeconds)
        onStateChanged?(totalSeconds)

        guard generation == runGeneration else { return }

        let tickDelay = tickNanoseconds
        let postHideDelay = postHideDelayNanoseconds
        let task = Task { @MainActor [weak self] in
            var reachedZero = false
            for nextRemaining in stride(from: totalSeconds - 1, through: 0, by: -1) {
                if tickDelay > 0 {
                    do {
                        try await Task.sleep(nanoseconds: tickDelay)
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled else { return }

                // Keep `self` weak across every `Task.sleep` suspension so dropping the
                // controller cancels the countdown immediately instead of extending its lifetime.
                let shouldContinue: Bool
                do {
                    guard let controller = self else { return }
                    if nextRemaining > 0 {
                        shouldContinue = controller.advanceCountdown(to: nextRemaining, generation: runGeneration)
                    } else {
                        reachedZero = controller.beginPostHideTransition(for: runGeneration)
                        shouldContinue = false
                    }
                }
                if !shouldContinue {
                    break
                }
            }

            guard reachedZero, !Task.isCancelled else { return }
            if postHideDelay > 0 {
                do {
                    try await Task.sleep(nanoseconds: postHideDelay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let controller = self else { return }
            controller.finishPendingTrigger(for: runGeneration)
        }
        replaceActiveTask(task)
    }

    /// Ends an active countdown early, hiding the HUD synchronously before invoking `onReadyToSnip`.
    func triggerNow() {
        guard isCountingDown else { return }
        replaceActiveTask(nil)
        generation &+= 1
        let triggerGeneration = generation
        guard beginPostHideTransition(for: triggerGeneration) else { return }

        let postHideDelay = postHideDelayNanoseconds
        let task = Task { @MainActor [weak self] in
            if postHideDelay > 0 {
                do {
                    try await Task.sleep(nanoseconds: postHideDelay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let controller = self else { return }
            controller.finishPendingTrigger(for: triggerGeneration)
        }
        replaceActiveTask(task)
    }

    /// Cancels any active countdown or pending post-hide snip trigger.
    func cancel(notify: Bool = true) {
        let wasCountingDown = remainingSeconds != nil
        let wasActive = wasCountingDown || hasPendingTrigger
        replaceActiveTask(nil)
        generation &+= 1
        hasPendingTrigger = false
        remainingSeconds = nil
        pendingInitialSelection = nil
        hideHUD()

        if wasCountingDown {
            onStateChanged?(nil)
        }
        if notify && wasActive {
            onCancelled?()
        }
    }

    /// Consumes and clears any preserved selection region queued for the upcoming recapture.
    func consumePendingInitialSelection() -> (displayID: CGDirectDisplayID, localRect: CGRect)? {
        defer { pendingInitialSelection = nil }
        return pendingInitialSelection
    }

    /// Re-localizes the visible countdown HUD label and cancel tooltip if a countdown is active.
    func refreshLocalization() {
        guard let remaining = remainingSeconds, let panel = hudPanel else { return }
        panel.update(remainingSeconds: remaining)
    }

    // MARK: - Internal State Helpers

    private var hudPanel: DelayedSnipHUDPanel? {
        lifecycleLock.withLock { $0.hudPanel?.value }
    }

    private func ensureHUDPanel() -> DelayedSnipHUDPanel {
        if let existing = hudPanel {
            return existing
        }
        let panel = DelayedSnipHUDPanel()
        panel.onCancel = { [weak self] in
            self?.cancel(notify: true)
        }
        let box = UncheckedSendableBox(panel)
        lifecycleLock.withLock { $0.hudPanel = box }
        return panel
    }

    private func hideHUD() {
        hudPanel?.hide()
    }

    private func replaceActiveTask(_ nextTask: Task<Void, Never>?) {
        let previous = lifecycleLock.withLock { state -> Task<Void, Never>? in
            let current = state.activeTask
            state.activeTask = nextTask
            return current
        }
        previous?.cancel()
    }

    private func advanceCountdown(to seconds: Int, generation expectedGeneration: UInt64) -> Bool {
        guard generation == expectedGeneration else { return false }
        remainingSeconds = seconds
        hudPanel?.update(remainingSeconds: seconds)
        onStateChanged?(seconds)
        return generation == expectedGeneration
    }

    private func beginPostHideTransition(for expectedGeneration: UInt64) -> Bool {
        guard generation == expectedGeneration else { return false }
        remainingSeconds = nil
        hasPendingTrigger = true
        hideHUD()
        onStateChanged?(nil)
        return generation == expectedGeneration
    }

    private func finishPendingTrigger(for expectedGeneration: UInt64) {
        guard generation == expectedGeneration else { return }
        hasPendingTrigger = false
        lifecycleLock.withLock { $0.activeTask = nil }
        onReadyToSnip?()
    }
}

// MARK: - Non-Activating Countdown HUD Panel

@MainActor
private final class DelayedSnipHUDPanel: NSPanel {
    private static let hudHeight: CGFloat = 36
    private static let leadingPadding: CGFloat = 14
    private static let iconSize: CGFloat = 16
    private static let iconToLabelSpacing: CGFloat = 8
    private static let labelToButtonSpacing: CGFloat = 10
    private static let cancelButtonSize: CGFloat = 22
    private static let trailingPadding: CGFloat = 7
    private static let surfaceTintColor = NSColor(white: 0.09, alpha: 0.82)
    private static let surfaceBorderColor = NSColor.white.withAlphaComponent(0.18)
    private static let timerIconTintColor = NSColor.systemOrange

    var onCancel: (() -> Void)?

    private let surfaceView: NSView
    private let contentContainer: NSView
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let cancelButton = DelayedSnipCancelButton()
    private var anchoredVisibleFrame: NSRect?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        container.autoresizingMask = [.width, .height]

        let hostSurface = CCXLiquidGlassSurface.makeBackgroundView(
            cornerRadius: 18,
            fallbackMaterial: .hudWindow,
            blendingMode: .behindWindow,
            fallbackBorderColor: Self.surfaceBorderColor,
            fallbackBorderWidth: 0.75,
            tintColor: Self.surfaceTintColor,
            contentView: container
        )
        hostSurface.appearance = NSAppearance(named: .darkAqua)
        hostSurface.wantsLayer = true
        hostSurface.layer?.borderWidth = 0.75
        hostSurface.layer?.borderColor = Self.surfaceBorderColor.cgColor

        self.surfaceView = hostSurface
        self.contentContainer = container

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 180, height: Self.hudHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .statusBar
        sharingType = .none
        ignoresMouseEvents = false
        isMovable = false
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        appearance = NSAppearance(named: .darkAqua)
        initialFirstResponder = nil

        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.contentTintColor = Self.timerIconTintColor

        label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingTail

        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed)

        container.addSubview(iconView)
        container.addSubview(label)
        container.addSubview(cancelButton)
        contentView = hostSurface
    }

    func present(remainingSeconds: Int) {
        let message = applyContent(remainingSeconds: remainingSeconds, useActiveCursorScreen: true)
        alphaValue = 1
        orderFrontRegardless()

        if let app = NSApp {
            NSAccessibility.post(
                element: app,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: message,
                    .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                ]
            )
        }
    }

    func update(remainingSeconds: Int) {
        _ = applyContent(remainingSeconds: remainingSeconds, useActiveCursorScreen: false)
    }

    func hide() {
        cancelButton.resetHover()
        anchoredVisibleFrame = nil
        orderOut(nil)
    }

    @objc private func cancelPressed() {
        onCancel?()
    }

    @discardableResult
    private func applyContent(remainingSeconds: Int, useActiveCursorScreen: Bool) -> String {
        let message = Self.countdownText(for: remainingSeconds)
        label.stringValue = message
        label.sizeToFit()
        cancelButton.updateLocalization()

        let visible: NSRect
        if useActiveCursorScreen {
            let activeVisible = WindowScreenLocator.activeCursorScreen()?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            anchoredVisibleFrame = activeVisible
            visible = activeVisible
        } else {
            visible = anchoredVisibleFrame
                ?? screen?.visibleFrame
                ?? WindowScreenLocator.activeCursorScreen()?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        }

        let height = Self.hudHeight
        let fixedChromeWidth = Self.leadingPadding
            + Self.iconSize
            + Self.iconToLabelSpacing
            + Self.labelToButtonSpacing
            + Self.cancelButtonSize
            + Self.trailingPadding
        let maxLabelWidth = max(100, min(420, visible.width - fixedChromeWidth - 32))
        let labelWidth = min(ceil(label.frame.width), maxLabelWidth)
        let labelHeight = ceil(label.frame.height)
        let width = fixedChromeWidth + labelWidth

        iconView.frame = NSRect(
            x: Self.leadingPadding,
            y: (height - Self.iconSize) / 2,
            width: Self.iconSize,
            height: Self.iconSize
        )
        label.frame = NSRect(
            x: Self.leadingPadding + Self.iconSize + Self.iconToLabelSpacing,
            y: ((height - labelHeight) / 2).rounded(),
            width: labelWidth,
            height: labelHeight
        )
        cancelButton.frame = NSRect(
            x: width - Self.trailingPadding - Self.cancelButtonSize,
            y: (height - Self.cancelButtonSize) / 2,
            width: Self.cancelButtonSize,
            height: Self.cancelButtonSize
        )
        cancelButton.layer?.cornerRadius = Self.cancelButtonSize / 2

        CCXLiquidGlassSurface.updateCornerRadius(height / 2, on: surfaceView)
        if contentContainer.translatesAutoresizingMaskIntoConstraints {
            contentContainer.frame = NSRect(x: 0, y: 0, width: width, height: height)
        }

        let minX = visible.minX + 16
        let maxX = max(minX, visible.maxX - width - 16)
        let minY = visible.minY + 16
        let maxY = max(minY, visible.maxY - height - 16)
        let desiredY = (visible.minY + visible.height * 0.18).rounded()
        let origin = NSPoint(
            x: min(max((visible.midX - width / 2).rounded(), minX), maxX),
            y: min(max(desiredY, minY), maxY)
        )
        setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        invalidateShadow()
        return message
    }

    private static func countdownText(for seconds: Int) -> String {
        CCXL10n.text("Snip in \(seconds)s", zh: "\(seconds) 秒后截屏")
    }
}

@MainActor
private final class DelayedSnipCancelButton: NSButton {
    private var isHovering = false {
        didSet {
            guard oldValue != isHovering else { return }
            updateAppearance()
        }
    }
    private var hoverArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none
        refusesFirstResponder = true
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        wantsLayer = true
        layer?.cornerCurve = .continuous
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .bold)
        image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        setAccessibilityRole(.button)
        updateLocalization()
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        layer?.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    func updateLocalization() {
        let title = CCXL10n.text("Cancel Delayed Snip", zh: "取消延迟截屏")
        toolTip = title
        setAccessibilityLabel(title)
    }

    func resetHover() {
        isHovering = false
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            if let hoverArea {
                removeTrackingArea(hoverArea)
                self.hoverArea = nil
            }
            isHovering = false
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
            self.hoverArea = nil
        }
        guard window != nil else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    private func updateAppearance() {
        contentTintColor = isHovering ? .white : NSColor.white.withAlphaComponent(0.84)
        let fillAlpha: CGFloat = isHovering ? 0.26 : 0.14
        layer?.backgroundColor = NSColor.white.withAlphaComponent(fillAlpha).cgColor
    }
}
