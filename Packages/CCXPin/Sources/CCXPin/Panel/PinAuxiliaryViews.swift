import AppKit
import CCXCore

/// Transparent overlay drawing only live annotations on top of the GPU-composited base image.
final class PinAnnotationOverlayView: NSView {
    weak var panel: PinPanel?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.zPosition = 20
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let panel,
              let controller = panel.activeAnnotationController,
              let context = NSGraphicsContext.current?.cgContext
        else { return }
        let base = panel.baseSize
        guard base.width.isFinite, base.height.isFinite, base.width > 0, base.height > 0,
              bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0
        else { return }

        let sx = bounds.width / base.width
        let sy = bounds.height / base.height
        let dirtyCanvas = CGRect(
            x: dirtyRect.minX / sx,
            y: dirtyRect.minY / sy,
            width: dirtyRect.width / sx,
            height: dirtyRect.height / sy
        )
        context.saveGState()
        context.scaleBy(x: sx, y: sy)
        controller.drawLiveAnnotations(in: context, dirtyRect: dirtyCanvas, baseSize: base)
        context.restoreGState()
    }
}

/// Circular hover affordance in a pin's corner (top-left close or bottom-right annotation toolbar).
final class PinHoverCircleButton: NSButton {
    enum Style {
        case annotate
        case close
    }

    static let standardDiameter: CGFloat = 26
    static let standardEdgeInset: CGFloat = 8
    static let compactDiameter: CGFloat = 20
    static let compactEdgeInset: CGFloat = 5

    static func diameter(compact: Bool) -> CGFloat {
        compact ? compactDiameter : standardDiameter
    }

    static func edgeInset(compact: Bool) -> CGFloat {
        compact ? compactEdgeInset : standardEdgeInset
    }

    let style: Style
    private let backgroundSurface: NSView
    private let iconHost = NSView()
    private let iconView = NSImageView()
    private var hoverArea: NSTrackingArea?
    private var isCompact = false
    private var isHovered = false {
        didSet {
            guard oldValue != isHovered else { return }
            updateChrome()
        }
    }

    init(style: Style, compact: Bool = false) {
        self.style = style
        self.isCompact = compact
        let side = Self.diameter(compact: compact)
        let initialFrame = CGRect(x: 0, y: 0, width: side, height: side)
        self.backgroundSurface = CCXLiquidGlassSurface.makeBackgroundView(
            cornerRadius: side / 2,
            frame: CGRect(origin: .zero, size: initialFrame.size),
            fallbackMaterial: .hudWindow,
            blendingMode: .withinWindow,
            fallbackBorderColor: nil,
            fallbackBorderWidth: 0,
            tintColor: NSColor(white: 0.11, alpha: 0.62),
            contentView: iconHost
        )
        super.init(frame: initialFrame)
        appearance = NSAppearance(named: .darkAqua)
        setButtonType(.momentaryChange)
        isBordered = false
        title = ""
        imagePosition = .noImage
        bezelStyle = .regularSquare
        focusRingType = .none

        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = false
        layer?.borderWidth = 0.75
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.30
        layer?.shadowRadius = 4
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        layer?.zPosition = 45

        backgroundSurface.autoresizingMask = [.width, .height]
        addSubview(backgroundSurface)

        iconHost.wantsLayer = true
        iconHost.layer?.cornerCurve = .continuous
        iconHost.layer?.masksToBounds = true

        iconView.imageScaling = .scaleProportionallyDown
        iconView.frame = CGRect(origin: .zero, size: initialFrame.size)
        iconView.autoresizingMask = [.width, .height]
        iconHost.addSubview(iconView)

        applyCornerGeometry(diameter: side)
        updateSymbol()
        updateLocalization()
        updateChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, super.hitTest(point) != nil else { return nil }
        return self
    }

    override var isHidden: Bool {
        didSet {
            guard oldValue != isHidden else { return }
            if isHidden {
                isHovered = false
            }
            updateTrackingAreas()
        }
    }

    func setCompact(_ compact: Bool) {
        guard isCompact != compact else { return }
        isCompact = compact
        updateSymbol()
    }

