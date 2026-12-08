import AppKit
import CCXCore

// MARK: - Toolbar Button Controls

internal class HoverButton: NSButton {
    var isHovering = false {
        didSet {
            guard oldValue != isHovering else { return }
            updateVisuals()
        }
    }
    private var hoverArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none
        refusesFirstResponder = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // Keep button frames exact (30x30) regardless of SF Symbol vs custom image alignment insets
    // so selection/hover pills stay uniformly sized across all toolbar tools.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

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

    override func viewDidHide() {
        super.viewDidHide()
        isHovering = false
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
    }

    override func rightMouseDown(with event: NSEvent) {
        // Consume right-clicks on toolbar buttons (DelayedSnipToolbarButton overrides to cycle duration).
    }

    func updateVisuals() {}
}

internal final class ToolToggleButton: HoverButton {
    let tool: AnnotationTool
    var isSelectedTool = false {
        didSet {
            guard oldValue != isSelectedTool else { return }
            updateVisuals()
        }
    }

    init(tool: AnnotationTool, tooltip: String) {
        self.tool = tool
        super.init(frame: .zero)
        self.image = tool.toolbarIconImage(accessibilityDescription: tooltip)
        self.imageScaling = .scaleNone
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        toolTip = tooltip
        setAccessibilityRole(.button)
        setAccessibilityLabel(tool.displayName)
        setAccessibilityHelp(tooltip)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 30),
            heightAnchor.constraint(equalToConstant: 30),
        ])
        updateVisuals()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func updateVisuals() {
        setAccessibilityValue(isSelectedTool
            ? CCXL10n.text("Selected", zh: "已选中")
            : CCXL10n.text("Not selected", zh: "未选中"))
        if isSelectedTool {
            layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.9).cgColor
            contentTintColor = .white
        } else if isHovering {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
            contentTintColor = .white
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            contentTintColor = NSColor.white.withAlphaComponent(0.86)
        }
    }
}

internal final class ToolbarIconButton: HoverButton {
    private let baseTint: NSColor
    var onTap: (() -> Void)?
    var isActionAvailable = true {
        didSet {
            guard oldValue != isActionAvailable else { return }
            isEnabled = isActionAvailable
            updateVisuals()
        }
    }

    init(
        symbol: String,
        fallbackSymbol: String? = nil,
        tooltip: String,
        tint: NSColor,
        width: CGFloat,
        action: (() -> Void)? = nil
    ) {
        self.baseTint = tint
        self.onTap = action
        super.init(frame: .zero)
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let rawImage = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
            ?? fallbackSymbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: tooltip) }
        self.image = rawImage?.withSymbolConfiguration(config) ?? rawImage ?? NSImage()
        self.imageScaling = .scaleNone
        self.target = self
        self.action = #selector(tapped)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        toolTip = tooltip
        setAccessibilityRole(.button)
        setAccessibilityLabel(tooltip)
        setAccessibilityHelp(tooltip)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 30),
        ])
        updateVisuals()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func tapped() {
        onTap?()
    }

    override func updateVisuals() {
        contentTintColor = baseTint
        alphaValue = isActionAvailable ? 1 : 0.32
        layer?.backgroundColor = (isHovering && isActionAvailable)
            ? NSColor.white.withAlphaComponent(0.14).cgColor
            : NSColor.clear.cgColor
        setAccessibilityValue(isActionAvailable
            ? CCXL10n.text("Available", zh: "可用")
            : CCXL10n.text("Unavailable", zh: "不可用"))
    }
}

/// Compact orange `⏱ 3s` action button for the Snip toolbar. Left-click triggers delayed recapture;
/// right-click (or scroll) cycles the delay preset (`3s` -> `5s` -> `10s`) in place.
internal final class DelayedSnipToolbarButton: HoverButton {
    var duration: DelayedSnipDuration {
        didSet {
            guard oldValue != duration else { return }
            updateContent()
        }
    }
    var onTap: ((DelayedSnipDuration) -> Void)?
    var onCycleDuration: ((DelayedSnipDuration) -> Void)?

