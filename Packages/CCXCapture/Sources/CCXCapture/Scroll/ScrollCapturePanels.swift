import AppKit
import CCXCore
import QuartzCore

enum ScrollCaptureVisualAccent: Equatable {
    case active
    case autoScroll
    case warning

    var nsColor: NSColor {
        switch self {
        case .active: .systemMint
        case .autoScroll: .systemCyan
        case .warning: .systemOrange
        }
    }
}

@MainActor
final class ScrollCaptureFramePanel: NSPanel {
    private let frameView = ScrollBorderView()

    init(captureRect: CGRect) {
        let outsetRect = captureRect.insetBy(dx: -4, dy: -4)
        super.init(
            contentRect: outsetRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .statusBar
        ignoresMouseEvents = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        sharingType = .none
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        contentView = frameView
        setFrame(outsetRect, display: true)
    }

    func setAccent(_ accent: ScrollCaptureVisualAccent) {
        frameView.accent = accent
    }
}

/// GPU-composited border-only view with zero software backing store allocation.
@MainActor
private final class ScrollBorderView: NSView {
    private let borderLayer = CALayer()
    var accent: ScrollCaptureVisualAccent = .active {
        didSet {
            guard accent != oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            borderLayer.borderColor = accent.nsColor.cgColor
            CATransaction.commit()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = nil
        borderLayer.backgroundColor = nil
        borderLayer.borderWidth = 2.5
        borderLayer.cornerRadius = 6
        borderLayer.cornerCurve = .continuous
        borderLayer.borderColor = accent.nsColor.cgColor
        layer?.addSublayer(borderLayer)
        updateLayerContentsScale()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isOpaque: Bool { false }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerContentsScale()
    }

    private func updateLayerContentsScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        layer?.contentsScale = scale
        borderLayer.contentsScale = scale
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.frame = bounds.insetBy(dx: 0.75, dy: 0.75)
        CATransaction.commit()
    }
}

@MainActor
internal final class ScrollCaptureHUDPanel: NSPanel, NSWindowDelegate {
    private static let panelHeight: CGFloat = 44
    private static let cornerRadius: CGFloat = 14
    private static let controlHeight: CGFloat = 30

    var onToggleAutoScroll: (() -> Void)?
    var onOCR: (() -> Void)?
    var onPin: (() -> Void)?
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onCancel: (() -> Void)?

    private(set) var lastHeightPixels = 0

    var hudContentBounds: CGRect {
        innerContainer.bounds
    }

    var hudControlFrames: [CGRect] {
        controlViewsForTesting.map { view in
            view.convert(view.bounds, to: innerContainer)
        }
    }

    private let captureRect: CGRect
    private let visibleFrame: CGRect
    private var hasCustomPosition = false
    private var isProgrammaticFrameUpdate = false
    private var lastStatusText: String?
    private var lastAccent: ScrollCaptureVisualAccent?
    private var lastIsRunning: Bool?
    private var lastIsAtHeightLimit: Bool?
    private var lastNeedsAccessibility: Bool?
    private var lastSizeTextLength = 0

    private let innerContainer = NSView()
    private let rootStack = NSStackView()
    private let dotView = NSView()
    private let sizeLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let textStack = NSStackView()
    private let autoButton = ScrollAutoPillButton()
    private let divider = CCXLiquidGlassSurface.makeHairlineDivider(height: 18, wrapperWidth: 1, wrapperHeight: 18)
    private var finishActionButtons: [ScrollHUDIconButton] = []
    private var iconButtonsForTesting: [ScrollHUDIconButton] = []
    private var controlViewsForTesting: [NSView] = []

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    internal private(set) var makeKeyCallCountForTesting = 0

    override func makeKey() {
        makeKeyCallCountForTesting += 1
        super.makeKey()
    }

    private static func sanitizedWindowRect(_ rect: CGRect, fallback: CGRect) -> CGRect {
        let maxCoord: CGFloat = 1_000_000
        guard !rect.isNull, !rect.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.maxX.isFinite, rect.maxY.isFinite
        else { return fallback }
        let normalized = rect.standardized
        guard normalized.width > 0, normalized.height > 0,
              abs(normalized.origin.x) <= maxCoord,
              abs(normalized.origin.y) <= maxCoord,
              normalized.width <= maxCoord,
              normalized.height <= maxCoord
        else { return fallback }
        return normalized
    }

