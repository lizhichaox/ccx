import AppKit
import CCXCore

/// Content view that renders images via GPU `CALayer`, live annotations via an overlay subview,
/// cards via cached CoreGraphics drawing, transient HUD, and routes mouse interactions.
final class PinContentView: NSView {
    struct PendingWindowDrag {
        let startScreenPoint: CGPoint
        let initialOrigin: CGPoint
        var didStartMoving: Bool
    }

    struct PrimaryClickRecord {
        let timestamp: TimeInterval
        let screenPoint: CGPoint
    }

    weak var panel: PinPanel?
    var mouseLocationProvider: () -> CGPoint = { NSEvent.mouseLocation }
    var visibleScreensProvider: () -> [CGRect] = { NSScreen.screens.map(\.visibleFrame) }
    var contextMenuEnabledForTesting = true
    var hoverToolbarButton: NSButton { ensureHoverToolbarControl() }
    var hoverCloseButton: NSButton { ensureHoverCloseControl() }
    var textSelectionViewForTesting: NSTextView? { textSelectionTextView }
    var borderLayerForTesting: CALayer { borderLayer }
    var annotationOverlayViewForTesting: NSView { annotationOverlayView }
    var clickThroughBadgeForTesting: NSView { ensureClickThroughBadge() }
    var hudViewForTesting: NSView { ensureHUDView() }
    var hasTransparentCornersForTesting: Bool { cachedCornerAnalysis.hasTransparentCorners }
    var contentOpacity: CGFloat {
        guard let state = panel?.state else { return 1.0 }
        return state.isClickThrough ? state.opacity : 1.0
    }

    private struct AccessibilityStateKey: Equatable {
        enum ContentKind: Equatable {
            case image
            case text
            case color(CCXColorSample)
        }

        let contentKind: ContentKind
        let isClickThrough: Bool
        let isThumbnail: Bool
        let isAnnotating: Bool
        let isTextSelectionActive: Bool
        let language: CCXLanguage
    }

    private let imageContainerLayer = CALayer()
    let imageLayer = CALayer()
    private let borderLayer = CALayer()
    let annotationOverlayView = PinAnnotationOverlayView(frame: .zero)
    var textSelectionScrollView: PinTextScrollView?
    var textSelectionTextView: PinSelectableTextView?
    var hoverToolbarControl: PinHoverCircleButton?
    var hoverCloseControl: PinHoverCircleButton?
    var clickThroughBadge: PinClickThroughBadgeView?
    var hudView: PinHUDView?

    private var lastAccessibilityStateKey: AccessibilityStateKey?
    private var didLayoutDuringProgrammaticFrame = false
    internal private(set) var accessibilityUpdateCountForTesting = 0
    internal private(set) var auxiliaryLayoutCountForTesting = 0

    var hudHideTask: Task<Void, Never>?
    var hudGeneration: UInt64 = 0
    var hoverTrackingArea: NSTrackingArea?
    var isPointerInside = false
    var pendingWindowDrag: PendingWindowDrag?
    var lastPrimaryClick: PrimaryClickRecord?
    var lastDoubleClickActionTimestamp: TimeInterval = 0
    var cachedAttributedText: NSAttributedString?
    var cachedTextAccessibilityPreview: String?
    var cachedCornerAnalysisImage: CGImage?
    var cachedCornerAnalysis: PinLayout.CornerAnalysis = .square
    var lastDirtyAnnotationCanvasRect: CGRect?
    var lastHUDText: String?

    let usesDirectDrawing: Bool

