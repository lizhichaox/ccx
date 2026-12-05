import AppKit
import CCXCore
import CCXPin
import CCXRecord
import Combine
import SwiftUI

/// Commands issued from the status bar popover.
@MainActor
protocol MenuBarControllerDelegate: AnyObject {
    func menuBarRequestedSnip()
    func menuBarRequestedRecord()
    func menuBarRequestedOpenRecordingsFolder()
    func menuBarRequestedStopRecording()
    func menuBarRequestedTogglePauseRecording()
    func menuBarRequestedDiscardRecording()
    func menuBarRequestedPinFromClipboard()
    func menuBarRequestedClearClipboard()
    func menuBarRequestedPinHistoryEntry(_ entry: SnipHistoryEntry)
    func menuBarRequestedCopyHistoryEntry(_ entry: SnipHistoryEntry)
    func menuBarRequestedSaveHistoryEntry(_ entry: SnipHistoryEntry)
    func menuBarRequestedOCRHistoryEntry(_ entry: SnipHistoryEntry)
    func menuBarRequestedClearHistory()
    func menuBarRequestedToggleAllPins()
    func menuBarRequestedUnlockClickThrough()
    func menuBarRequestedCloseAllPins()
    func menuBarRequestedReopenClosedPin()
    func menuBarRequestedPermissionsGuide()
    func menuBarRequestedSettings()
}

private struct SendableMenuBarTeardown: @unchecked Sendable {
    let monitors: [Any]
    let observers: [NSObjectProtocol]
}

/// Non-activating borderless floating panel hosting the menu bar popover.
private final class MenuBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 316, height: 220),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        hidesOnDeactivate = false
        level = .popUpMenu
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }
}

/// Owns the `NSStatusItem` and presents a Liquid Glass popover panel anchored
/// directly beneath the menu bar icon.
@MainActor
final class MenuBarController: NSObject, NSWindowDelegate {
    weak var delegate: MenuBarControllerDelegate?
    var onPanelVisibilityChanged: ((Bool) -> Void)?

    var isPanelVisible: Bool {
        panel?.isVisible == true
    }

    private struct StatusButtonRenderKey: Equatable {
        let isCountingDown: Bool
        let isPaused: Bool
        let formattedElapsed: String
        let format: RecordingFormat
    }

    private enum RecordingButtonMode: Equatable {
        case countdown
        case recording
        case paused
    }

    private static let statusTimerFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
    private static let countdownStatusIcon: NSImage? = makeRecordingStatusIcon(
        symbolName: "timer",
        tintColor: .systemOrange,
        accessibilityDescription: CCXL10n.text("Starting Recording", zh: "录制倒计时")
    )
    private static let recordingStatusIcon: NSImage? = makeRecordingStatusIcon(
        symbolName: "record.circle.fill",
        tintColor: .systemRed,
        accessibilityDescription: CCXL10n.text("Recording", zh: "录制中")
    )
    private static let pausedStatusIcon: NSImage? = makeRecordingStatusIcon(
        symbolName: "pause.circle.fill",
        tintColor: .systemOrange,
        accessibilityDescription: CCXL10n.text("Paused", zh: "已暂停")
    )