    init(captureRect: CGRect, visibleFrame: CGRect) {
        let safeVisible = Self.sanitizedWindowRect(
            visibleFrame,
            fallback: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        let safeCapture = Self.sanitizedWindowRect(captureRect, fallback: safeVisible)
        self.captureRect = safeCapture
        self.visibleFrame = safeVisible

        let initialSize = CGSize(width: 360, height: Self.panelHeight)
        let initialFrame = CGRect(origin: safeVisible.origin, size: initialSize)
        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        sharingType = .none
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        appearance = NSAppearance(named: .darkAqua)
        delegate = self

        setUpControls()
        let surface = CCXLiquidGlassSurface.makeBackgroundView(
            cornerRadius: Self.cornerRadius,
            tintColor: NSColor(white: 0.09, alpha: 0.78),
            contentView: innerContainer
        )
        surface.appearance = NSAppearance(named: .darkAqua)
        surface.layer?.borderWidth = 0.75
        surface.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        contentView = surface
        initialFirstResponder = nil

        let maxDim = CGFloat(ScrollFrameBuffer.maxFrameDimension)
        let initialWidth = captureRect.width.isFinite
            ? Int(min(max(captureRect.width.rounded(), 1), maxDim))
            : 1
        let initialHeight = captureRect.height.isFinite
            ? Int(min(max(captureRect.height.rounded(), 1), maxDim))
            : 1
        let initialSizeText = "\(initialWidth) × \(initialHeight)"
        sizeLabel.stringValue = initialSizeText
        lastSizeTextLength = initialSizeText.count
        updateAutoScroll(isRunning: false, status: CCXL10n.text("Scroll down", zh: "向下滚动"), accent: .active)
    }

    func windowDidMove(_ notification: Notification) {
        guard !isProgrammaticFrameUpdate else { return }
        hasCustomPosition = true
    }

    func updateMetrics(
        width: Int,
        height: Int,
        status: String,
        accent: ScrollCaptureVisualAccent,
        isAutoScrolling: Bool,
        isAtHeightLimit: Bool = false
    ) {
        lastHeightPixels = height
        let sizeText = "\(width) × \(height)"
        let sizeLengthChanged = sizeText.count != lastSizeTextLength
        if sizeLabel.stringValue != sizeText {
            sizeLabel.stringValue = sizeText
            lastSizeTextLength = sizeText.count
        }
        updateAutoScroll(
            isRunning: isAutoScrolling,
            status: status,
            accent: accent,
            isAtHeightLimit: isAtHeightLimit,
            forceLayout: sizeLengthChanged
        )
    }

    func updateAutoScroll(
        isRunning: Bool,
        status: String,
        accent: ScrollCaptureVisualAccent,
        isAtHeightLimit: Bool = false,
        forceLayout: Bool = false
    ) {
        let needsAccessibility = !isRunning && !isAtHeightLimit && Self.isNeedsAccessibilityStatus(status)
        let statusChanged = lastStatusText != status
        let accentChanged = lastAccent != accent
        let runningChanged = lastIsRunning != isRunning
        let limitChanged = lastIsAtHeightLimit != isAtHeightLimit
        let needsAccessibilityChanged = lastNeedsAccessibility != needsAccessibility

        if accentChanged {
            lastAccent = accent
            dotView.layer?.backgroundColor = accent.nsColor.cgColor
            switch accent {
            case .active:
                statusLabel.textColor = NSColor.white.withAlphaComponent(0.74)
            case .autoScroll:
                statusLabel.textColor = .systemCyan
            case .warning:
                statusLabel.textColor = .systemOrange
            }
        }
        if statusChanged {
            lastStatusText = status
            statusLabel.stringValue = status
            statusLabel.toolTip = Self.statusTooltip(for: status)
            statusLabel.setAccessibilityValue(status)
        }
        if runningChanged {
            lastIsRunning = isRunning
            autoButton.setRunning(isRunning)
        }
        if limitChanged {
            lastIsAtHeightLimit = isAtHeightLimit
            autoButton.setAtHeightLimit(isAtHeightLimit)
        }
        if needsAccessibilityChanged {
            lastNeedsAccessibility = needsAccessibility
            autoButton.setNeedsAccessibility(needsAccessibility)
        }
        if forceLayout || statusChanged || runningChanged || needsAccessibilityChanged {
            resizeToFit()
        }
    }

    func showFinalizing(status: String) {
        updateAutoScroll(
            isRunning: false,
            status: status,
            accent: .active,
            isAtHeightLimit: false,
            forceLayout: true
        )
        autoButton.setFinalizingDisabled(true)
        for button in finishActionButtons {
            button.isEnabled = false
        }
    }

    internal var isAutoScrollButtonEnabledForTesting: Bool { autoButton.isEnabled }
    internal var statusLabelToolTipForTesting: String? { statusLabel.toolTip }
    internal var statusLabelTextForTesting: String { statusLabel.stringValue }
    internal var autoButtonForTesting: ScrollAutoPillButton { autoButton }
    internal var actionButtonsForTesting: [ScrollHUDIconButton] { iconButtonsForTesting }

    private static func isNeedsAccessibilityStatus(_ status: String) -> Bool {
        let needsAXStatus = CCXL10n.text("Needs Accessibility", zh: "需要辅助功能")
        return status == needsAXStatus || status == "Needs Accessibility" || status == "需要辅助功能"
    }

    private static func statusTooltip(for status: String) -> String? {
        if isNeedsAccessibilityStatus(status) {
            return CCXL10n.text(
                "Enable Accessibility for CCX in System Settings to use Auto-Scroll, or scroll manually.",
                zh: "请在系统设置中为 CCX 开启辅助功能以使用自动滚动，或手动滚动。"
            )
        }
        let scrollSlowerStatus = CCXL10n.text("Scroll slower", zh: "请放慢滚动")
        if status == scrollSlowerStatus || status == "Scroll slower" {
            return CCXL10n.text(
                "Scroll downward more slowly so consecutive frames overlap cleanly.",
                zh: "请放慢向下滚动速度，确保相邻画面有足够重叠以便拼接。"
            )
        }
        let reachedBottomStatus = CCXL10n.text("Reached bottom", zh: "已到底部")
        if status == reachedBottomStatus || status == "Reached bottom" {
            return CCXL10n.text(
                "Auto-Scroll stopped at the bottom. Press Return to Pin, ⌘S to Save, or ⌘C to Copy.",
                zh: "自动滚动已到达页面底部。按 Return 贴图、⌘S 保存或 ⌘C 拷贝。"
            )
        }
        let maxHeightStatus = CCXL10n.text("Max height", zh: "已达最大高度")
        if status == maxHeightStatus || status == "Max height" {
            return CCXL10n.text(
                "Reached memory-safe capture height ceiling. Pin, Save, or Copy the stitched capture.",
                zh: "已达到内存安全的最大高度上限，请贴图、保存或拷贝当前结果。"
            )
        }
        return nil
    }

    private func resizeToFit() {
        innerContainer.layoutSubtreeIfNeeded()
        let fitting = rootStack.fittingSize
        let safeVisibleWidth = visibleFrame.width.isFinite ? visibleFrame.width : 1440
        let maxAllowedWidth = max(260, safeVisibleWidth - 16)
        let targetWidth = min(maxAllowedWidth, ceil(max(fitting.width, 320)))
        let targetSize = CGSize(width: targetWidth, height: Self.panelHeight)
        let origin = desiredOrigin(for: targetSize)
        let targetFrame = CGRect(origin: origin, size: targetSize)

        guard targetFrame != frame else { return }
        let previousSize = frame.size
        isProgrammaticFrameUpdate = true
        setFrame(targetFrame, display: true)
        let updatedSize = frame.size
        if abs(updatedSize.width - previousSize.width) >= 0.5
            || abs(updatedSize.height - previousSize.height) >= 0.5 {
            invalidateShadow()
        }
        isProgrammaticFrameUpdate = false
        contentView?.frame = CGRect(origin: .zero, size: targetSize)
        innerContainer.frame = CGRect(origin: .zero, size: targetSize)
        innerContainer.layoutSubtreeIfNeeded()
    }

    private func desiredOrigin(for size: CGSize) -> CGPoint {
        let safeVisible = (!visibleFrame.isNull && !visibleFrame.isInfinite
            && visibleFrame.origin.x.isFinite && visibleFrame.origin.y.isFinite
            && visibleFrame.size.width.isFinite && visibleFrame.size.height.isFinite)
            ? visibleFrame.standardized
            : CGRect(x: 0, y: 0, width: 1440, height: 900)
        let safeCapture = (!captureRect.isNull && !captureRect.isInfinite
            && captureRect.origin.x.isFinite && captureRect.origin.y.isFinite
            && captureRect.size.width.isFinite && captureRect.size.height.isFinite
            && captureRect.maxX.isFinite && captureRect.maxY.isFinite)
            ? captureRect.standardized
            : safeVisible

        let minX = safeVisible.minX + 8
        let maxX = max(minX, safeVisible.maxX - size.width - 8)
        let minY = safeVisible.minY + 6
        let maxY = max(minY, safeVisible.maxY - size.height - 6)

        if hasCustomPosition {
            let centeredX = frame.midX - size.width * 0.5
            return CGPoint(
                x: min(max(centeredX, minX), maxX),
                y: min(max(frame.minY, minY), maxY)
            )
        }

        let gap: CGFloat = 10
        var y = safeCapture.minY - gap - size.height
        if y < minY {
            let aboveY = safeCapture.maxY + gap
            y = (aboveY + size.height <= safeVisible.maxY - 6) ? aboveY : (safeVisible.minY + 14)
        }
        let x = safeCapture.midX - size.width * 0.5
        return CGPoint(
            x: min(max(x, minX), maxX),
            y: min(max(y, minY), maxY)
        )
    }

    private func setUpControls() {
        innerContainer.autoresizingMask = [.width, .height]

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 4
        dotView.layer?.backgroundColor = NSColor.systemMint.cgColor
        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.setContentHuggingPriority(.required, for: .horizontal)
        dotView.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            dotView.widthAnchor.constraint(equalToConstant: 8),
            dotView.heightAnchor.constraint(equalToConstant: 8),
        ])

        sizeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        sizeLabel.textColor = .white
        sizeLabel.lineBreakMode = .byTruncatingTail
        sizeLabel.setContentHuggingPriority(.required, for: .horizontal)
        sizeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        statusLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.74)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.addArrangedSubview(sizeLabel)
        textStack.addArrangedSubview(statusLabel)
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.setContentHuggingPriority(.required, for: .horizontal)
        textStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        textStack.widthAnchor.constraint(greaterThanOrEqualToConstant: 84).isActive = true

        autoButton.target = self
        autoButton.action = #selector(autoPressed)
        autoButton.translatesAutoresizingMaskIntoConstraints = false
        autoButton.heightAnchor.constraint(equalToConstant: Self.controlHeight).isActive = true

        divider.setContentHuggingPriority(.required, for: .horizontal)
        divider.setContentCompressionResistancePriority(.required, for: .horizontal)

        let ocrBtn = ScrollHUDIconButton(
            symbol: "text.viewfinder",
            tint: .systemCyan,
            tip: CCXL10n.text("Copy Text (OCR) (T)", zh: "识别文字 (OCR) (T)"),
            accessibilityLabel: CCXL10n.text("Copy Text (OCR)", zh: "识别文字 (OCR)"),
            target: self,
            action: #selector(ocrPressed)
        )
        let pinBtn = ScrollHUDIconButton(
            symbol: "pin",
            tint: .systemGreen,
            tip: CCXL10n.text("Pin (Return)", zh: "贴图 (Return)"),
            accessibilityLabel: CCXL10n.text("Pin", zh: "贴图"),
            target: self,
            action: #selector(pinPressed)
        )
        let copyBtn = ScrollHUDIconButton(
            symbol: "doc.on.doc",
            tint: .white,
            tip: CCXL10n.text("Copy (⌘C)", zh: "拷贝 (⌘C)"),
            accessibilityLabel: CCXL10n.text("Copy", zh: "拷贝"),
            target: self,
            action: #selector(copyPressed)
        )
        let saveBtn = ScrollHUDIconButton(
            symbol: "square.and.arrow.down",
            tint: .white,
            tip: CCXL10n.text("Save PNG (⌘S)", zh: "保存 PNG (⌘S)"),
            accessibilityLabel: CCXL10n.text("Save PNG", zh: "保存 PNG"),
            target: self,
            action: #selector(savePressed)
        )
        let cancelBtn = ScrollHUDIconButton(
            symbol: "xmark",
            tint: .systemRed,
            hoverTint: NSColor.systemRed.withAlphaComponent(0.22),
            tip: CCXL10n.text("Cancel (Esc)", zh: "取消 (Esc)"),
            accessibilityLabel: CCXL10n.text("Cancel", zh: "取消"),
            target: self,
            action: #selector(cancelPressed)
        )

