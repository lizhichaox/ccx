import AppKit
import CCXCore
import Foundation
import QuartzCore

// MARK: - HUD Chrome Helpers

@MainActor
enum RecordingHUDChrome {
    static func makeGlassSurface(contentView: NSView, cornerRadius: CGFloat) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = cornerRadius
            glass.style = .regular
            // Clip the glass layer to the panel's continuous rounded silhouette so
            // Liquid Glass backdrop layers cannot leak alpha into square window
            // corners and produce rectangular WindowServer shadow edges.
            glass.wantsLayer = true
            glass.layer?.cornerRadius = cornerRadius
            glass.layer?.cornerCurve = .continuous
            glass.layer?.masksToBounds = true
            contentView.autoresizingMask = [.width, .height]
            glass.contentView = contentView
            return glass
        }
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        contentView.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(contentView)
        NSLayoutConstraint.activate([
            contentView.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            contentView.topAnchor.constraint(equalTo: effect.topAnchor),
            contentView.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        return effect
    }

    static func makeDivider() -> NSView {
        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.setContentHuggingPriority(.required, for: .horizontal)
        wrapper.setContentCompressionResistancePriority(.required, for: .horizontal)
        let line = NSView()
        line.wantsLayer = true
        line.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        line.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(line)
        NSLayoutConstraint.activate([
            wrapper.widthAnchor.constraint(equalToConstant: 9),
            wrapper.heightAnchor.constraint(equalToConstant: 20),
            line.centerXAnchor.constraint(equalTo: wrapper.centerXAnchor),
            line.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor),
            line.widthAnchor.constraint(equalToConstant: 1),
            line.heightAnchor.constraint(equalToConstant: 18),
        ])
        return wrapper
    }
}

// MARK: - HUD Button Controls

@MainActor
class HUDHoverButton: NSButton {
    var isHovering = false {
        didSet {
            guard oldValue != isHovering else { return }
            updateAppearance()
        }
    }
    private var hoverArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }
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

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }
    func updateAppearance() {}
}

@MainActor
final class FormatSegmentedControl: NSView {
    var onSelectFormat: ((RecordingFormat) -> Void)?

    var selectedFormat: RecordingFormat = .mp4 {
        didSet {
            for (format, button) in segmentButtons {
                button.isChosen = (format == selectedFormat)
            }
        }
    }

    private var segmentButtons: [RecordingFormat: FormatSegmentButton] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        stack.translatesAutoresizingMaskIntoConstraints = false

        for format in RecordingFormat.allCases {
            let button = FormatSegmentButton(format: format) { [weak self] selected in
                self?.onSelectFormat?(selected)
            }
            segmentButtons[format] = button
            stack.addArrangedSubview(button)
        }

        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

private final class FormatSegmentButton: HUDHoverButton {
    private let format: RecordingFormat
    private let handler: (RecordingFormat) -> Void
    var isChosen = false {
        didSet {
            guard oldValue != isChosen else { return }
            updateAppearance()
        }
    }

    init(format: RecordingFormat, handler: @escaping (RecordingFormat) -> Void) {
        self.format = format
        self.handler = handler
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        toolTip = "\(format.label) (\(format.detailDescription))"
        target = self
        action = #selector(pressed)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 40),
            heightAnchor.constraint(equalToConstant: 26),
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func pressed() { handler(format) }

    override func updateAppearance() {
        let textColor: NSColor = isChosen ? .white : NSColor.white.withAlphaComponent(0.72)
        attributedTitle = NSAttributedString(
            string: format.label,
            attributes: [.font: NSFont.systemFont(ofSize: 11, weight: isChosen ? .bold : .semibold), .foregroundColor: textColor]
        )
        if isChosen {
            layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.90).cgColor
        } else if isHovering {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}

@MainActor
final class FPSPickerControl: NSView {
    var onSelectFPS: ((Int) -> Void)?

    private(set) var currentFormat: RecordingFormat = .mp4
    private(set) var selectedFPS: Int = RecordingFormat.mp4.targetFPS
    var currentOptions: [Int] { currentFormat.availableFPSOptions }
    var displayText: String { fpsLabel.stringValue }

    private let fpsLabel = NSTextField(labelWithString: "60 fps")
    private let chevronView = NSImageView()
    private var isHovering = false {
        didSet {
            guard oldValue != isHovering else { return }
            updateAppearance()
        }
    }
    private(set) var isMenuOpen = false {
        didSet {
            guard oldValue != isMenuOpen else { return }
            updateAppearance()
        }
    }
    private var hoverArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        let frameRateTitle = CCXL10n.text("Frame Rate", zh: "帧率")
        toolTip = frameRateTitle
        setAccessibilityElement(true)
        setAccessibilityRole(.popUpButton)
        setAccessibilityLabel(frameRateTitle)
        setAccessibilityValue("60 fps")

        fpsLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        fpsLabel.textColor = .white
        fpsLabel.setContentHuggingPriority(.required, for: .horizontal)
        fpsLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let chevronConfig = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        chevronView.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: frameRateTitle)?
            .withSymbolConfiguration(chevronConfig)
        chevronView.contentTintColor = NSColor.white.withAlphaComponent(0.65)
        chevronView.imageScaling = .scaleNone
        chevronView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            chevronView.widthAnchor.constraint(equalToConstant: 10),
            chevronView.heightAnchor.constraint(equalToConstant: 14),
        ])

        let stack = NSStackView(views: [fpsLabel, chevronView])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 9, bottom: 0, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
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

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    override func mouseDown(with event: NSEvent) {
        let menu = NSMenu(title: CCXL10n.text("Frame Rate", zh: "帧率"))
        menu.appearance = NSAppearance(named: .darkAqua)
        for fps in currentFormat.availableFPSOptions {
            let item = NSMenuItem(
                title: currentFormat.fpsOptionDescription(for: fps),
                action: #selector(fpsItemChosen(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = fps
            item.state = (fps == selectedFPS) ? .on : .off
            menu.addItem(item)
        }
        isMenuOpen = true
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: self)
        isMenuOpen = false
    }