    func updateLocalization() {
        switch style {
        case .annotate:
            toolTip = CCXL10n.text("Show Toolbar (E / Double-click)", zh: "显示工具栏 (E / 双击)")
            setAccessibilityLabel(CCXL10n.text("Show Toolbar", zh: "显示工具栏"))
        case .close:
            toolTip = CCXL10n.text("Close Pin (Esc)", zh: "关闭贴图 (Esc)")
            setAccessibilityLabel(CCXL10n.text("Close Pin", zh: "关闭贴图"))
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let hoverArea {
            removeTrackingArea(hoverArea)
            self.hoverArea = nil
            isHovered = false
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
            self.hoverArea = nil
        }
        guard !isHidden else { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        super.mouseExited(with: event)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChrome()
    }

    override func layout() {
        super.layout()
        let side = min(bounds.width, bounds.height)
        if side > 0 {
            applyCornerGeometry(diameter: side)
        }
        if backgroundSurface.frame != bounds {
            backgroundSurface.frame = bounds
        }
        backgroundSurface.layoutSubtreeIfNeeded()
        if iconHost.translatesAutoresizingMaskIntoConstraints, iconHost.frame != bounds {
            iconHost.frame = bounds
        }
        iconView.frame = bounds
    }

    private func applyCornerGeometry(diameter: CGFloat) {
        let radius = diameter / 2
        if layer?.cornerRadius != radius {
            layer?.cornerRadius = radius
            iconHost.layer?.cornerRadius = radius
            if #available(macOS 26.0, *), let glass = backgroundSurface as? NSGlassEffectView {
                glass.cornerRadius = radius
            } else {
                backgroundSurface.layer?.cornerRadius = radius
            }
            layer?.shadowPath = CGPath(
                ellipseIn: CGRect(x: 0, y: 0, width: diameter, height: diameter),
                transform: nil
            )
        }
    }

    private func updateSymbol() {
        let (symbolName, pointSize, weight): (String, CGFloat, NSFont.Weight) = switch style {
        case .annotate:
            ("pencil.tip.crop.circle", 13, .semibold)
        case .close:
            ("xmark", isCompact ? 9 : 11, .bold)
        }
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        symbol?.isTemplate = true
        iconView.image = symbol
    }

    private func updateChrome() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch style {
            case .annotate:
                iconHost.layer?.backgroundColor = NSColor(white: 0.09, alpha: isHovered ? 0.74 : 0.56).cgColor
                layer?.borderColor = NSColor.white.withAlphaComponent(isHovered ? 0.44 : 0.26).cgColor
                iconView.contentTintColor = NSColor.white.withAlphaComponent(0.95)
            case .close:
                iconHost.layer?.backgroundColor = isHovered
                    ? NSColor.systemRed.withAlphaComponent(0.76).cgColor
                    : NSColor(white: 0.09, alpha: 0.56).cgColor
                layer?.borderColor = NSColor.white.withAlphaComponent(isHovered ? 0.48 : 0.26).cgColor
                iconView.contentTintColor = NSColor.white.withAlphaComponent(isHovered ? 1.0 : 0.92)
            }
        }
    }
}

/// Non-interactive corner pill indicating click-through state on a floating pin.
final class PinClickThroughBadgeView: NSView {
    private static let badgeHeight: CGFloat = 20
    private static let badgeCornerRadius: CGFloat = 10

    private let backgroundSurface: NSView
    private let contentHost = NSView()
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var isCompact = false

    override init(frame frameRect: NSRect) {
        self.backgroundSurface = CCXLiquidGlassSurface.makeBackgroundView(
            cornerRadius: Self.badgeCornerRadius,
            frame: CGRect(origin: .zero, size: frameRect.size),
            fallbackMaterial: .hudWindow,
            blendingMode: .withinWindow,
            fallbackBorderColor: nil,
            fallbackBorderWidth: 0,
            tintColor: NSColor(white: 0.08, alpha: 0.58),
            contentView: contentHost
        )
        super.init(frame: frameRect)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = Self.badgeCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75
        layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.65).cgColor