        finishActionButtons = [ocrBtn, saveBtn, pinBtn, copyBtn]
        iconButtonsForTesting = [ocrBtn, saveBtn, pinBtn, copyBtn, cancelBtn]

        let controls: [NSView] = [
            dotView,
            textStack,
            autoButton,
            divider,
            ocrBtn,
            saveBtn,
            pinBtn,
            copyBtn,
            cancelBtn,
        ]
        controlViewsForTesting = controls

        for view in controls {
            rootStack.addArrangedSubview(view)
        }
        rootStack.orientation = .horizontal
        rootStack.alignment = .centerY
        rootStack.spacing = 4
        rootStack.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 10)
        rootStack.setCustomSpacing(8, after: dotView)
        rootStack.setCustomSpacing(10, after: textStack)
        rootStack.setCustomSpacing(8, after: autoButton)
        rootStack.setCustomSpacing(8, after: divider)
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        innerContainer.addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: innerContainer.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: innerContainer.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: innerContainer.topAnchor),
            rootStack.bottomAnchor.constraint(equalTo: innerContainer.bottomAnchor),
        ])
    }

    @objc private func autoPressed() { onToggleAutoScroll?() }
    @objc private func ocrPressed() { onOCR?() }
    @objc private func pinPressed() { onPin?() }
    @objc private func copyPressed() { onCopy?() }
    @objc private func savePressed() { onSave?() }
    @objc private func cancelPressed() { onCancel?() }
}

