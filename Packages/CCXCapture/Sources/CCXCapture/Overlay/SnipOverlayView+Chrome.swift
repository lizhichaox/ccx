import AppKit
import CCXAnnotate
import CCXCore
import QuartzCore

extension SnipOverlayView {
    // MARK: - Rendering & Chrome Layout

    private var hasAnnotationContent: Bool {
        !annotations.items.isEmpty || annotations.draft != nil || isEditingText
    }

    func syncAnnotationCanvasVisibility() {
        let shouldShow = hasAnnotationContent
        if shouldShow {
            let previewRadii = (!machine.isHovering && selectedRect != nil) ? adaptiveCornerRadii : .zero
            annotationView.updateCanvasLayout(clipRect: machine.selectionRect, cornerRadii: previewRadii)
        }
        if annotationView.isHidden == shouldShow {
            annotationView.isHidden = !shouldShow
            if !shouldShow {
                annotationView.layer?.contents = nil
            }
        }
    }

    func invalidateAnnotations(rect: CGRect?) {
        syncAnnotationCanvasVisibility()
        hasRenderedAnnotations = hasAnnotationContent
        if !annotationView.isHidden {
            annotationView.invalidate(rect: rect)
        }
    }

    func invalidateIncrementalAnnotations(rect: CGRect, strokeWidth: CGFloat) {
        syncAnnotationCanvasVisibility()
        hasRenderedAnnotations = hasAnnotationContent
        if !annotationView.isHidden {
            annotationView.invalidateIncremental(rect: rect, strokeWidth: strokeWidth)
        }
    }

    func invalidateIncrementalAnnotations(paddedOverlayRect: CGRect) {
        syncAnnotationCanvasVisibility()
        hasRenderedAnnotations = hasAnnotationContent
        if !annotationView.isHidden {
            annotationView.invalidateIncremental(paddedOverlayRect: paddedOverlayRect)
        }
    }

    func invalidateAnnotationCanvas() {
        let hasContent = hasAnnotationContent
        syncAnnotationCanvasVisibility()
        if hasContent || hasRenderedAnnotations {
            if hasContent {
                annotationView.invalidateActiveRegion()
            }
            hasRenderedAnnotations = hasContent
        }
    }