    init(duration: DelayedSnipDuration) {
        self.duration = duration
        super.init(frame: .zero)
        self.target = self
        self.action = #selector(tapped)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageLeading
        imageHugsTitle = true
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 48),
            heightAnchor.constraint(equalToConstant: 30),
        ])
        updateContent()
        updateVisuals()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func tapped() {
        onTap?(duration)
    }

    override func rightMouseDown(with event: NSEvent) {
        cycleDuration()
    }

    private func cycleDuration() {
        let all = DelayedSnipDuration.allCases
        let currentIndex = all.firstIndex(of: duration) ?? 0
        let next = all[(currentIndex + 1) % all.count]
        duration = next
        onCycleDuration?(next)
    }

    func updateContent() {
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        let rawImage = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
        let configured = rawImage?.withSymbolConfiguration(symbolConfig) ?? rawImage
        configured?.isTemplate = true
        image = configured
        contentTintColor = .systemOrange

        let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        attributedTitle = NSAttributedString(
            string: duration.shortBadge,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.systemOrange,
            ]
        )

        let tip = CCXL10n.text(
            "Delayed Snip · \(duration.localizedShortLabel) (D) · Right-click to cycle 3s/5s/10s",
            zh: "延迟截屏 · \(duration.localizedShortLabel) (D) · 右键切换 3/5/10 秒"
        )
        toolTip = tip
        setAccessibilityRole(.button)
        setAccessibilityLabel(CCXL10n.text("Delayed Snip (\(duration.localizedShortLabel))", zh: "延迟截屏 (\(duration.localizedShortLabel))"))
        setAccessibilityHelp(tip)
    }

    override func updateVisuals() {
        layer?.backgroundColor = isHovering
            ? NSColor.systemOrange.withAlphaComponent(0.22).cgColor
            : NSColor.systemOrange.withAlphaComponent(0.10).cgColor
    }
}

internal final class ColorSwatchButton: HoverButton {
    let annotationColor: AnnotationColor
    var isChosen = false {
        didSet {
            guard oldValue != isChosen else { return }
            updateAccessibilityValue()
            needsDisplay = true
        }
    }

    init(color: AnnotationColor) {
        self.annotationColor = color
        super.init(frame: .zero)
        title = ""
        isBordered = false
        toolTip = "\(color.displayName) (\(color.hex))"
        setAccessibilityRole(.button)
        setAccessibilityLabel(CCXL10n.text(
            "Annotation Color \(color.displayName) (\(color.hex))",
            zh: "标注颜色 \(color.displayName) (\(color.hex))"
        ))
        setAccessibilityHelp(toolTip)
        updateAccessibilityValue()
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    private func updateAccessibilityValue() {
        setAccessibilityValue(isChosen
            ? CCXL10n.text("Selected", zh: "已选中")
            : CCXL10n.text("Not selected", zh: "未选中"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        let fillRect = bounds.insetBy(dx: 4, dy: 4)
        annotationColor.nsColor.setFill()
        NSBezierPath(ovalIn: fillRect).fill()

        if annotationColor == .white || annotationColor == .charcoal {
            NSColor.white.withAlphaComponent(0.35).setStroke()
            let subtle = NSBezierPath(ovalIn: fillRect.insetBy(dx: 0.5, dy: 0.5))
            subtle.lineWidth = 0.8
            subtle.stroke()
        }

        if isChosen {
            NSColor.white.setStroke()
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1.5, dy: 1.5))
            ring.lineWidth = 1.6
            ring.stroke()
        } else if isHovering {
            NSColor.white.withAlphaComponent(0.5).setStroke()
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1.5, dy: 1.5))
            ring.lineWidth = 1.2
            ring.stroke()
        }
    }
}

internal final class StrokeSizeSlider: NSView {
    private static let trackMinX: CGFloat = 8
    private static let trackMaxX: CGFloat = 92
    private static let previewCenterX: CGFloat = 107
    private static let accessibilityStepDelta: CGFloat = 0.08

    var onSizeChanged: ((StrokeSize) -> Void)?
    var onEditingStateChanged: ((Bool) -> Void)?

    private var activeTool: AnnotationTool = .pen
    private var mosaicMode: MosaicMode = .pixelate

    var size: StrokeSize = .medium {
        didSet {
            guard oldValue != size else { return }
            updateTooltip()
            needsDisplay = true
        }
    }

    var previewColor: AnnotationColor? {
        didSet {
            guard oldValue != previewColor else { return }
            needsDisplay = true
        }
    }

    private var isHovering = false {
        didSet {
            guard oldValue != isHovering else { return }
            needsDisplay = true
        }
    }

    private(set) var isDragging = false {
        didSet {
            guard oldValue != isDragging else { return }
            needsDisplay = true
        }
    }