@MainActor
final class ScrollCapturePreviewPanel: NSPanel {
    private static let panelWidth: CGFloat = 132
    private let maxPanelHeight: CGFloat
    private let imageView = NSImageView()
    private let badgeLabel = NSTextField(labelWithString: "1.0×")

    static func makeIfRoom(
        captureRect: CGRect,
        visibleFrame: CGRect,
        scale: CGFloat
    ) -> ScrollCapturePreviewPanel? {
        let maxCoord: CGFloat = 1_000_000
        guard !captureRect.isNull, !captureRect.isInfinite,
              !visibleFrame.isNull, !visibleFrame.isInfinite,
              captureRect.origin.x.isFinite, captureRect.origin.y.isFinite,
              captureRect.size.width.isFinite, captureRect.size.height.isFinite,
              captureRect.maxX.isFinite, captureRect.maxY.isFinite,
              visibleFrame.origin.x.isFinite, visibleFrame.origin.y.isFinite,
              visibleFrame.size.width.isFinite, visibleFrame.size.height.isFinite,
              visibleFrame.maxX.isFinite, visibleFrame.maxY.isFinite
        else { return nil }
        let safeCapture = captureRect.standardized
        let safeVisible = visibleFrame.standardized
        guard safeCapture.width > 0, safeCapture.height > 0,
              safeVisible.width > panelWidth + 24, safeVisible.height > 144,
              abs(safeVisible.minX) <= maxCoord, abs(safeVisible.minY) <= maxCoord,
              abs(safeCapture.minX) <= maxCoord, abs(safeCapture.minY) <= maxCoord,
              safeVisible.width <= maxCoord, safeVisible.height <= maxCoord,
              safeCapture.width <= maxCoord, safeCapture.height <= maxCoord
        else { return nil }

        let gap: CGFloat = 12
        let neededWidth = panelWidth + gap
        let rightSpace = safeVisible.maxX - safeCapture.maxX
        let leftSpace = safeCapture.minX - safeVisible.minX

        let x: CGFloat
        if rightSpace >= neededWidth {
            x = safeCapture.maxX + gap
        } else if leftSpace >= neededWidth {
            x = safeCapture.minX - gap - panelWidth
        } else {
            return nil
        }

        let maxPanelHeight = min(max(safeCapture.height, 200), min(420, safeVisible.height - 24))
        let initialHeight = min(maxPanelHeight, max(120, safeCapture.height))
        let y = min(max(safeCapture.maxY - initialHeight, safeVisible.minY + 12), safeVisible.maxY - initialHeight - 12)
        return ScrollCapturePreviewPanel(
            frame: CGRect(x: x, y: y, width: panelWidth, height: initialHeight),
            maxPanelHeight: maxPanelHeight,
            anchorMaxY: min(safeCapture.maxY, safeVisible.maxY - 12),
            minVisibleY: safeVisible.minY + 12
        )
    }