    @objc private func fpsItemChosen(_ sender: NSMenuItem) {
        guard let fps = sender.representedObject as? Int else { return }
        onSelectFPS?(fps)
    }

    func update(format: RecordingFormat, selectedFPS: Int) {
        self.currentFormat = format
        self.selectedFPS = selectedFPS
        fpsLabel.stringValue = "\(selectedFPS) fps"
        let desc = currentFormat.fpsOptionDescription(for: selectedFPS)
        toolTip = CCXL10n.text("Frame Rate: \(desc)", zh: "帧率：\(desc)")
        setAccessibilityValue(fpsLabel.stringValue)
        invalidateIntrinsicContentSize()
    }

    private func updateAppearance() {
        let bgAlpha: CGFloat = isMenuOpen ? 0.22 : (isHovering ? 0.16 : 0.08)
        layer?.backgroundColor = NSColor.white.withAlphaComponent(bgAlpha).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(isMenuOpen || isHovering ? 0.20 : 0.10).cgColor
    }
}

final class HUDIconToggleButton: HUDHoverButton {
    var onTap: (() -> Void)?
    private var activeSymbol: String
    private var inactiveSymbol: String
    private var activeTint: NSColor
    private var renderedSymbolName: String?

    var isActive = false {
        didSet {
            guard oldValue != isActive else { return }
            updateAppearance()
        }
    }

    override var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else { return }
            updateAppearance()
        }
    }

    init(activeSymbol: String, inactiveSymbol: String, activeTint: NSColor) {
        self.activeSymbol = activeSymbol
        self.inactiveSymbol = inactiveSymbol
        self.activeTint = activeTint
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        target = self
        action = #selector(pressed)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 30),
            heightAnchor.constraint(equalToConstant: 30),
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(symbol: String, tint: NSColor, tooltip: String, isActive: Bool) {
        guard self.activeSymbol != symbol
            || self.inactiveSymbol != symbol
            || self.activeTint != tint
            || self.toolTip != tooltip
            || self.isActive != isActive
        else { return }
        self.activeSymbol = symbol
        self.inactiveSymbol = symbol
        self.activeTint = tint
        self.toolTip = tooltip
        if self.isActive != isActive {
            self.isActive = isActive
        } else {
            updateAppearance()
        }
    }

    @objc private func pressed() { onTap?() }

    override func updateAppearance() {
        let activeOn = isEnabled && isActive
        let symbolName = activeOn ? activeSymbol : inactiveSymbol
        if renderedSymbolName != symbolName {
            renderedSymbolName = symbolName
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            image = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?
                .withSymbolConfiguration(config)
        }
        setAccessibilityLabel(toolTip)
        let fg: NSColor = activeOn ? activeTint : NSColor.white.withAlphaComponent(0.50)
        contentTintColor = fg
        alphaValue = isEnabled ? 1.0 : 0.30
        if activeOn {
            let baseAlpha: CGFloat = activeTint == .white ? (isHovering ? 0.24 : 0.18) : (isHovering ? 0.30 : 0.20)
            layer?.backgroundColor = activeTint.withAlphaComponent(baseAlpha).cgColor
        } else if isHovering && isEnabled {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        } else {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        }
    }
}

final class PrimaryPillButton: HUDHoverButton {
    private let handler: () -> Void
    private let pillColor: NSColor

    init(symbol: String, title: String, backgroundColor: NSColor, tooltip: String, handler: @escaping () -> Void) {
        self.pillColor = backgroundColor
        self.handler = handler
        super.init(frame: .zero)
        let config = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(config)
        contentTintColor = .white
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageLeading
        imageHugsTitle = true
        imageScaling = .scaleNone
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        toolTip = tooltip
        target = self
        action = #selector(pressed)
        attributedTitle = NSAttributedString(
            string: title,
            attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.white]
        )
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: max(68, ceil(base.width) + 22), height: 30)
    }

    @objc private func pressed() { handler() }

    override func updateAppearance() {
        layer?.backgroundColor = pillColor.withAlphaComponent(isHovering ? 1.0 : 0.90).cgColor
    }
}

final class HUDIconOnlyButton: HUDHoverButton {
    private let handler: () -> Void

    init(symbol: String, tooltip: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(frame: .zero)
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(config)
        contentTintColor = .white
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        toolTip = tooltip
        target = self
        action = #selector(pressed)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 30),
            heightAnchor.constraint(equalToConstant: 30),
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func pressed() { handler() }

    override func updateAppearance() {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovering ? 0.20 : 0.08).cgColor
    }
}

final class CloseIconButton: HUDHoverButton {
    private let handler: () -> Void

    init(tooltip: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(frame: .zero)
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        image = NSImage(systemSymbolName: "xmark", accessibilityDescription: tooltip)?
            .withSymbolConfiguration(config)
        contentTintColor = NSColor.white.withAlphaComponent(0.78)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        toolTip = tooltip
        target = self
        action = #selector(pressed)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 30),
            heightAnchor.constraint(equalToConstant: 30),
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func pressed() { handler() }

    override func updateAppearance() {
        if isHovering {
            contentTintColor = .systemRed
            layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.18).cgColor
        } else {
            contentTintColor = NSColor.white.withAlphaComponent(0.78)
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        }
    }
}

@MainActor
final class ArrowCursorContainerView: NSView {
    private var cursorArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let cursorArea { removeTrackingArea(cursorArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        cursorArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }
}