    func refresh() {
        refreshCountForTesting &+= 1
        let currentSelected = selectedRect
        let roiRect: CGRect? = machine.isHovering ? nil : machine.selectionRect
        mosaicCache.setActiveRegion(localRect: roiRect, screenSize: bounds.size)
        if !rectsNearlyEqual(currentSelected, lastNotifiedSelectedRect) {
            lastNotifiedSelectedRect = currentSelected
            adaptiveCornerRadii = .zero
            let wasRefreshing = isRefreshing
            isRefreshing = true
            onSelectionChanged?(currentSelected)
            isRefreshing = wasRefreshing
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let highlight = machine.highlightedRect
        let isHovering = machine.isHovering
        let previewRadii = (!isHovering && currentSelected != nil) ? adaptiveCornerRadii : .zero
        let cornerRadiiChanged = previewRadii != renderedCornerRadii
        if !renderedHighlightValid ||
           !rectsNearlyEqual(highlight, renderedHighlightRect) ||
           isHovering != renderedIsHovering ||
           cornerRadiiChanged {
            renderedHighlightValid = true
            renderedHighlightRect = highlight
            renderedIsHovering = isHovering
            renderedCornerRadii = previewRadii

            let dimPath = CGMutablePath()
            dimPath.addRect(bounds)
            if let highlight {
                if previewRadii.isAllZero {
                    dimPath.addRect(highlight)
                } else {
                    dimPath.addPath(WindowCornerMaskExtractor.makeRoundedRectPath(rect: highlight, radii: previewRadii))
                }
            }
            dimLayer.path = dimPath

            if let highlight {
                let insetX = min(0.75, highlight.width / 2)
                let insetY = min(0.75, highlight.height / 2)
                let borderRect = highlight.insetBy(dx: insetX, dy: insetY)
                if borderRect.isNull {
                    borderLayer.path = nil
                    borderLayer.isHidden = true
                } else {
                    if previewRadii.isAllZero {
                        borderLayer.path = CGPath(rect: borderRect, transform: nil)
                    } else {
                        let insetRadii = previewRadii.inset(by: max(insetX, insetY))
                        borderLayer.path = WindowCornerMaskExtractor.makeRoundedRectPath(rect: borderRect, radii: insetRadii)
                    }
                    borderLayer.isHidden = false
                }
                let strokeNSColor: NSColor = switch selectionMode {
                case .record:
                    .systemRed
                case .ocr:
                    .systemTeal
                case .snip:
                    isHovering ? .systemCyan : .systemBlue
                }
                borderLayer.strokeColor = strokeNSColor.cgColor
            } else {
                borderLayer.path = nil
                borderLayer.isHidden = true
            }

            cachedHighlightSizeText = sizeText(for: highlight)
        }

        let showsHandles: Bool
        switch machine.state {
        case .selected, .moving, .resizing: showsHandles = true
        case .hovering, .dragging: showsHandles = false
        }
        let handlesRect: CGRect? = showsHandles ? machine.selectionRect : nil
        let handlesChanged = !rectsNearlyEqual(handlesRect, renderedHandlesRect)
        let canvasLayoutChanged = annotationView.updateCanvasLayout(
            clipRect: machine.selectionRect,
            cornerRadii: previewRadii
        )
        if handlesChanged || canvasLayoutChanged {
            renderedHandlesRect = handlesRect
            if handlesChanged {
                if let rect = handlesRect {
                    let handles = CGMutablePath()
                    for handle in ResizeHandle.allCases {
                        let center = SelectionStateMachine.handlePoint(handle, for: rect)
                        handles.addRoundedRect(
                            in: CGRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6),
                            cornerWidth: 1.5,
                            cornerHeight: 1.5
                        )
                    }
                    handleLayer.path = handles
                    handleLayer.isHidden = false
                } else {
                    handleLayer.path = nil
                    handleLayer.isHidden = true
                }
            }
            invalidateAnnotationCanvas()
        } else {
            syncAnnotationCanvasVisibility()
        }

        updateMagnifier()
        updateToolbar()
        updateSizeLabel(for: highlight, sizeText: cachedHighlightSizeText)
        updateCursor()
    }

    private var pixelScale: CGSize {
        CGSize(
            width: CGFloat(snapshot.image.width) / max(bounds.width, 1),
            height: CGFloat(snapshot.image.height) / max(bounds.height, 1)
        )
    }

    private func sizeText(for rect: CGRect?) -> String {
        guard let rect else { return "" }
        let imageSize = CGSize(width: snapshot.image.width, height: snapshot.image.height)
        let pixelRect = CoordinateConverter.appKitLocalRectToImagePixelRect(
            rect,
            screenSize: bounds.size,
            imageSize: imageSize
        )
        return "\(Int(pixelRect.width)) × \(Int(pixelRect.height))"
    }

    private func formattedSizeLabelText(for sizeText: String) -> String {
        var display = sizeText
        switch selectionMode {
        case .record:
            let prefix = CCXL10n.text("REC", zh: "录制")
            display = "\(prefix) · \(display)"
        case .ocr:
            let prefix = CCXL10n.text("OCR", zh: "识字")
            display = "\(prefix) · \(display)"
        case .snip:
            break
        }
        switch machine.state {
        case .dragging:
            if isSpaceDown {
                let moveHint = CCXL10n.text("Move", zh: "移动")
                display = "\(display) · \(moveHint)"
            } else if isShiftDown {
                display = "\(display) · 1:1"
            }
        case let .resizing(_, handle, _):
            if isShiftDown && handle.isCorner {
                display = "\(display) · 1:1"
            }
        case .hovering, .selected, .moving:
            break
        }
        return " \(display) "
    }

