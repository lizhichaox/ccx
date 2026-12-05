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
    private var hasConfiguredState = false

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bezelStyle = .regularSquare
        isBordered = false
        imagePosition = .imageLeading
        imageScaling = .scaleNone
        wantsLayer = true
        layer?.cornerRadius = Self.pillHeight * 0.5
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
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

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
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
        let symbol = running ? "pause.fill" : "arrow.down.circle.fill"
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        let rawImage = NSImage(systemSymbolName: symbol, accessibilityDescription: CCXL10n.text("Auto Scroll", zh: "自动滚动"))
        image = rawImage?.withSymbolConfiguration(config) ?? rawImage
        let title = running ? CCXL10n.text("Pause", zh: "暂停") : CCXL10n.text("Auto", zh: "自动滚动")
        attributedTitle = NSAttributedString(
            string: " \(title)",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: running ? NSColor.black : NSColor.white,
            ]
        )
        toolTip = isLimitReached
            ? CCXL10n.text("Maximum height reached", zh: "已达最大高度")
            : (running
                ? CCXL10n.text("Pause Auto-Scroll (Space)", zh: "暂停自动滚动 (Space)")
                : CCXL10n.text("Auto-Scroll Down (Space)", zh: "向下自动滚动 (Space)"))
        setAccessibilityLabel(running
            ? CCXL10n.text("Pause Auto-Scroll", zh: "暂停自动滚动")
            : CCXL10n.text("Auto-Scroll Down", zh: "向下自动滚动"))
        applyAppearance()
        invalidateIntrinsicContentSize()
    }

    func setAtHeightLimit(_ reached: Bool) {
        guard isLimitReached != reached else { return }
        isLimitReached = reached
        isEnabled = !reached
        if reached {
            toolTip = CCXL10n.text("Maximum height reached", zh: "已达最大高度")
        } else {
            toolTip = isRunningState
                ? CCXL10n.text("Pause Auto-Scroll (Space)", zh: "暂停自动滚动 (Space)")
                : CCXL10n.text("Auto-Scroll Down (Space)", zh: "向下自动滚动 (Space)")
        }
        applyAppearance()
    }

    private func applyAppearance() {
        alphaValue = isLimitReached ? 0.42 : 1.0
        if isRunningState && !isLimitReached {
            contentTintColor = .black
            let alpha: CGFloat = isHovered ? 0.88 : 1.0
            layer?.backgroundColor = NSColor.systemCyan.withAlphaComponent(alpha).cgColor
        } else {
            contentTintColor = .white
            let alpha: CGFloat = (!isLimitReached && isHovered) ? 0.24 : 0.14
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

    init(
        symbol: String,
        tint: NSColor,
        hoverTint: NSColor = NSColor.white.withAlphaComponent(0.14),
        tip: String,
        target: AnyObject,
        action: Selector
    ) {
        self.hoverBackground = hoverTint
        super.init(frame: .zero)
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let rawImage = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        image = rawImage?.withSymbolConfiguration(config) ?? rawImage
        imageScaling = .scaleNone
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        contentTintColor = tint
        toolTip = tip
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
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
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
        layer?.backgroundColor = hoverBackground.cgColor
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }
}