        backgroundSurface.autoresizingMask = [.width, .height]
        addSubview(backgroundSurface)

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        let symbol = NSImage(systemSymbolName: "cursorarrow.click", accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        symbol?.isTemplate = true
        iconView.image = symbol
        iconView.contentTintColor = .systemCyan
        iconView.imageScaling = .scaleProportionallyDown
        contentHost.addSubview(iconView)

        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = NSColor.white.withAlphaComponent(0.95)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        contentHost.addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(compact: Bool) {
        let modeChanged = isCompact != compact
        isCompact = compact
        label.isHidden = compact
        if !compact {
            let text = CCXL10n.text("Click-Through", zh: "穿透")
            if label.stringValue != text {
                label.stringValue = text
                label.sizeToFit()
                needsLayout = true
            }
        }
        if modeChanged {
            needsLayout = true
        }
    }

    override var intrinsicContentSize: NSSize {
        if isCompact {
            return NSSize(width: 22, height: Self.badgeHeight)
        }
        let labelWidth = ceil(label.intrinsicContentSize.width)
        return NSSize(width: 7 + 11 + 4 + labelWidth + 8, height: Self.badgeHeight)
    }

    override func layout() {
        super.layout()
        if backgroundSurface.frame != bounds {
            backgroundSurface.frame = bounds
        }
        backgroundSurface.layoutSubtreeIfNeeded()
        if contentHost.translatesAutoresizingMaskIntoConstraints, contentHost.frame != bounds {
            contentHost.frame = bounds
        }
        let iconSide: CGFloat = 11
        if isCompact {
            iconView.frame = CGRect(
                x: ((bounds.width - iconSide) / 2).rounded(),
                y: ((bounds.height - iconSide) / 2).rounded(),
                width: iconSide,
                height: iconSide
            )
            return
        }
        iconView.frame = CGRect(
            x: 7,
            y: ((bounds.height - iconSide) / 2).rounded(),
            width: iconSide,
            height: iconSide
        )
        label.sizeToFit()
        let labelX = iconView.frame.maxX + 4
        let availW = max(0, bounds.width - labelX - 7)
        let labelW = min(ceil(label.frame.width), availW)
        label.frame = CGRect(
            x: labelX,
            y: ((bounds.height - label.frame.height) / 2).rounded(),
            width: labelW,
            height: label.frame.height
        )
    }
}

/// Transient centered HUD pill displayed over a pin during zoom, opacity, rotation, or status feedback.
final class PinHUDView: NSView {
    private static let pillHeight: CGFloat = 24
    private static let pillCornerRadius: CGFloat = 12

    private let backgroundSurface: NSView
    private let contentHost = NSView()
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        self.backgroundSurface = CCXLiquidGlassSurface.makeBackgroundView(
            cornerRadius: Self.pillCornerRadius,
            frame: CGRect(origin: .zero, size: frameRect.size),
            fallbackMaterial: .hudWindow,
            blendingMode: .withinWindow,
            fallbackBorderColor: NSColor.white.withAlphaComponent(0.18),
            fallbackBorderWidth: 0.75,
            tintColor: NSColor(white: 0.09, alpha: 0.76),
            contentView: contentHost
        )
        super.init(frame: frameRect)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = Self.pillCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        backgroundSurface.autoresizingMask = [.width, .height]
        addSubview(backgroundSurface)

        label.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        contentHost.addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setText(_ text: String) {
        guard label.stringValue != text else { return }
        label.stringValue = text
        label.sizeToFit()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        let labelSize = label.intrinsicContentSize
        return NSSize(width: ceil(labelSize.width) + 20, height: Self.pillHeight)
    }

    override func layout() {
        super.layout()
        if backgroundSurface.frame != bounds {
            backgroundSurface.frame = bounds
        }
        backgroundSurface.layoutSubtreeIfNeeded()
        if contentHost.translatesAutoresizingMaskIntoConstraints, contentHost.frame != bounds {
            contentHost.frame = bounds
        }
        label.sizeToFit()
        let maxLabelWidth = max(0, bounds.width - 14)
        let width = min(ceil(label.frame.width), maxLabelWidth)
        label.frame = CGRect(
            x: ((bounds.width - width) / 2).rounded(),
            y: ((bounds.height - label.frame.height) / 2).rounded(),
            width: width,
            height: label.frame.height
        )
    }
}