    private func updateSizeLabel(for rect: CGRect?, sizeText: String) {
        guard let rect, selectionMode != .snip || !machine.isHovering || rect != bounds else {
            if !sizeLabel.isHidden { sizeLabel.isHidden = true }
            renderedSizeLabelRect = nil
            renderedSizeLabelToolbarFrame = nil
            return
        }
        let formatted = formattedSizeLabelText(for: sizeText)
        let visibleToolbarFrame: CGRect? = toolbar.isHidden ? nil : toolbar.frame
        if !sizeLabel.isHidden,
           formatted == lastSizeLabelText,
           rectsNearlyEqual(rect, renderedSizeLabelRect),
           rectsNearlyEqual(visibleToolbarFrame, renderedSizeLabelToolbarFrame) {
            return
        }
        renderedSizeLabelRect = rect
        renderedSizeLabelToolbarFrame = visibleToolbarFrame

        if formatted != lastSizeLabelText {
            lastSizeLabelText = formatted
            sizeLabel.stringValue = formatted
            sizeLabel.sizeToFit()
        }
        let labelSize = sizeLabel.frame.size
        let usableMaxY = max(bounds.minY, bounds.maxY - topInset)
        let maxOriginX = max(bounds.minX, bounds.maxX - labelSize.width)
        let maxOriginY = max(bounds.minY, usableMaxY - labelSize.height)

        func clampedOrigin(_ raw: CGPoint) -> CGPoint {
            CGPoint(
                x: min(max(raw.x, bounds.minX), maxOriginX),
                y: min(max(raw.y, bounds.minY), maxOriginY)
            )
        }

        let initialX = (rect == bounds) ? (bounds.minX + 8) : rect.minX
        var origin = CGPoint(x: initialX, y: rect.maxY + 4)
        if origin.y + labelSize.height > usableMaxY {
            let insideTopY = min(rect.maxY, usableMaxY) - labelSize.height - 4
            if insideTopY >= rect.minY {
                origin.y = insideTopY
            } else {
                origin.y = rect.minY - labelSize.height - 4
            }
        }
        origin = clampedOrigin(origin)

        // Avoid colliding with the floating toolbar (e.g. when toolbar flips above a bottom-edge selection).
        if let toolbarFrame = visibleToolbarFrame {
            let paddedToolbar = toolbarFrame.insetBy(dx: -4, dy: -4)
            let proposed = CGRect(origin: origin, size: labelSize)
            if proposed.intersects(paddedToolbar) {
                let insideTop = clampedOrigin(CGPoint(x: rect.minX + 4, y: min(rect.maxY, usableMaxY) - labelSize.height - 4))
                let insideBottom = clampedOrigin(CGPoint(x: rect.minX + 4, y: rect.minY + 4))
                let belowSelection = clampedOrigin(CGPoint(x: rect.minX, y: rect.minY - labelSize.height - 4))
                let candidates = [insideTop, insideBottom, belowSelection]
                if let clearOrigin = candidates.first(where: { !CGRect(origin: $0, size: labelSize).intersects(paddedToolbar) }) {
                    origin = clearOrigin
                } else {
                    origin = insideTop
                }
            }
        }

        if sizeLabel.frame.origin != origin {
            sizeLabel.setFrameOrigin(origin)
        }
        if sizeLabel.isHidden { sizeLabel.isHidden = false }
    }

    private func updateMagnifier() {
        let visibleState: Bool
        switch machine.state {
        case .hovering, .dragging, .resizing: visibleState = true
        case .selected, .moving: visibleState = false
        }
        guard visibleState, let point = lastMousePoint, containsPoint(point, allowClosedEdge: true) else {
            if !magnifier.isHidden { magnifier.isHidden = true }
            currentSample = nil
            lastSampledPixel = nil
            return
        }
        let image = snapshot.image
        guard image.width > 0, image.height > 0, point.x.isFinite, point.y.isFinite else {
            if !magnifier.isHidden { magnifier.isHidden = true }
            currentSample = nil
            lastSampledPixel = nil
            return
        }
        let scale = pixelScale
        let rawPixelX = (point.x * scale.width).rounded(.down)
        let rawPixelY = ((bounds.height - point.y) * scale.height).rounded(.down)
        guard rawPixelX.isFinite, rawPixelY.isFinite else { return }
        let pixelX = Int(min(max(rawPixelX, 0), CGFloat(image.width - 1)))
        let pixelY = Int(min(max(rawPixelY, 0), CGFloat(image.height - 1)))
        if lastSampledPixel?.x != pixelX || lastSampledPixel?.y != pixelY {
            lastSampledPixel = (pixelX, pixelY)
            currentSample = CCXColorSample.samplePixel(from: image, pixelX: pixelX, pixelY: pixelY)
        }
        magnifier.update(
            image: image,
            pixelX: pixelX,
            pixelY: pixelY,
            sample: currentSample,
            format: colorFormat,
            sizeText: cachedHighlightSizeText
        )
        let nextFrame = PixelMagnifierView.frame(near: point, in: bounds, topInset: topInset)
        if magnifier.frame.origin != nextFrame.origin {
            magnifier.setFrameOrigin(nextFrame.origin)
        }
        if magnifier.isHidden {
            magnifier.isHidden = false
        }
    }

