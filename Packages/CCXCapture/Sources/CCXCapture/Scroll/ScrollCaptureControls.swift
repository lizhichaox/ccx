import AppKit
import CCXCore

@MainActor
final class ScrollAutoPillButton: NSButton {
    private static let horizontalPadding: CGFloat = 11
    private static let iconTitleSpacing: CGFloat = 6
    private static let pillHeight: CGFloat = 30

    private var isHovered = false
    private var isRunningState = false
    private var isLimitReached = false
    private var needsAccessibilityState = false
    private var hasConfiguredState = false

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bezelStyle = .regularSquare
        isBordered = false
        focusRingType = .none
        refusesFirstResponder = true
        alignment = .center
        imagePosition = .imageLeading
        imageHugsTitle = true
        imageScaling = .scaleNone
        wantsLayer = true
        layer?.cornerRadius = Self.pillHeight * 0.5
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityRole(.button)
        setRunning(false)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let iconWidth = image?.size.width ?? 12
        let titleWidth = ceil(attributedTitle.size().width)
        let explicitWidth = Self.horizontalPadding * 2 + iconWidth + Self.iconTitleSpacing + titleWidth
        let width = max(68, max(ceil(super.intrinsicContentSize.width + 18), explicitWidth))
        return NSSize(width: width, height: Self.pillHeight)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            for area in trackingAreas {
                removeTrackingArea(area)
            }
            isHovered = false
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        guard window != nil else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyAppearance()
    }

    func setRunning(_ running: Bool) {
        guard !hasConfiguredState || isRunningState != running else { return }
        hasConfiguredState = true
        isRunningState = running
        if running {
            needsAccessibilityState = false
        }
        refreshControlContent()
    }

    func setAtHeightLimit(_ reached: Bool) {
        guard isLimitReached != reached else { return }
        isLimitReached = reached
        isEnabled = !reached
        if reached {
            needsAccessibilityState = false
        }
        refreshControlContent()
    }

    func setNeedsAccessibility(_ needed: Bool) {
        guard needsAccessibilityState != needed else { return }
        needsAccessibilityState = needed
        refreshControlContent()
    }

    func setFinalizingDisabled(_ disabled: Bool) {
        isEnabled = !disabled && !isLimitReached
        if disabled {
            isHovered = false
        }
        applyAppearance()
        if disabled {
            setAccessibilityValue(CCXL10n.text("Stitching…", zh: "正在拼接…"))
        } else {
            refreshControlContent()
        }
    }

    private func refreshControlContent() {
        let symbol: String
        let title: String
        let titleColor: NSColor
        let tip: String
        let a11yLabel: String
        let a11yValue: String

        if isLimitReached {
            symbol = "arrow.down.circle.fill"
            title = CCXL10n.text("Auto", zh: "自动滚动")
            titleColor = .white
            tip = CCXL10n.text("Maximum height reached", zh: "已达最大高度")
            a11yLabel = CCXL10n.text("Auto-Scroll", zh: "自动滚动")
            a11yValue = CCXL10n.text("Maximum height reached", zh: "已达最大高度")
        } else if isRunningState {
            symbol = "pause.fill"
            title = CCXL10n.text("Pause", zh: "暂停")
            titleColor = .black
            tip = CCXL10n.text("Pause Auto-Scroll (Space)", zh: "暂停自动滚动 (Space)")
            a11yLabel = CCXL10n.text("Pause Auto-Scroll", zh: "暂停自动滚动")
            a11yValue = CCXL10n.text("Running", zh: "运行中")
        } else if needsAccessibilityState {
            symbol = "gearshape.fill"
            title = CCXL10n.text("Settings", zh: "去设置")
            titleColor = .white
            tip = CCXL10n.text("Open Accessibility Settings", zh: "打开辅助功能设置")
            a11yLabel = CCXL10n.text("Open Accessibility Settings", zh: "打开辅助功能设置")
            a11yValue = CCXL10n.text("Needs Accessibility", zh: "需要辅助功能")
        } else {
            symbol = "arrow.down.circle.fill"
            title = CCXL10n.text("Auto", zh: "自动滚动")
            titleColor = .white
            tip = CCXL10n.text("Auto-Scroll Down (Space)", zh: "向下自动滚动 (Space)")
            a11yLabel = CCXL10n.text("Auto-Scroll Down", zh: "向下自动滚动")
            a11yValue = CCXL10n.text("Off", zh: "未开启")
        }

        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        let rawImage = NSImage(systemSymbolName: symbol, accessibilityDescription: a11yLabel)
        image = rawImage?.withSymbolConfiguration(config) ?? rawImage
        attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: titleColor,
            ]
        )
        toolTip = tip
        setAccessibilityLabel(a11yLabel)
        setAccessibilityValue(a11yValue)
        setAccessibilityHelp(tip)
        applyAppearance()
        invalidateIntrinsicContentSize()
    }

    private func applyAppearance() {
        alphaValue = (!isEnabled || isLimitReached) ? 0.42 : 1.0
        if isRunningState && !isLimitReached && isEnabled {
            contentTintColor = .black
            let alpha: CGFloat = isHovered ? 0.88 : 1.0
            layer?.backgroundColor = NSColor.systemCyan.withAlphaComponent(alpha).cgColor
        } else if needsAccessibilityState && !isLimitReached && isEnabled {
            contentTintColor = .white
            let alpha: CGFloat = isHovered ? 0.36 : 0.24
            layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(alpha).cgColor
        } else {
            contentTintColor = .white
            let alpha: CGFloat = (isEnabled && !isLimitReached && isHovered) ? 0.24 : 0.14
            layer?.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
        }
    }
}

@MainActor
final class ScrollHUDIconButton: NSButton {
    private static let buttonSize: CGFloat = 30
    private let hoverBackground: NSColor
    private var isHovered = false

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else { return }
            if !isEnabled {
                isHovered = false
            }
            updateVisualsAndAccessibility()
        }
    }

    init(
        symbol: String,
        tint: NSColor,
        hoverTint: NSColor = NSColor.white.withAlphaComponent(0.14),
        tip: String,
        accessibilityLabel: String? = nil,
        target: AnyObject,
        action: Selector
    ) {
        self.hoverBackground = hoverTint
        super.init(frame: .zero)
        let resolvedLabel = accessibilityLabel ?? tip
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let rawImage = NSImage(systemSymbolName: symbol, accessibilityDescription: resolvedLabel)
        image = rawImage?.withSymbolConfiguration(config) ?? rawImage
        imageScaling = .scaleNone
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        refusesFirstResponder = true
        imagePosition = .imageOnly
        contentTintColor = tint
        toolTip = tip
        setAccessibilityRole(.button)
        setAccessibilityLabel(resolvedLabel)
        setAccessibilityHelp(tip)
        self.target = target
        self.action = action
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.buttonSize),
            heightAnchor.constraint(equalToConstant: Self.buttonSize),
        ])
        updateVisualsAndAccessibility()
    }

    required init?(coder: NSCoder) { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            for area in trackingAreas {
                removeTrackingArea(area)
            }
            isHovered = false
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        guard window != nil else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
        layer?.backgroundColor = hoverBackground.cgColor
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    private func updateVisualsAndAccessibility() {
        alphaValue = isEnabled ? 1.0 : 0.36
        layer?.backgroundColor = (isEnabled && isHovered) ? hoverBackground.cgColor : NSColor.clear.cgColor
        setAccessibilityValue(isEnabled
            ? CCXL10n.text("Available", zh: "可用")
            : CCXL10n.text("Unavailable", zh: "不可用"))
    }
}