    init(frame frameRect: NSRect, usesDirectDrawing: Bool) {
        self.usesDirectDrawing = usesDirectDrawing
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay

        imageContainerLayer.masksToBounds = true
        imageContainerLayer.zPosition = 0
        imageContainerLayer.addSublayer(imageLayer)
        layer?.addSublayer(imageContainerLayer)

        annotationOverlayView.isHidden = true
        addSubview(annotationOverlayView)

        borderLayer.backgroundColor = NSColor.clear.cgColor
        borderLayer.zPosition = 30
        layer?.addSublayer(borderLayer)

        setAccessibilityElement(true)
        setAccessibilityHelp(
            CCXL10n.text(
                "Drag to move, scroll to zoom, double-click to annotate, right-click for options",
                zh: "拖动移动，滚轮缩放，双击标注，右键打开选项"
            )
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { false }
    // Image pins render via `imageLayer` sublayer only; returning `true` prevents AppKit from allocating
    // a full-window Retina `CABackingStore` (IOSurface) for `PinContentView.layer`.
    override var wantsUpdateLayer: Bool { !usesDirectDrawing }
    override func updateLayer() {}
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            hideHUD()
            resetInteractionState()
            clearTrackingAreas()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        cachedAttributedText = nil
        syncVisualState()
        if usesDirectDrawing {
            needsDisplay = true
        }
    }

    func beginProgrammaticFrameUpdate() {
        didLayoutDuringProgrammaticFrame = false
    }

    func refreshLocalization() {
        hoverToolbarControl?.updateLocalization()
        hoverCloseControl?.updateLocalization()
        syncVisualState(syncAuxiliaryLayout: true)
    }

    func consumeDidLayoutDuringProgrammaticFrame() -> Bool {
        defer { didLayoutDuringProgrammaticFrame = false }
        return didLayoutDuringProgrammaticFrame
    }

    override func layout() {
        super.layout()
        if !annotationOverlayView.isHidden, annotationOverlayView.frame != bounds {
            annotationOverlayView.frame = bounds
        }
        if panel?.isApplyingFrameProgrammatically == true {
            didLayoutDuringProgrammaticFrame = true
        } else {
            syncVisualState(syncAuxiliaryLayout: false)
        }
        syncAuxiliaryControlsLayout()
        if let hudView, !hudView.isHidden {
            positionHUD()
        }
    }

    func syncAuxiliaryControlsLayout() {
        auxiliaryLayoutCountForTesting += 1
        if textSelectionScrollView != nil {
            layoutTextSelectionView()
        }
        updateHoverControlsVisibility()
        updateClickThroughBadge()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshHoverTrackingAreas()
    }

    override func mouseDown(with event: NSEvent) {
        handleMouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if !handleMouseDragged(with: event) {
            super.mouseDragged(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if !handleMouseUp(with: event) {
            super.mouseUp(with: event)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        if !handleMouseMoved(with: event) {
            super.mouseMoved(with: event)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        handleMouseEntered()
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        handleMouseExited()
        super.mouseExited(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        if !handleRightMouseDown() {
            super.rightMouseDown(with: event)
        }
    }

    override func magnify(with event: NSEvent) {
        panel?.handleMagnify(with: event)
    }

    override func keyDown(with event: NSEvent) {
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard contextMenuEnabledForTesting else { return nil }
        return panel?.makeContextMenu()
    }

    // MARK: - Visual State & Layer Sync

    private static let annotationRedrawPadding: CGFloat = 64

    func invalidateAnnotations(inCanvasRect canvasRect: CGRect? = nil) {
        guard let panel else { return }
        annotationOverlayView.panel = panel
        let showOverlay = panel.activeAnnotationController != nil
        guard showOverlay else {
            annotationOverlayView.isHidden = true
            annotationOverlayView.frame = .zero
            annotationOverlayView.layer?.contents = nil
            lastDirtyAnnotationCanvasRect = nil
            return
        }
        annotationOverlayView.isHidden = false
        if annotationOverlayView.frame != bounds {
            annotationOverlayView.frame = bounds
        }
        let base = panel.baseSize
        if let canvasRect,
           PinLayout.isFiniteRect(canvasRect),
           base.width.isFinite, base.height.isFinite, base.width > 0, base.height > 0,
           bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 {
            let padded = canvasRect.standardized.insetBy(
                dx: -Self.annotationRedrawPadding,
                dy: -Self.annotationRedrawPadding
            )
            let combined = lastDirtyAnnotationCanvasRect.map { $0.union(padded) } ?? padded
            lastDirtyAnnotationCanvasRect = padded
            let sx = bounds.width / base.width
            let sy = bounds.height / base.height
            let viewRect = CGRect(
                x: combined.minX * sx,
                y: combined.minY * sy,
                width: combined.width * sx,
                height: combined.height * sy
            ).intersection(bounds)
            if !viewRect.isNull, !viewRect.isEmpty {
                annotationOverlayView.setNeedsDisplay(viewRect)
                return
            }
        }
        lastDirtyAnnotationCanvasRect = nil
        annotationOverlayView.needsDisplay = true
    }

    private func cornerAnalysis(for image: CGImage?) -> PinLayout.CornerAnalysis {
        guard let image else {
            cachedCornerAnalysisImage = nil
            cachedCornerAnalysis = .square
            return .square
        }
        if let cached = cachedCornerAnalysisImage, cached === image {
            return cachedCornerAnalysis
        }
        let analyzed = PinLayout.analyzeCorners(of: image)
        cachedCornerAnalysisImage = image
        cachedCornerAnalysis = analyzed
        return analyzed
    }

    func syncVisualState(syncAuxiliaryLayout: Bool = true) {
        guard let panel else { return }
        let state = panel.state
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let isAnnotating = panel.activeAnnotationController != nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        imageContainerLayer.frame = bounds
        imageContainerLayer.cornerRadius = state.isThumbnail ? PinLayout.thumbnailCornerRadius : 0
        imageContainerLayer.cornerCurve = .continuous
        imageContainerLayer.masksToBounds = true

        let displayImage: CGImage? = if let controller = panel.activeAnnotationController,
                                        let baseImage = controller.baseImage {
            baseImage
        } else if case let .image(image, _) = panel.content {
            image
        } else {
            nil
        }

        let corners = cornerAnalysis(for: displayImage)
        let hasTransparentCorners = corners.hasTransparentCorners

        if let cgImage = displayImage {
            imageContainerLayer.isHidden = false
            imageLayer.contents = cgImage
            imageLayer.contentsScale = scale
            imageLayer.opacity = Float(contentOpacity)
            imageLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)

            let rad = -CGFloat(state.rotationDegrees) * .pi / 180
            let sx: CGFloat = state.isFlippedHorizontally ? -1 : 1
            let sy: CGFloat = state.isFlippedVertically ? -1 : 1
            let affine = CGAffineTransform(rotationAngle: rad)
                .concatenating(CGAffineTransform(scaleX: sx, y: sy))
            imageLayer.transform = CATransform3DMakeAffineTransform(affine)

            if state.isThumbnail {
                let base = state.isQuarterTurned
                    ? CGSize(width: panel.baseSize.height, height: panel.baseSize.width)
                    : panel.baseSize
                if base.width > 0, base.height > 0 {
                    let fill = max(bounds.width / base.width, bounds.height / base.height)
                    imageLayer.bounds = CGRect(
                        origin: .zero,
                        size: CGSize(width: panel.baseSize.width * fill, height: panel.baseSize.height * fill)
                    )
                } else {
                    imageLayer.bounds = bounds
                }
                imageLayer.magnificationFilter = .linear
                imageLayer.minificationFilter = .trilinear
            } else {
                let unrotated = state.isQuarterTurned
                    ? CGSize(width: bounds.height, height: bounds.width)
                    : bounds.size
                imageLayer.bounds = CGRect(origin: .zero, size: unrotated)
                imageLayer.magnificationFilter = abs(state.zoom - 1) < 0.001 ? .nearest : .linear
                if abs(state.zoom - 1) < 0.001 {
                    imageLayer.minificationFilter = .nearest
                } else if state.zoom < 1 {
                    imageLayer.minificationFilter = .trilinear
                } else {
                    // Avoid +33% GPU mipmap allocation when zooming in (>= 100%).
                    imageLayer.minificationFilter = .linear
                }
            }
        } else {
            imageContainerLayer.isHidden = true
            imageLayer.contents = nil
            imageLayer.opacity = 1.0
        }

        borderLayer.frame = bounds
        borderLayer.opacity = 1.0
        borderLayer.cornerCurve = .continuous
        if state.isThumbnail {
            borderLayer.cornerRadius = PinLayout.thumbnailCornerRadius
            borderLayer.maskedCorners = PinLayout.CornerAlphaMask.all.caCornerMask
        } else if hasTransparentCorners, let cgImage = displayImage {
            // Follow the image's transparent exterior corners so click-through and annotation outlines
            // never paint a harsh square box around rounded captures.
            let transformedCorners = corners.transparentCorners.transformed(
                clockwiseDegrees: state.rotationDegrees,
                flipHorizontal: state.isFlippedHorizontally,
                flipVertical: state.isFlippedVertically
            )
            let maxRadius = min(bounds.width, bounds.height) / 2
            let resolvedRadius: CGFloat
            if let radiusPixels = corners.estimatedCornerRadiusPixels {
                let displayedPixelW = state.isQuarterTurned ? CGFloat(cgImage.height) : CGFloat(cgImage.width)
                let displayedPixelH = state.isQuarterTurned ? CGFloat(cgImage.width) : CGFloat(cgImage.height)
                let pointsPerPixel = (displayedPixelW > 0 && displayedPixelH > 0)
                    ? min(bounds.width / displayedPixelW, bounds.height / displayedPixelH)
                    : 0
                resolvedRadius = min(max(0, radiusPixels * pointsPerPixel), maxRadius)
            } else {
                resolvedRadius = min(PinLayout.thumbnailCornerRadius, maxRadius)
            }
            borderLayer.cornerRadius = resolvedRadius
            borderLayer.maskedCorners = transformedCorners.caCornerMask
        } else {
            borderLayer.cornerRadius = 0
            borderLayer.maskedCorners = PinLayout.CornerAlphaMask.all.caCornerMask
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            if state.isClickThrough {
                borderLayer.borderWidth = 3
                borderLayer.borderColor = NSColor.systemCyan.withAlphaComponent(0.9).cgColor
            } else if isAnnotating {
                borderLayer.borderWidth = 1.5
                borderLayer.borderColor = NSColor.systemBlue.withAlphaComponent(0.92).cgColor
            } else if panel.isTextSelectionActive {
                borderLayer.borderWidth = 1.5
                borderLayer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor
            } else if state.showsBorder && (state.isThumbnail || !hasTransparentCorners) {
                // Suppress the resting 1pt rectangular border on transparent-corner images so
                // WindowServer casts a crisp shadow matching the true rounded alpha silhouette.
                borderLayer.borderWidth = 1
                borderLayer.borderColor = NSColor(white: 0.5, alpha: 0.55).cgColor
            } else {
                borderLayer.borderWidth = 0
                borderLayer.borderColor = nil
            }
        }
        borderLayer.isHidden = borderLayer.borderWidth <= 0

        annotationOverlayView.panel = panel
        if isAnnotating {
            annotationOverlayView.isHidden = false
            if annotationOverlayView.frame != bounds {
                annotationOverlayView.frame = bounds
            }
        } else {
            annotationOverlayView.isHidden = true
            annotationOverlayView.frame = .zero
            annotationOverlayView.layer?.contents = nil
            lastDirtyAnnotationCanvasRect = nil
        }

        CATransaction.commit()
        if syncAuxiliaryLayout {
            syncAuxiliaryControlsLayout()
        }
        updateAccessibility(for: panel)
    }

    // MARK: - Accessibility

    private static let maxAccessibilityLeadingScan = 4_096

    private static func accessibilityPreview(for text: String, maxCharacters: Int = 48) -> String {
        var idx = text.startIndex
        let end = text.endIndex
        var scanned = 0
        while idx < end, scanned < maxAccessibilityLeadingScan,
              text[idx].isWhitespace || text[idx].isNewline {
            text.formIndex(after: &idx)
            scanned += 1
        }
        guard idx < end, scanned < maxAccessibilityLeadingScan else { return "" }
        let cutoff = text.index(idx, offsetBy: maxCharacters, limitedBy: end) ?? end
        var sliceEnd = cutoff
        while sliceEnd > idx {
            let prev = text.index(before: sliceEnd)
            if text[prev].isWhitespace || text[prev].isNewline {
                sliceEnd = prev
            } else {
                break
            }
        }
        return String(text[idx..<sliceEnd])
    }

    private func updateAccessibility(for panel: PinPanel) {
        let contentKind: AccessibilityStateKey.ContentKind = switch panel.content {
        case .image: .image
        case .text: .text
        case let .color(sample): .color(sample)
        }
        let key = AccessibilityStateKey(
            contentKind: contentKind,
            isClickThrough: panel.state.isClickThrough,
            isThumbnail: panel.state.isThumbnail,
            isAnnotating: panel.activeAnnotationController != nil,
            isTextSelectionActive: panel.isTextSelectionActive,
            language: CCXL10n.currentLanguage
        )
        guard key != lastAccessibilityStateKey else { return }
        lastAccessibilityStateKey = key
        accessibilityUpdateCountForTesting += 1

        let baseLabel: String
        let helpText: String
        switch panel.content {
        case .image:
            setAccessibilityRole(.image)
            baseLabel = CCXL10n.text("Pinned image", zh: "贴图图片")
            helpText = CCXL10n.text(
                "Drag to move, scroll to zoom, double-click to annotate, right-click for options",
                zh: "拖动移动，滚轮缩放，双击标注，右键打开选项"
            )
        case let .text(text):
            setAccessibilityRole(.staticText)
            let preview: String
            if let cached = cachedTextAccessibilityPreview {
                preview = cached
            } else {
                let computed = Self.accessibilityPreview(for: text)
                cachedTextAccessibilityPreview = computed
                preview = computed
            }
            baseLabel = preview.isEmpty
                ? CCXL10n.text("Pinned text", zh: "贴图文本")
                : CCXL10n.text("Pinned text: \(preview)", zh: "贴图文本：\(preview)")
            helpText = CCXL10n.text(
                "Drag to move, scroll to zoom, double-click to toggle thumbnail, right-click for options",
                zh: "拖动移动，滚轮缩放，双击切换缩略图，右键打开选项"
            )
        case let .color(sample):
            setAccessibilityRole(.colorWell)
            baseLabel = CCXL10n.text("Pinned color \(sample.hexString)", zh: "贴图颜色 \(sample.hexString)")
            helpText = CCXL10n.text(
                "Drag to move, scroll to zoom, double-click to toggle thumbnail, right-click for options",
                zh: "拖动移动，滚轮缩放，双击切换缩略图，右键打开选项"
            )
        }
        if accessibilityHelp() != helpText {
            setAccessibilityHelp(helpText)
        }
        var qualifiers: [String] = []
        if panel.state.isClickThrough { qualifiers.append(CCXL10n.text("click-through", zh: "鼠标穿透")) }
        if panel.state.isThumbnail { qualifiers.append(CCXL10n.text("thumbnail", zh: "缩略图")) }
        if panel.activeAnnotationController != nil { qualifiers.append(CCXL10n.text("annotating", zh: "标注中")) }
        if panel.isTextSelectionActive { qualifiers.append(CCXL10n.text("selecting text", zh: "文本选择中")) }
        let separator = CCXL10n.text(", ", zh: "，")
        let fullLabel = qualifiers.isEmpty ? baseLabel : "\(baseLabel)\(separator)\(qualifiers.joined(separator: separator))"
        if accessibilityLabel() != fullLabel {
            setAccessibilityLabel(fullLabel)
        }
    }

    // MARK: - Direct Drawing (Text & Color Cards)

    override func draw(_ dirtyRect: NSRect) {
        guard let panel, usesDirectDrawing, let context = NSGraphicsContext.current?.cgContext else { return }
        let state = panel.state
        context.clear(bounds)

        let opacity = contentOpacity
        let usesContentAlphaLayer = opacity < 0.9999
        if usesContentAlphaLayer {
            context.saveGState()
            context.setAlpha(opacity)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }

        if state.isThumbnail {
            let outline = NSBezierPath(
                roundedRect: bounds,
                xRadius: PinLayout.thumbnailCornerRadius,
                yRadius: PinLayout.thumbnailCornerRadius
            )
            drawThumbnail(panel: panel, clip: outline, context: context)
        } else {
            drawFull(panel: panel, context: context)
        }

        if usesContentAlphaLayer {
            context.endTransparencyLayer()
            context.restoreGState()
        }
    }

    private func attributedText(for text: String) -> NSAttributedString {
        if let cached = cachedAttributedText {
            return cached
        }
        let built = NSAttributedString(
            string: PinLayout.displayText(for: text),
            attributes: PinLayout.textAttributes()
        )
        cachedAttributedText = built
        return built
    }

    private func drawFull(panel: PinPanel, context: CGContext) {
        let state = panel.state
        let base = panel.baseSize
        guard base.width.isFinite, base.height.isFinite, base.width > 0, base.height > 0 else { return }
        context.saveGState()
        context.translateBy(x: bounds.midX, y: bounds.midY)
        if state.isFlippedHorizontally || state.isFlippedVertically {
            context.scaleBy(
                x: state.isFlippedHorizontally ? -1 : 1,
                y: state.isFlippedVertically ? -1 : 1
            )
        }
        context.rotate(by: -CGFloat(state.rotationDegrees) * .pi / 180)
        let unrotated = state.isQuarterTurned
            ? CGSize(width: bounds.height, height: bounds.width)
            : bounds.size
        context.scaleBy(x: unrotated.width / base.width, y: unrotated.height / base.height)
        let rect = CGRect(x: -base.width / 2, y: -base.height / 2, width: base.width, height: base.height)
        let cachedText: NSAttributedString? = if case let .text(string) = panel.content {
            panel.isTextSelectionActive ? nil : attributedText(for: string)
        } else {
            nil
        }
        if panel.isTextSelectionActive, case .text = panel.content {
            NSColor.textBackgroundColor.setFill()
            rect.fill()
        } else {
            PinRenderer.draw(panel.content, in: rect, zoom: state.zoom, context: context, cachedAttributedText: cachedText)
        }
        context.restoreGState()
    }

    private func drawThumbnail(panel: PinPanel, clip: NSBezierPath, context: CGContext) {
        context.saveGState()
        clip.addClip()
        let state = panel.state
        let base = state.isQuarterTurned
            ? CGSize(width: panel.baseSize.height, height: panel.baseSize.width)
            : panel.baseSize
        guard base.width.isFinite, base.height.isFinite, base.width > 0, base.height > 0 else {
            context.restoreGState()
            return
        }
        // Aspect-fill the thumbnail square.
        let fill = max(bounds.width / base.width, bounds.height / base.height)
        context.translateBy(x: bounds.midX, y: bounds.midY)
        if state.isFlippedHorizontally || state.isFlippedVertically {
            context.scaleBy(
                x: state.isFlippedHorizontally ? -1 : 1,
                y: state.isFlippedVertically ? -1 : 1
            )
        }
        context.rotate(by: -CGFloat(state.rotationDegrees) * .pi / 180)
        context.scaleBy(x: fill, y: fill)
        let rect = CGRect(
            x: -panel.baseSize.width / 2, y: -panel.baseSize.height / 2,
            width: panel.baseSize.width, height: panel.baseSize.height
        )
        if case let .color(color) = panel.content {
            context.restoreGState()
            context.saveGState()
            clip.addClip()
            color.nsColor.setFill()
            bounds.fill()
        } else {
            let cachedText: NSAttributedString? = if case let .text(string) = panel.content {
                attributedText(for: string)
            } else {
                nil
            }
            PinRenderer.draw(panel.content, in: rect, zoom: fill, context: context, cachedAttributedText: cachedText)
        }
        context.restoreGState()
    }
}