    func moveToolbar(toProposedTopLeft topLeft: CGPoint) {
        guard selectedRect != nil else { return }
        let size = toolbar.isStyleBarVisible ? AnnotationActionToolbar.expandedSize : AnnotationActionToolbar.preferredSize
        let clamped = AnnotationActionToolbar.clampedFrame(
            anchoredAtTopLeft: topLeft,
            size: size,
            in: bounds,
            topInset: topInset
        )
        customToolbarTopLeft = CGPoint(x: clamped.minX, y: clamped.maxY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        toolbar.frame = clamped
        updateSizeLabel(for: machine.highlightedRect, sizeText: cachedHighlightSizeText)
        CATransaction.commit()
    }

    func handleToolbarDragStateChanged(isDragging: Bool, at point: CGPoint) {
        lastMousePoint = point
        if !isDragging {
            lastCursorKind = nil
        }
        updateCursor()
    }

    func resetToolbarPosition() {
        customToolbarTopLeft = nil
        toolbarAnchorPoint = nil
        lastCursorKind = nil
        updateToolbar()
        updateSizeLabel(for: machine.highlightedRect, sizeText: cachedHighlightSizeText)
        updateCursor()
    }

    private func updateToolbar() {
        guard let rect = selectedRect else {
            switch machine.state {
            case .hovering:
                customToolbarTopLeft = nil
                toolbarAnchorPoint = nil
            case .dragging:
                if machine.selectionRect != nil {
                    customToolbarTopLeft = nil
                    toolbarAnchorPoint = nil
                }
            case .selected, .moving, .resizing:
                break
            }
            if !toolbar.isHidden { toolbar.isHidden = true }
            return
        }
        let selectedItem = annotations.selectedItem
        let showStyleBar = activeTool.showsStyleBar || selectedItem != nil || isEditingText
        let effectiveStyleTool = isEditingText ? .text : (selectedItem?.kind.tool ?? activeTool)
        let effectiveStyle = isEditingText ? currentStyle : (selectedItem?.style ?? currentStyle)

        toolbar.update(
            activeTool: activeTool,
            styleTool: effectiveStyleTool,
            style: effectiveStyle,
            showStyleBar: showStyleBar,
            canUndo: annotations.canUndo,
            canRedo: annotations.canRedo
        )

        let size = showStyleBar ? AnnotationActionToolbar.expandedSize : AnnotationActionToolbar.preferredSize
        let nextFrame: CGRect
        if let anchor = customToolbarTopLeft {
            nextFrame = AnnotationActionToolbar.clampedFrame(
                anchoredAtTopLeft: anchor,
                size: size,
                in: bounds,
                topInset: topInset
            )
        } else {
            nextFrame = AnnotationActionToolbar.frame(
                for: rect,
                in: bounds,
                topInset: topInset,
                showsStyleBar: showStyleBar,
                anchorPoint: toolbarAnchorPoint
            )
        }
        if toolbar.isHidden || toolbar.frame != nextFrame {
            toolbar.frame = nextFrame
        }
        toolbar.isHidden = false
    }

    // MARK: - Cursor Management

    func updateCursor() {
        guard let point = lastMousePoint else {
            return
        }
        if isEditingText, let editor = inlineEditor, editor.frame.contains(point) {
            applyCursor(.iBeam, cursor: .iBeam)
            return
        }
        let kind: CursorKind
        let cursor: NSCursor
        switch machine.state {
        case .hovering, .dragging:
            kind = .crosshair
            cursor = .crosshair
        case .moving:
            kind = .closedHand
            cursor = .closedHand
        case let .resizing(_, handle, _):
            kind = .resize(handle)
            cursor = Self.cursor(for: handle)
        case let .selected(rect):
            if case .movingAnnotation = activeDrag {
                kind = .closedHand
                cursor = .closedHand
            } else if case let .resizingAnnotation(_, handle, _) = activeDrag {
                kind = .annotationResize(handle)
                cursor = Self.cursor(for: handle)
            } else if case let .drawing(tool, _) = activeDrag {
                if let brushSpec = brushCursorSpec(for: tool) {
                    kind = brushSpec.kind
                    cursor = brushSpec.cursor
                } else {
                    kind = tool == .text ? .iBeam : .crosshair
                    cursor = tool == .text ? .iBeam : .crosshair
                }
            } else if !toolbar.isHidden && toolbar.isDragging {
                kind = .closedHand
                cursor = .closedHand
            } else {
                let toolbarPoint = toolbar.convert(point, from: self)
                if !toolbar.isHidden && toolbar.hitsInteractiveArea(toolbarPoint) {
                    if toolbar.hitsDragRegion(toolbarPoint) {
                        kind = .openHand
                        cursor = .openHand
                    } else {
                        kind = .arrow
                        cursor = .arrow
                    }
                } else if let selected = annotations.selectedItem, let handle = selected.hitTestHandle(at: point, radius: 8) {
                    kind = .annotationResize(handle)
                    cursor = Self.cursor(for: handle)
                } else if let handle = SelectionStateMachine.hitTestHandle(at: point, rect: rect, radius: machine.handleHitRadius) {
                    kind = .resize(handle)
                    cursor = Self.cursor(for: handle)
                } else if rect.contains(point), hitEditableAnnotation(at: point) != nil {
                    kind = .openHand
                    cursor = .openHand
                } else if activeTool.isDrawingTool && rect.contains(point) {
                    if activeTool == .text {
                        kind = .iBeam
                        cursor = .iBeam
                    } else if let brushSpec = brushCursorSpec(for: activeTool) {
                        kind = brushSpec.kind
                        cursor = brushSpec.cursor
                    } else {
                        kind = .crosshair
                        cursor = .crosshair
                    }
                } else if rect.contains(point) {
                    kind = .openHand
                    cursor = .openHand
                } else {
                    kind = .crosshair
                    cursor = .crosshair
                }
            }
        }
        applyCursor(kind, cursor: cursor)
    }

    private func brushCursorSpec(for tool: AnnotationTool) -> (kind: CursorKind, cursor: NSCursor)? {
        let diameter: CGFloat
        let style: BrushCursorCache.Kind
        switch tool {
        case .pen:
            diameter = currentStyle.size.lineWidth
            style = .freehand
        case .highlighter:
            diameter = currentStyle.size.highlighterWidth
            style = .freehand
        default:
            return nil
        }
        let cursor = BrushCursorCache.shared.cursor(diameter: diameter, kind: style)
        let quantized = Int(max(BrushCursorCache.minimumDiameter, min(BrushCursorCache.maximumDiameter, diameter)).rounded())
        return (.brush(quantized, style), cursor)
    }

    private func applyCursor(_ kind: CursorKind, cursor: NSCursor) {
        lastAppliedCursor = cursor
        guard kind != lastCursorKind || NSCursor.current != cursor else { return }
        lastCursorKind = kind
        guard window != nil else { return }
        didSetSystemCursor = true
        systemCursorSetCountForTesting += 1
        cursor.set()
    }

    private static func cursor(for handle: AnnotationHandle) -> NSCursor {
        let mapped: ResizeHandle? = switch handle {
        case .topLeft: .topLeft
        case .top: .top
        case .topRight: .topRight
        case .right: .right
        case .bottomRight: .bottomRight
        case .bottom: .bottom
        case .bottomLeft: .bottomLeft
        case .left: .left
        case .start, .end: nil
        }
        return mapped.map(cursor(for:)) ?? .crosshair
    }

    private static let resizeCursors: [ResizeHandle: NSCursor] = [
        .topLeft: NSCursor.frameResize(position: .topLeft, directions: .all),
        .top: NSCursor.frameResize(position: .top, directions: .all),
        .topRight: NSCursor.frameResize(position: .topRight, directions: .all),
        .right: NSCursor.frameResize(position: .right, directions: .all),
        .bottomRight: NSCursor.frameResize(position: .bottomRight, directions: .all),
        .bottom: NSCursor.frameResize(position: .bottom, directions: .all),
        .bottomLeft: NSCursor.frameResize(position: .bottomLeft, directions: .all),
        .left: NSCursor.frameResize(position: .left, directions: .all),
    ]

    private static func cursor(for handle: ResizeHandle) -> NSCursor {
        resizeCursors[handle] ?? .crosshair
    }
}

// MARK: - Auxiliary Chrome Subviews

final class NonInteractiveLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class StrokeSizeHUDView: NSView {
    private static let hudHeight: CGFloat = 28
    private static let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)