    private var hoverArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(CCXL10n.text("Annotation Size", zh: "标注粗细"))
        setAccessibilityMinValue(0)
        setAccessibilityMaxValue(100)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 118),
            heightAnchor.constraint(equalToConstant: 24),
        ])
        updateTooltip()
    }

    func update(size: StrokeSize, tool: AnnotationTool, mosaicMode: MosaicMode, previewColor: AnnotationColor?) {
        let metaChanged = self.activeTool != tool || self.mosaicMode != mosaicMode
        self.activeTool = tool
        self.mosaicMode = mosaicMode
        self.size = size
        self.previewColor = previewColor
        if metaChanged {
            updateTooltip()
        }
    }

    func cancelDragging() {
        guard isDragging else { return }
        isDragging = false
        onEditingStateChanged?(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
    }

    override func mouseDown(with event: NSEvent) {
        isDragging = true
        onEditingStateChanged?(true)
        let nextSize = StrokeSize(progress: progress(for: event))
        size = nextSize
        onSizeChanged?(nextSize)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let nextSize = StrokeSize(progress: progress(for: event))
        if nextSize != size {
            size = nextSize
            onSizeChanged?(nextSize)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        onEditingStateChanged?(false)
    }

    override func rightMouseDown(with event: NSEvent) {
        if isDragging {
            cancelDragging()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            if let hoverArea {
                removeTrackingArea(hoverArea)
                self.hoverArea = nil
            }
            isHovering = false
            cancelDragging()
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovering = false
        cancelDragging()
    }

    private func progress(for event: NSEvent) -> CGFloat {
        let local = convert(event.locationInWindow, from: nil)
        let span = Self.trackMaxX - Self.trackMinX
        guard span > 0 else { return 0.41 }
        return min(max((local.x - Self.trackMinX) / span, 0), 1)
    }

    override func accessibilityPerformIncrement() -> Bool {
        adjustSizeByAccessibilityStep(Self.accessibilityStepDelta)
    }

    override func accessibilityPerformDecrement() -> Bool {
        adjustSizeByAccessibilityStep(-Self.accessibilityStepDelta)
    }

    private func adjustSizeByAccessibilityStep(_ delta: CGFloat) -> Bool {
        let nextSize = size.adjusted(byProgressDelta: delta)
        guard nextSize != size else { return false }
        onEditingStateChanged?(true)
        size = nextSize
        onSizeChanged?(nextSize)
        onEditingStateChanged?(false)
        NSAccessibility.post(element: self, notification: .valueChanged)
        return true
    }

    private func updateTooltip() {
        let label = activeTool.formattedSizeHUDLabel(for: size, mosaicMode: mosaicMode)
        let percent = Int((size.progress * 100).rounded())
        let valueText = "\(label) (\(percent)%)"
        toolTip = CCXL10n.text("\(label) (drag or scroll up/down)", zh: "\(label)（拖动或上下滚动调整）")
        setAccessibilityValue(valueText)
        setAccessibilityValueDescription(valueText)
    }

    override func draw(_ dirtyRect: NSRect) {
        let midY = bounds.midY
        let leftX = Self.trackMinX
        let rightX = Self.trackMaxX
        let leftRadius: CGFloat = 1.5
        let rightRadius: CGFloat = 3.2
        let knobX = leftX + (rightX - leftX) * size.progress

        let trackPath = NSBezierPath()
        trackPath.appendArc(
            withCenter: CGPoint(x: leftX, y: midY),
            radius: leftRadius,
            startAngle: 90,
            endAngle: 270
        )
        trackPath.appendArc(
            withCenter: CGPoint(x: rightX, y: midY),
            radius: rightRadius,
            startAngle: -90,
            endAngle: 90
        )
        trackPath.close()

        NSColor.white.withAlphaComponent(isHovering || isDragging ? 0.28 : 0.22).setFill()
        trackPath.fill()

        if size.progress > 0, let context = NSGraphicsContext.current?.cgContext {
            context.saveGState()
            trackPath.addClip()
            NSColor.white.withAlphaComponent(0.78).setFill()
            CGRect(x: 0, y: 0, width: knobX, height: bounds.height).fill()
            context.restoreGState()
        }

        // Subtle reference tick marks at Small / Medium / Large anchors below the track.
        let tickColor = NSColor.white.withAlphaComponent(isHovering || isDragging ? 0.34 : 0.18)
        tickColor.setFill()
        for preset in StrokeSize.presets {
            let tickX = leftX + (rightX - leftX) * preset.progress
            NSBezierPath(ovalIn: CGRect(x: tickX - 0.75, y: midY - 6.5, width: 1.5, height: 1.5)).fill()
        }

        let knobDiameter: CGFloat = isDragging ? 13 : 12
        let knobRect = CGRect(
            x: knobX - knobDiameter / 2,
            y: midY - knobDiameter / 2,
            width: knobDiameter,
            height: knobDiameter
        )
        if let context = NSGraphicsContext.current?.cgContext {
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: -0.5),
                blur: 2,
                color: CGColor(gray: 0, alpha: 0.4)
            )
            NSColor.white.setFill()
            NSBezierPath(ovalIn: knobRect).fill()
            context.restoreGState()
        } else {
            NSColor.white.setFill()
            NSBezierPath(ovalIn: knobRect).fill()
        }
        NSColor.black.withAlphaComponent(0.22).setStroke()
        let knobBorder = NSBezierPath(ovalIn: knobRect.insetBy(dx: 0.4, dy: 0.4))
        knobBorder.lineWidth = 0.8
        knobBorder.stroke()

        let dotDiameter = 4 + 10 * size.progress
        let dotRect = CGRect(
            x: Self.previewCenterX - dotDiameter / 2,
            y: midY - dotDiameter / 2,
            width: dotDiameter,
            height: dotDiameter
        )
        let dotColor = previewColor?.nsColor ?? .white
        dotColor.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        if previewColor == nil || previewColor == .white || previewColor == .charcoal {
            let borderColor: NSColor = previewColor == .charcoal
                ? NSColor.white.withAlphaComponent(0.4)
                : NSColor.black.withAlphaComponent(0.22)
            borderColor.setStroke()
            let dotStroke = NSBezierPath(ovalIn: dotRect.insetBy(dx: 0.4, dy: 0.4))
            dotStroke.lineWidth = 0.8
            dotStroke.stroke()
        }
    }
}