    private static func makeRecordingStatusIcon(
        symbolName: String,
        tintColor: NSColor,
        accessibilityDescription: String
    ) -> NSImage? {
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tintColor]))
        let image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: accessibilityDescription
        )?
            .withSymbolConfiguration(symbolConfig)
        image?.isTemplate = false
        return image
    }

    private struct UpdatePopoverLayoutKey: Equatable {
        let showBanner: Bool
        let hasBadge: Bool
        let phaseTag: Int
    }

    private let statusItem: NSStatusItem
    private let pinManager: PinManager
    private let clipboardStore: ClipboardStore
    private let updateManager: AppUpdateManager
    private let model = MenuBarPanelModel()
    private var updateCancellables = Set<AnyCancellable>()
    private var lastUpdateLayoutKey: UpdatePopoverLayoutKey?
    private var recordingStatus: RecordingMenuBarStatus?
    private var lastStatusButtonKey: StatusButtonRenderKey?
    private var isShowingRecordingButton = false
    private var lastRecordingMode: RecordingButtonMode?
    private var brandButtonImage: NSImage?
    private var snipHotKeyCombo: HotKeyCombo = .defaultSnip
    private var isSnipHotKeyRegistered = true
    private var isTrackingContextMenu = false
    private var pendingLayoutPass = false

    private var panel: MenuBarPanel?
    private var hostingView: NSHostingView<MenuBarPopoverView>?
    private var pendingPopoverActionAnchor: NSRect?

    nonisolated(unsafe) private var globalMouseMonitor: Any?
    nonisolated(unsafe) private var localMouseMonitor: Any?
    nonisolated(unsafe) private var localKeyMonitor: Any?
    nonisolated(unsafe) private var menuBeginObserver: NSObjectProtocol?
    nonisolated(unsafe) private var menuEndObserver: NSObjectProtocol?

    init(
        pinManager: PinManager,
        clipboardStore: ClipboardStore,
        updateManager: AppUpdateManager
    ) {
        self.pinManager = pinManager
        self.clipboardStore = clipboardStore
        self.updateManager = updateManager
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        if let button = statusItem.button {
            if let brandImage = NSImage(named: "MenuBarIcon") ?? NSImage(named: "BrandIcon") {
                brandImage.size = NSSize(width: 18, height: 18)
                brandImage.isTemplate = false
                brandImage.accessibilityDescription = "CCX"
                button.image = brandImage
            } else {
                let fallback = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "CCX")
                    ?? NSImage(systemSymbolName: "viewfinder", accessibilityDescription: "CCX")
                fallback?.isTemplate = true
                button.image = fallback
            }
            brandButtonImage = button.image
            button.target = self
            button.action = #selector(handleStatusItemClick)
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }

        updateStatusTooltip()
        observeUpdateState()
    }

    private func observeUpdateState() {
        lastUpdateLayoutKey = currentUpdateLayoutKey()
        let handleChange: @MainActor () -> Void = { [weak self] in
            guard let self, self.panel?.isVisible == true else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.panel?.isVisible == true else { return }
                let nextKey = self.currentUpdateLayoutKey()
                guard nextKey != self.lastUpdateLayoutKey else { return }
                self.lastUpdateLayoutKey = nextKey
                self.refresh()
            }
        }
        updateManager.$state
            .sink { _ in handleChange() }
            .store(in: &updateCancellables)
        updateManager.$dismissedBannerVersion
            .sink { _ in handleChange() }
            .store(in: &updateCancellables)
    }

    private func currentUpdateLayoutKey() -> UpdatePopoverLayoutKey {
        let phaseTag: Int
        switch updateManager.state {
        case .idle, .checking, .upToDate:
            phaseTag = 0
        case .available:
            phaseTag = 1
        case .downloading:
            phaseTag = 2
        case .verifying:
            phaseTag = 3
        case .readyToInstall:
            phaseTag = 6
        case .installing:
            phaseTag = 4
        case .failed(_, let release):
            phaseTag = release != nil ? 5 : 0
        }
        return UpdatePopoverLayoutKey(
            showBanner: updateManager.shouldShowPopoverBanner,
            hasBadge: updateManager.availableRelease != nil && !updateManager.shouldShowPopoverBanner,
            phaseTag: phaseTag
        )
    }

    func updateRecordingStatus(_ status: RecordingMenuBarStatus?) {
        let previous = recordingStatus
        recordingStatus = status
        let nextKey = status.map {
            StatusButtonRenderKey(
                isCountingDown: $0.isCountingDown,
                isPaused: $0.isPaused,
                formattedElapsed: $0.formattedElapsed,
                format: $0.format
            )
        }
        guard nextKey != lastStatusButtonKey else { return }
        lastStatusButtonKey = nextKey
        updateStatusButtonAppearance()
        updateStatusTooltip()
        guard panel?.isVisible == true else { return }

        let isElapsedTickOnly = previous != nil
            && status != nil
            && previous?.isCountingDown == status?.isCountingDown
            && previous?.isPaused == status?.isPaused
            && previous?.format == status?.format
        if isElapsedTickOnly {
            model.updateRecordingStatusOnly(status)
        } else {
            refresh()
        }
    }

    func updateSnipHotKey(combo: HotKeyCombo, isRegistered: Bool) {
        guard snipHotKeyCombo != combo || isSnipHotKeyRegistered != isRegistered else { return }
        snipHotKeyCombo = combo
        isSnipHotKeyRegistered = isRegistered
        updateStatusTooltip()
        if panel?.isVisible == true {
            refresh()
        }
    }

    /// Syncs or drops cached recent snip entries immediately even while the popover is hidden
    /// so cleared or evicted screenshots do not stay retained in memory.
    func handleHistoryChanged() {
        model.syncRecentSnipsOnly(clipboardStore: clipboardStore)
        if panel?.isVisible == true {
            refresh()
        }
    }

    deinit {
        let teardown = SendableMenuBarTeardown(
            monitors: [globalMouseMonitor, localMouseMonitor, localKeyMonitor].compactMap { $0 },
            observers: [menuBeginObserver, menuEndObserver].compactMap { $0 }
        )
        let cleanup: @Sendable () -> Void = {
            for monitor in teardown.monitors {
                NSEvent.removeMonitor(monitor)
            }
            for observer in teardown.observers {
                NotificationCenter.default.removeObserver(observer)
            }
        }
        if Thread.isMainThread {
            cleanup()
        } else {
            DispatchQueue.main.async(execute: cleanup)
        }
    }

    /// Screen-coordinate frame of the menu bar status item button.
    var statusButtonScreenFrame: NSRect? {
        statusItem.button?.window?.frame
    }

    /// Reliable display-consistent anchor frame for auxiliary windows (Settings / Setup Guide)
    /// launched from the menu bar popover or app reopen. Prefers `statusButtonScreenFrame` when
    /// it lives on the same display as the visible popover (or mouse cursor), falling back to the
    /// visible popover's top anchor if the status bar button frame is stale on another display.
    var popoverAnchorScreenFrame: NSRect? {
        if let pendingPopoverActionAnchor {
            return pendingPopoverActionAnchor
        }
        return resolvePopoverAnchorScreenFrame()
    }

    private var validStatusButtonScreenFrame: NSRect? {
        guard let frame = statusButtonScreenFrame,
              !frame.isNull,
              frame.width > 0,
              frame.height > 0,
              frame.origin.x.isFinite,
              frame.origin.y.isFinite,
              NSScreen.screens.contains(where: { screen in
                  let overlap = screen.frame.intersection(frame)
                  return !overlap.isNull && !overlap.isEmpty && overlap.width > 0 && overlap.height > 0
              })
        else {
            return nil
        }
        return frame
    }

    private func resolvePopoverAnchorScreenFrame() -> NSRect? {
        if let panel, panel.isVisible {
            let panelScreen = WindowScreenLocator.screen(for: panel.frame) ?? panel.screen
            if let buttonFrame = validStatusButtonScreenFrame,
               let buttonScreen = WindowScreenLocator.screen(for: buttonFrame),
               WindowScreenLocator.isSameScreen(buttonScreen, panelScreen) {
                return buttonFrame
            }
            return Self.panelTopAnchorFrame(for: panel.frame, on: panelScreen)
        }

        let cursorScreen = WindowScreenLocator.activeCursorScreen()
        if let buttonFrame = validStatusButtonScreenFrame,
           let buttonScreen = WindowScreenLocator.screen(for: buttonFrame),
           WindowScreenLocator.isSameScreen(buttonScreen, cursorScreen) {
            return buttonFrame
        }
        return nil
    }

    private static func panelTopAnchorFrame(for panelFrame: NSRect, on screen: NSScreen?) -> NSRect {
        let desiredY = panelFrame.maxY + 6
        let clampedY: CGFloat
        if let screenFrame = screen?.frame {
            let minY = screenFrame.minY
            let maxY = max(minY, screenFrame.maxY - 2)
            clampedY = min(max(desiredY, minY), maxY)
        } else {
            clampedY = desiredY
        }
        return NSRect(x: panelFrame.origin.x, y: clampedY, width: panelFrame.width, height: 1)
    }

    private func invokePopoverAction(_ action: () -> Void) {
        pendingPopoverActionAnchor = resolvePopoverAnchorScreenFrame()
        defer { pendingPopoverActionAnchor = nil }
        hidePanel()
        action()
    }

    /// Opens the popover when the status bar icon is currently visible on a display.
    /// Returns `false` if the icon is hidden/clipped (for example behind a MacBook notch),
    /// so callers can fall back to presenting Settings instead.
    @discardableResult
    func openPanelIfStatusButtonVisible() -> Bool {
        guard validStatusButtonScreenFrame != nil else {
            return false
        }
        if panel?.isVisible != true {
            showPanel()
        } else {
            panel?.makeKeyAndOrderFront(nil)
            refresh()
        }
        return true
    }

    /// Refreshes popover data and updates the panel geometry if visible.
    func refresh() {
        updateStatusTooltip()
        guard let panel, panel.isVisible else { return }
        syncModel()
        layoutAndPosition(panel: panel)
        guard !pendingLayoutPass else { return }
        pendingLayoutPass = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingLayoutPass = false
            guard let panel = self.panel, panel.isVisible else { return }
            self.layoutAndPosition(panel: panel)
        }
    }

    // MARK: - Panel lifecycle

    @objc private func handleStatusItemClick() {
        togglePanel()
    }

    @objc private func togglePanel() {
        if let panel, panel.isVisible {
            hidePanel()
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        lastUpdateLayoutKey = currentUpdateLayoutKey()
        syncModel()
        let panel = ensurePanel()
        let wasVisible = panel.isVisible
        layoutAndPosition(panel: panel)
        installEventMonitors()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !wasVisible && !reduceMotion {
            panel.alphaValue = 0
        } else {
            panel.alphaValue = 1
        }
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        if !wasVisible && !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.10
                panel.animator().alphaValue = 1
            }
        }
        if !wasVisible {
            onPanelVisibilityChanged?(true)
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let panel = self.panel, panel.isVisible {
                self.statusItem.button?.highlight(true)
                self.layoutAndPosition(panel: panel)
            }
        }
    }

    func hidePanel() {
        let wasVisible = isPanelVisible
        removeEventMonitors()
        statusItem.button?.highlight(false)
        panel?.orderOut(nil)
        if wasVisible {
            onPanelVisibilityChanged?(false)
        }
    }

    private func ensurePanel() -> MenuBarPanel {
        if let panel { return panel }

        let panel = MenuBarPanel()
        panel.delegate = self

        let rootView = MenuBarPopoverView(
            model: model,
            updateManager: updateManager,
            actions: MenuBarPopoverActions(
                onSnip: { [weak self] in
                    self?.hidePanel()
                    self?.delegate?.menuBarRequestedSnip()
                },
                onRecord: { [weak self] in
                    self?.hidePanel()
                    self?.delegate?.menuBarRequestedRecord()
                },
                onOpenRecordingsFolder: { [weak self] in
                    self?.hidePanel()
                    self?.delegate?.menuBarRequestedOpenRecordingsFolder()
                },
                onStopRecording: { [weak self] in
                    self?.hidePanel()
                    self?.delegate?.menuBarRequestedStopRecording()
                },
                onTogglePauseRecording: { [weak self] in
                    self?.delegate?.menuBarRequestedTogglePauseRecording()
                },
                onDiscardRecording: { [weak self] in
                    self?.hidePanel()
                    self?.delegate?.menuBarRequestedDiscardRecording()
                },
                onPastePin: { [weak self] in
                    self?.delegate?.menuBarRequestedPinFromClipboard()
                },
                onClearClipboard: { [weak self] in
                    self?.delegate?.menuBarRequestedClearClipboard()
                },
                onPinHistory: { [weak self] entry in
                    self?.hidePanel()
                    self?.delegate?.menuBarRequestedPinHistoryEntry(entry)
                },
                onCopyHistory: { [weak self] entry in
                    self?.hidePanel()
                    self?.delegate?.menuBarRequestedCopyHistoryEntry(entry)
                },
                onSaveHistory: { [weak self] entry in
                    self?.hidePanel()
                    self?.delegate?.menuBarRequestedSaveHistoryEntry(entry)
                },
                onOCRHistory: { [weak self] entry in
                    self?.hidePanel()
                    self?.delegate?.menuBarRequestedOCRHistoryEntry(entry)
                },
                onClearHistory: { [weak self] in
                    self?.delegate?.menuBarRequestedClearHistory()
                },
                onToggleAllPins: { [weak self] in
                    self?.hidePanel()
                    self?.delegate?.menuBarRequestedToggleAllPins()
                },
                onUnlockClickThrough: { [weak self] in
                    self?.hidePanel()
                    self?.delegate?.menuBarRequestedUnlockClickThrough()
                },
                onCloseAllPins: { [weak self] in
                    self?.hidePanel()
                    self?.delegate?.menuBarRequestedCloseAllPins()
                },
                onReopenClosedPin: { [weak self] in
                    self?.hidePanel()
                    self?.delegate?.menuBarRequestedReopenClosedPin()
                },
                onOpenPermissions: { [weak self] in
                    self?.invokePopoverAction {
                        self?.delegate?.menuBarRequestedPermissionsGuide()
                    }
                },
                onOpenSettings: { [weak self] in
                    self?.invokePopoverAction {
                        self?.delegate?.menuBarRequestedSettings()
                    }
                },
                onQuit: { [weak self] in
                    self?.hidePanel()
                    NSApp.terminate(nil)
                }
            )
        )

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.safeAreaRegions = []
        hostingView.sizingOptions = [.intrinsicContentSize]
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        // Clip the hosting layer to the popover's continuous rounded silhouette so
        // Liquid Glass backdrop layers cannot leak alpha into the square window
        // corners and produce rectangular WindowServer shadow edges.
        hostingView.layer?.cornerRadius = MenuBarPopoverView.cornerRadius
        hostingView.layer?.cornerCurve = .continuous
        hostingView.layer?.masksToBounds = true

        panel.contentView = hostingView
        self.panel = panel
        self.hostingView = hostingView
        return panel
    }

    private func layoutAndPosition(panel: MenuBarPanel) {
        guard let hostingView,
              let button = statusItem.button,
              let buttonWindow = button.window
        else { return }

        hostingView.layoutSubtreeIfNeeded()
        let size = hostingView.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        let buttonFrame = buttonWindow.frame

        var originX = buttonFrame.midX - size.width / 2
        var originY = buttonFrame.minY - 6 - size.height

        if let visibleFrame = (WindowScreenLocator.screen(for: buttonFrame) ?? buttonWindow.screen)?.visibleFrame {
            let origin = WindowScreenLocator.clampOrigin(
                NSPoint(x: originX, y: originY),
                windowSize: size,
                to: visibleFrame
            )
            originX = origin.x
            originY = origin.y
        }

        let targetFrame = NSRect(x: originX, y: originY, width: size.width, height: size.height)
        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: true)
            panel.invalidateShadow()
        }
    }

    private func syncModel() {
        model.sync(
            pinManager: pinManager,
            clipboardStore: clipboardStore,
            recordingStatus: recordingStatus,
            snipShortcut: snipHotKeyCombo.displayString,
            isSnipHotKeyRegistered: isSnipHotKeyRegistered
        )
        updateStatusTooltip()
    }

    private func updateStatusTooltip() {
        let nextTooltip: String
        if let recordingStatus {
            let stateWord: String = if recordingStatus.isCountingDown {
                CCXL10n.text("Starting", zh: "即将录制")
            } else if recordingStatus.isPaused {
                CCXL10n.text("Paused", zh: "已暂停")
            } else {
                CCXL10n.text("Recording", zh: "录制中")
            }
            nextTooltip = "CCX — \(stateWord) \(recordingStatus.format.label) (\(recordingStatus.formattedElapsed))"
        } else if pinManager.hasClickThroughPins {
            nextTooltip = CCXL10n.text(
                "CCX — Click-through pin active (click to unlock)",
                zh: "CCX — 贴图穿透中（点击解除）"
            )
        } else if pinManager.arePinsHidden {
            nextTooltip = CCXL10n.text(
                "CCX — \(pinManager.pinCount) pin(s) hidden (click to show)",
                zh: "CCX — 已隐藏 \(pinManager.pinCount) 个贴图（点击显示）"
            )
        } else if !isSnipHotKeyRegistered {
            nextTooltip = CCXL10n.text(
                "CCX — Shortcut conflict (\(snipHotKeyCombo.displayString))",
                zh: "CCX — 快捷键冲突 (\(snipHotKeyCombo.displayString))"
            )
        } else {
            nextTooltip = CCXL10n.text(
                "CCX — Smart Snip (\(snipHotKeyCombo.displayString))",
                zh: "CCX — 智能截屏 (\(snipHotKeyCombo.displayString))"
            )
        }
        if statusItem.button?.toolTip != nextTooltip {
            statusItem.button?.toolTip = nextTooltip
        }
    }

    private func updateStatusButtonAppearance() {
        guard let button = statusItem.button else { return }
        guard let status = recordingStatus else {
            guard isShowingRecordingButton else { return }
            isShowingRecordingButton = false
            lastRecordingMode = nil
            statusItem.length = NSStatusItem.squareLength
            button.image = brandButtonImage
            button.imagePosition = .imageOnly
            button.title = ""
            button.contentTintColor = nil
            return
        }

        let nextMode: RecordingButtonMode = if status.isCountingDown {
            .countdown
        } else if status.isPaused {
            .paused
        } else {
            .recording
        }
        if !isShowingRecordingButton || lastRecordingMode != nextMode {
            isShowingRecordingButton = true
            lastRecordingMode = nextMode
            statusItem.length = NSStatusItem.variableLength
            switch nextMode {
            case .countdown:
                button.image = Self.countdownStatusIcon
                button.contentTintColor = .systemOrange
            case .paused:
                button.image = Self.pausedStatusIcon
                button.contentTintColor = .systemOrange
            case .recording:
                button.image = Self.recordingStatusIcon
                button.contentTintColor = .systemRed
            }
            button.imagePosition = .imageLeading
        }
        button.attributedTitle = NSAttributedString(
            string: " \(status.formattedElapsed)",
            attributes: [
                .font: Self.statusTimerFont,
                .foregroundColor: NSColor.labelColor,
            ]
        )
    }

    // MARK: - Event monitors & NSWindowDelegate

    private func installEventMonitors() {
        removeEventMonitors()

        menuBeginObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isTrackingContextMenu = true
            }
        }

        menuEndObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isTrackingContextMenu = false
            }
        }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isTrackingContextMenu, let panel = self.panel, panel.isVisible else { return }
                let mouse = NSEvent.mouseLocation
                if let buttonFrame = self.statusItem.button?.window?.frame, buttonFrame.contains(mouse) {
                    return
                }
                self.hidePanel()
            }
        }

        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            let eventWindowNumber = event.windowNumber
            MainActor.assumeIsolated {
                guard let self, !self.isTrackingContextMenu, let panel = self.panel, panel.isVisible else { return }
                if eventWindowNumber != panel.windowNumber,
                   eventWindowNumber != self.statusItem.button?.window?.windowNumber {
                    self.hidePanel()
                }
            }
            return event
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function])
            let chars = event.charactersIgnoringModifiers?.lowercased()
            let consumed = MainActor.assumeIsolated {
                guard let self, !self.isTrackingContextMenu, let panel = self.panel, panel.isVisible else { return false }

                if keyCode == 53 {
                    self.hidePanel()
                    return true
                }

                if modifiers == [.command, .shift], chars == "t", self.pinManager.canReopenClosedPin {
                    self.hidePanel()
                    self.delegate?.menuBarRequestedReopenClosedPin()
                    return true
                }

                if modifiers == .command, let chars {
                    if chars == "w" {
                        self.hidePanel()
                        return true
                    }
                    if chars == "," {
                        self.invokePopoverAction {
                            self.delegate?.menuBarRequestedSettings()
                        }
                        return true
                    }
                    if chars == "v", self.recordingStatus == nil {
                        self.delegate?.menuBarRequestedPinFromClipboard()
                        return true
                    }
                    if chars == "q" {
                        self.hidePanel()
                        NSApp.terminate(nil)
                        return true
                    }
                }
                return false
            }
            return consumed ? nil : event
        }
    }

    private func removeEventMonitors() {
        isTrackingContextMenu = false
        if let menuBeginObserver {
            NotificationCenter.default.removeObserver(menuBeginObserver)
            self.menuBeginObserver = nil
        }
        if let menuEndObserver {
            NotificationCenter.default.removeObserver(menuEndObserver)
            self.menuEndObserver = nil
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if isTrackingContextMenu {
            return
        }
        if let type = NSApp.currentEvent?.type,
           type == .leftMouseDown || type == .rightMouseDown,
           statusButtonScreenFrame?.contains(NSEvent.mouseLocation) == true {
            return
        }
        hidePanel()
    }

    func windowWillClose(_ notification: Notification) {
        removeEventMonitors()
        statusItem.button?.highlight(false)
        onPanelVisibilityChanged?(false)
    }
}