    private var size: StrokeSize = .medium
    private var dotColor: AnnotationColor?
    private(set) var displayText = ""
    private var hideTask: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            hideTask?.cancel()
            hideTask = nil
        }
    }

    func hideImmediately() {
        hideTask?.cancel()
        hideTask = nil
        isHidden = true
    }

    func show(
        size: StrokeSize,
        tool: AnnotationTool,
        mosaicMode: MosaicMode,
        color: AnnotationColor?,
        near mousePoint: CGPoint?,
        toolbarFrame: CGRect?,
        in bounds: CGRect,
        topInset: CGFloat
    ) {
        self.size = size
        self.dotColor = color
        self.displayText = Self.labelText(for: size, tool: tool, mosaicMode: mosaicMode)

        let textSize = (displayText as NSString).size(withAttributes: [.font: Self.labelFont])
        let width = max(68, ceil(textSize.width) + 38)
        let hudSize = CGSize(width: width, height: Self.hudHeight)
        let usableMaxY = max(bounds.minY + hudSize.height + 6, bounds.maxY - topInset)

        var origin: CGPoint
        if let point = mousePoint,
           bounds.contains(point),
           !(toolbarFrame?.insetBy(dx: -8, dy: -8).contains(point) ?? false) {
            origin = CGPoint(x: point.x + 16, y: point.y + 18)
        } else if let toolbarFrame {
            origin = CGPoint(x: toolbarFrame.midX - hudSize.width / 2, y: toolbarFrame.maxY + 8)
            if origin.y + hudSize.height > usableMaxY - 6 {
                origin.y = toolbarFrame.minY - hudSize.height - 8
            }
        } else {
            origin = CGPoint(x: bounds.midX - hudSize.width / 2, y: bounds.midY - hudSize.height / 2)
        }

        let maxX = max(bounds.minX + 6, bounds.maxX - hudSize.width - 6)
        let maxY = max(bounds.minY + 6, usableMaxY - hudSize.height - 6)
        origin.x = min(max(origin.x, bounds.minX + 6), maxX)
        origin.y = min(max(origin.y, bounds.minY + 6), maxY)

        frame = CGRect(origin: origin, size: hudSize)
        isHidden = false
        needsDisplay = true

        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard !Task.isCancelled else { return }
            self?.isHidden = true
        }
    }

    static func labelText(for size: StrokeSize, tool: AnnotationTool, mosaicMode: MosaicMode) -> String {
        tool.formattedSizeHUDLabel(for: size, mosaicMode: mosaicMode)
    }

    override func draw(_ dirtyRect: NSRect) {
        let midY = bounds.midY
        let dotDiameter = 4 + 9 * size.progress
        let dotRect = CGRect(
            x: 15 - dotDiameter / 2,
            y: midY - dotDiameter / 2,
            width: dotDiameter,
            height: dotDiameter
        )
        (dotColor?.nsColor ?? .white).setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        if dotColor == nil || dotColor == .white || dotColor == .charcoal {
            let strokeColor: NSColor = dotColor == .charcoal
                ? NSColor.white.withAlphaComponent(0.4)
                : NSColor.black.withAlphaComponent(0.22)
            strokeColor.setStroke()
            let dotStroke = NSBezierPath(ovalIn: dotRect.insetBy(dx: 0.4, dy: 0.4))
            dotStroke.lineWidth = 0.8
            dotStroke.stroke()
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.labelFont,
            .foregroundColor: NSColor.white,
        ]
        let text = displayText as NSString
        let textSize = text.size(withAttributes: attrs)
        text.draw(at: CGPoint(x: 27, y: midY - textSize.height / 2), withAttributes: attrs)
    }
}