internal final class ModePillButton: HoverButton {
    private static let pillFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    let mosaicMode: MosaicMode
    var isChosen = false {
        didSet {
            guard oldValue != isChosen else { return }
            updateVisuals()
        }
    }

    init(mode: MosaicMode) {
        self.mosaicMode = mode
        super.init(frame: .zero)
        title = mode.label
        font = Self.pillFont
        isBordered = false
        toolTip = mode.tooltip
        setAccessibilityRole(.button)
        setAccessibilityLabel(mode.label)
        setAccessibilityHelp(mode.tooltip)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 56),
            heightAnchor.constraint(equalToConstant: 24),
        ])
        updateVisuals()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func updateVisuals() {
        setAccessibilityValue(isChosen
            ? CCXL10n.text("Selected", zh: "已选中")
            : CCXL10n.text("Not selected", zh: "未选中"))
        let color: NSColor = isChosen ? .white : NSColor.white.withAlphaComponent(0.75)
        attributedTitle = NSAttributedString(
            string: mosaicMode.label,
            attributes: [.font: Self.pillFont, .foregroundColor: color]
        )
        if isChosen {
            layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.88).cgColor
        } else if isHovering {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}

internal final class ToolbarDragHandleView: NSView {
    var onMouseDown: ((NSEvent) -> Void)?
    var onMouseDragged: ((NSEvent) -> Void)?
    var onMouseUp: ((NSEvent) -> Void)?

    var isHovering = false {
        didSet {
            guard oldValue != isHovering else { return }
            needsDisplay = true
        }
    }

    var isDragging = false {
        didSet {
            guard oldValue != isDragging else { return }
            needsDisplay = true
        }
    }

    private var hoverArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        toolTip = CCXL10n.text("Drag to move toolbar (double-click to reset)", zh: "拖动移动工具栏（双击重置位置）")
        setAccessibilityLabel(CCXL10n.text("Move Annotation Toolbar", zh: "移动标注工具栏"))
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 16),
            heightAnchor.constraint(equalToConstant: 30),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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

    override func viewDidHide() {
        super.viewDidHide()
        isHovering = false
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
    }

    override func mouseDown(with event: NSEvent) {
        onMouseDown?(event)
    }

    override func mouseDragged(with event: NSEvent) {
        onMouseDragged?(event)
    }

    override func mouseUp(with event: NSEvent) {
        onMouseUp?(event)
    }

    override func rightMouseDown(with event: NSEvent) {}

    override func draw(_ dirtyRect: NSRect) {
        if isDragging || isHovering {
            let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 2), xRadius: 6, yRadius: 6)
            let alpha: CGFloat = isDragging ? 0.18 : 0.12
            NSColor.white.withAlphaComponent(alpha).setFill()
            bg.fill()
        }

        let dotAlpha: CGFloat = isDragging ? 0.95 : (isHovering ? 0.75 : 0.38)
        NSColor.white.withAlphaComponent(dotAlpha).setFill()

        let dotDiameter: CGFloat = 2.4
        let radius = dotDiameter / 2
        let horizontalSpacing: CGFloat = 4.4
        let verticalSpacing: CGFloat = 4.8

        for col in 0..<2 {
            let cx = bounds.midX + (CGFloat(col) - 0.5) * horizontalSpacing
            for row in 0..<3 {
                let cy = bounds.midY + (CGFloat(row) - 1) * verticalSpacing
                let dotRect = CGRect(x: cx - radius, y: cy - radius, width: dotDiameter, height: dotDiameter)
                NSBezierPath(ovalIn: dotRect).fill()
            }
        }
    }
}
