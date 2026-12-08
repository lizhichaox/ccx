import AppKit
import CCXCore
import os

/// Lightweight, non-activating floating pill that briefly confirms an action
/// (for example "Copied #FF3B30" or "Saved PNG") and fades out smoothly.
@MainActor
final class ToastHUD {
    private static let fadeInDuration: TimeInterval = 0.14
    private static let shortHoldDuration: TimeInterval = 1.15
    private static let mediumHoldDuration: TimeInterval = 1.75
    private static let extendedHoldDuration: TimeInterval = 2.30
    private static let fadeOutDuration: TimeInterval = 0.24

    private static let surfaceTintColor = NSColor(white: 0.09, alpha: 0.82)
    private static let surfaceBorderColor = NSColor.white.withAlphaComponent(0.18)

    private let panel: NSPanel
    private let surfaceView: NSView
    private let contentContainer: NSView
    private let iconView = NSImageView()
    private let progressIndicator = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")
    private let hideTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private let teardownBag = TeardownBag()
    private var isShowingProgress = false

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 36),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.sharingType = .none
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.appearance = NSAppearance(named: .darkAqua)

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
        hostSurface.wantsLayer = true
        hostSurface.layer?.borderWidth = 0.75
        hostSurface.layer?.borderColor = Self.surfaceBorderColor.cgColor

        self.surfaceView = hostSurface
        self.contentContainer = container

        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.contentTintColor = .white

        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isIndeterminate = true
        progressIndicator.isDisplayedWhenStopped = false
        progressIndicator.isHidden = true

        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingTail

        container.addSubview(iconView)
        container.addSubview(progressIndicator)
        container.addSubview(label)
        panel.contentView = hostSurface

        let hideTaskLock = self.hideTaskLock
        teardownBag.register {
            hideTaskLock.withLock { task -> Task<Void, Never>? in
                let current = task
                task = nil
                return current
            }?.cancel()
        }
    }

    private func replaceHideTask(_ nextTask: Task<Void, Never>?) {
        let previous = hideTaskLock.withLock { task -> Task<Void, Never>? in
            let current = task
            task = nextTask
            return current
        }
        previous?.cancel()
    }

    func hide() {
        replaceHideTask(nil)
        isShowingProgress = false
        progressIndicator.stopAnimation(nil)
        progressIndicator.isHidden = true
        panel.orderOut(nil)
        panel.alphaValue = 0
    }

    /// Displays a persistent, non-auto-dismissing progress toast with a spinning indicator
    /// until replaced by `show(_:symbolName:)` or dismissed via `hide()`.
    func showProgress(_ message: String) {
        replaceHideTask(nil)
        isShowingProgress = true
        iconView.isHidden = true
        progressIndicator.isHidden = false
        progressIndicator.startAnimation(nil)
        present(message: message, isWarning: false)
    }

    func show(_ message: String, symbolName: String = "checkmark.circle.fill") {
        replaceHideTask(nil)
        isShowingProgress = false
        progressIndicator.stopAnimation(nil)
        progressIndicator.isHidden = true
        iconView.isHidden = false
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        iconView.contentTintColor = Self.symbolTintColor(for: symbolName)

        let isWarning = Self.isWarningSymbol(symbolName)
        present(message: message, isWarning: isWarning)

        let holdDuration = Self.holdDuration(for: message, isWarning: isWarning)
        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.fadeInDuration + holdDuration))
            guard !Task.isCancelled, let self else { return }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                self.panel.alphaValue = 0
            } else {
                await NSAnimationContext.runAnimationGroup { context in
                    context.duration = Self.fadeOutDuration
                    self.panel.animator().alphaValue = 0
                }
            }
            guard !Task.isCancelled else { return }
            self.panel.orderOut(nil)
        }
        replaceHideTask(task)
    }

    private func present(message: String, isWarning: Bool) {
        label.stringValue = message
        label.sizeToFit()

        let screen = WindowScreenLocator.activeCursorScreen()
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let height: CGFloat = 36
        let horizontalPadding: CGFloat = 15
        let iconSize: CGFloat = 16
        let spacing: CGFloat = 8
        let maxLabelWidth = max(120, min(560, visible.width - horizontalPadding * 2 - iconSize - spacing - 32))
        let labelWidth = min(ceil(label.frame.width), maxLabelWidth)
        let width = horizontalPadding * 2 + iconSize + spacing + labelWidth

        let leadingRect = NSRect(x: horizontalPadding, y: (height - iconSize) / 2, width: iconSize, height: iconSize)
        iconView.frame = leadingRect
        progressIndicator.frame = leadingRect
        label.frame = NSRect(
            x: horizontalPadding + iconSize + spacing,
            y: ((height - label.frame.height) / 2).rounded(),
            width: labelWidth,
            height: label.frame.height
        )

        let radius = height / 2
        CCXLiquidGlassSurface.updateCornerRadius(radius, on: surfaceView)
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
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        panel.invalidateShadow()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let wasVisible = panel.isVisible && panel.alphaValue > 0.1
        if !wasVisible {
            panel.alphaValue = reduceMotion ? 1 : 0
        }
        panel.orderFrontRegardless()
        if reduceMotion {
            panel.alphaValue = 1
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = wasVisible ? 0.08 : Self.fadeInDuration
                panel.animator().alphaValue = 1
            }
        }

        let announcementPriority: NSAccessibilityPriorityLevel = isWarning ? .high : .medium
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: announcementPriority.rawValue,
            ]
        )
    }

    var isShowingProgressForTesting: Bool { isShowingProgress }

    internal static func isWarningSymbol(_ symbolName: String) -> Bool {
        symbolName.hasPrefix("exclamationmark.")
            || symbolName == "mic.slash"
            || symbolName == "display.trianglebadge.exclamationmark"
    }

    /// Weights CJK/wide scalars at ~2x so Simplified Chinese notices receive comparable
    /// on-screen reading time to equivalent English notices.
    internal static func effectiveReadingLength(for message: String) -> Int {
        var length = 0
        for scalar in message.unicodeScalars {
            let v = scalar.value
            let isWide = (0x2E80...0x9FFF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0xFE30...0xFE4F).contains(v)
                || (0xFF00...0xFFEF).contains(v)
                || (0x20000...0x2FA1F).contains(v)
            length += isWide ? 2 : 1
        }
        return length
    }

    internal static func holdDuration(for message: String, isWarning: Bool) -> TimeInterval {
        let readingLength = effectiveReadingLength(for: message)
        if isWarning || readingLength >= 30 {
            return extendedHoldDuration
        }
        if readingLength >= 20 {
            return mediumHoldDuration
        }
        return shortHoldDuration
    }

    private static func symbolTintColor(for symbolName: String) -> NSColor {
        if symbolName.hasPrefix("checkmark.") {
            return NSColor(srgbRed: 0.30, green: 0.86, blue: 0.50, alpha: 1)
        }
        if isWarningSymbol(symbolName) {
            return NSColor(srgbRed: 1.00, green: 0.72, blue: 0.28, alpha: 1)
        }
        if symbolName.hasPrefix("record.circle") {
            return NSColor(srgbRed: 1.00, green: 0.44, blue: 0.42, alpha: 1)
        }
        if symbolName == "eyedropper" || symbolName == "cursorarrow.click" {
            return NSColor(srgbRed: 0.28, green: 0.86, blue: 0.92, alpha: 1)
        }
        if symbolName.hasPrefix("folder") {
            return NSColor(srgbRed: 1.00, green: 0.70, blue: 0.28, alpha: 1)
        }
        if symbolName == "text.viewfinder"
            || symbolName == "qrcode.viewfinder"
            || symbolName == "keyboard"
            || symbolName == "square.and.arrow.down"
            || symbolName == "doc.on.doc"
            || symbolName.hasPrefix("arrow.counterclockwise")
        {
            return NSColor(srgbRed: 0.40, green: 0.76, blue: 1.00, alpha: 1)
        }
        return .white
    }
}