    private let anchorMaxY: CGFloat
    private let minVisibleY: CGFloat
    private var lastShadowSize: CGSize
    internal private(set) var shadowInvalidationCountForTesting = 0

    private init(
        frame: CGRect,
        maxPanelHeight: CGFloat,
        anchorMaxY: CGFloat,
        minVisibleY: CGFloat
    ) {
        self.maxPanelHeight = maxPanelHeight
        self.anchorMaxY = anchorMaxY
        self.minVisibleY = minVisibleY
        self.lastShadowSize = frame.size
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .statusBar
        ignoresMouseEvents = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        sharingType = .none
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        appearance = NSAppearance(named: .darkAqua)

        let container = NSView(frame: CGRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.88).cgColor
        container.layer?.cornerRadius = 10
        container.layer?.cornerCurve = .continuous
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        container.layer?.masksToBounds = true

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignBottom
        imageView.translatesAutoresizingMaskIntoConstraints = false
        // Prevent tall preview bitmaps' intrinsic image size from overriding the panel's maxPanelHeight
        // constraint and forcing frame resize + shadow invalidation thrashing at 12 Hz.
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        container.addSubview(imageView)

        badgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        badgeLabel.textColor = .white
        badgeLabel.alignment = .center
        badgeLabel.drawsBackground = true
        badgeLabel.backgroundColor = NSColor.black.withAlphaComponent(0.72)
        badgeLabel.wantsLayer = true
        badgeLabel.layer?.cornerRadius = 5
        badgeLabel.layer?.cornerCurve = .continuous
        badgeLabel.layer?.masksToBounds = true
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(badgeLabel)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            imageView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -4),
            imageView.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            imageView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4),

            badgeLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            badgeLabel.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
            badgeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
        ])

        contentView = container
        setFrame(frame, display: true)
        lastShadowSize = self.frame.size
    }

    override func invalidateShadow() {
        shadowInvalidationCountForTesting += 1
        super.invalidateShadow()
    }

    func clearImage() {
        imageView.image = nil
    }

    func update(image: CGImage, heightRatio: CGFloat) {
        guard image.width > 0, image.height > 0 else { return }
        let safeRatio = heightRatio.isFinite ? max(1.0, heightRatio) : 1.0
        let imgSize = NSSize(width: image.width, height: image.height)
        imageView.image = NSImage(cgImage: image, size: imgSize)
        badgeLabel.stringValue = String(format: " %.1f× ", safeRatio)

        let aspect = CGFloat(image.height) / max(1, CGFloat(image.width))
        let desiredHeight = min(maxPanelHeight, max(120, (Self.panelWidth - 8) * aspect + 8))
        let current = frame
        if desiredHeight.isFinite, abs(current.height - desiredHeight) >= 2 {
            let newY = max(minVisibleY, anchorMaxY - desiredHeight)
            let previousSize = current.size
            setFrame(CGRect(x: current.minX, y: newY, width: Self.panelWidth, height: desiredHeight), display: true)
            let updatedSize = frame.size
            if abs(updatedSize.width - previousSize.width) >= 0.5
                || abs(updatedSize.height - previousSize.height) >= 0.5
                || abs(updatedSize.width - lastShadowSize.width) >= 0.5
                || abs(updatedSize.height - lastShadowSize.height) >= 0.5 {
                lastShadowSize = updatedSize
                invalidateShadow()
            }
        }
    }
}
