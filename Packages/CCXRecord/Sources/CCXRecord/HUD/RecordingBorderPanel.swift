import AppKit
import CCXCore
import Foundation
import QuartzCore

/// Recording frame overlay panel: interactive on the target display during `.ready` so users can
/// resize, move, nudge, or redraw the frame, then shrinks to a click-through outset border during capture.
@MainActor
final class RecordingBorderPanel: NSPanel {
    var onRegionChanged: ((RecordingRegion) -> Void)?
    var onInteractionStateChanged: ((Bool) -> Void)?

    private let borderView: RecordingBorderView
    private(set) var isInteractive = true
    private var lockedForCapture = false

    var currentRegion: RecordingRegion { borderView.currentRegion }
    var isActivelyAdjusting: Bool { borderView.isActivelyAdjusting }
    var isRedrawing: Bool { borderView.isRedrawing }
    var borderContentView: NSView { borderView }
    var isSizeLabelHidden: Bool { borderView.isSizeLabelHidden }
    var sizeLabelText: String { borderView.sizeLabelText }
    var sizeLabelCornerCurveForTesting: CALayerCornerCurve? { borderView.sizeLabelCornerCurve }
    var renderCountForTesting: Int { borderView.renderCount }
    var hasActiveShapeLayerBackingForTesting: Bool { borderView.hasActiveShapeLayerBacking }
    var isCountdownBadgeVisible: Bool { borderView.isCountdownBadgeVisible }
    var countdownBadgeText: String { borderView.countdownBadgeText }

    override var canBecomeKey: Bool { isInteractive }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    init(region: RecordingRegion, topInset: CGFloat = 0, settings: RecordingSettings = RecordingSettings()) {
        self.borderView = RecordingBorderView(region: region, topInset: topInset, settings: settings)
        super.init(
            contentRect: region.displayFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Set `isFloatingPanel` before `level` because toggling `isFloatingPanel` resets window level.
        isFloatingPanel = true
        level = .statusBar
        becomesKeyOnlyIfNeeded = false
        ignoresMouseEvents = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        sharingType = .none
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        contentView = borderView
        initialFirstResponder = borderView

        borderView.onRegionChanged = { [weak self] in self?.onRegionChanged?($0) }
        borderView.onInteractionStateChanged = { [weak self] in self?.onInteractionStateChanged?($0) }
        setFrame(region.displayFrame, display: true)
    }

    func update(phase: RecordingPhase, region: RecordingRegion, settings: RecordingSettings) {
        if case .ready = phase, !lockedForCapture {
            isInteractive = true
            ignoresMouseEvents = false
            acceptsMouseMovedEvents = true
            if frame != region.displayFrame {
                setFrame(region.displayFrame, display: false)
            }
            borderView.applyInteractiveReady(region: region, settings: settings)
        } else {
            applyCaptureChrome(phase: phase, region: region)
        }
    }

    /// Switches to click-through capture bounds immediately before async permission prompts or stream start.
    func prepareForCapture(region: RecordingRegion) {
        lockedForCapture = true
        applyCaptureChrome(phase: .ready, region: region)
    }

    /// Re-syncs overlay bounds after a display resolution or arrangement change during `.ready`.
    func updateDisplayBounds(region: RecordingRegion, topInset: CGFloat, settings: RecordingSettings) {
        guard isInteractive, !lockedForCapture else { return }
        if frame != region.displayFrame {
            setFrame(region.displayFrame, display: false)
        }
        borderView.updateDisplayBounds(region: region, topInset: topInset, settings: settings)
    }

    /// Releases callbacks, tracking areas, and closes the panel cleanly.
    func tearDown() {
        onRegionChanged = nil
        onInteractionStateChanged = nil
        borderView.onRegionChanged = nil
        borderView.onInteractionStateChanged = nil
        borderView.tearDown()
        orderOut(nil)
        close()
    }

    func nudge(dx: CGFloat, dy: CGFloat) -> RecordingRegion? {
        guard isInteractive else { return nil }
        return borderView.nudge(dx: dx, dy: dy)
    }

    func resizeBy(dw: CGFloat, dh: CGFloat) -> RecordingRegion? {
        guard isInteractive else { return nil }
        return borderView.resizeBy(dw: dw, dh: dh)
    }

    func selectAll() -> RecordingRegion? {
        guard isInteractive else { return nil }
        return borderView.selectAll()
    }

    /// Cancels an active move/resize/redraw drag, restoring the pre-drag region cleanly.
    @discardableResult
    func cancelActiveAdjustment() -> RecordingRegion? {
        guard isInteractive, isActivelyAdjusting else { return nil }
        return borderView.cancelActiveAdjustment()
    }

    /// Releases key window focus once the border panel enters non-interactive capture chrome.
    func resignKeyFocusIfNeeded() {
        guard !isInteractive else { return }
        makeFirstResponder(nil)
        guard isKeyWindow else { return }
        resignKey()
        if isVisible {
            orderOut(nil)
            orderFrontRegardless()
        }
    }

    private func applyCaptureChrome(phase: RecordingPhase, region: RecordingRegion) {
        let wasInteractive = isInteractive
        isInteractive = false
        ignoresMouseEvents = true
        acceptsMouseMovedEvents = false
        let outsetRect = region.screenRect.insetBy(dx: -4, dy: -4)
        if frame != outsetRect { setFrame(outsetRect, display: true) }
        borderView.applyCaptureChrome(phase: phase, region: region)
        resignKeyFocusIfNeeded()
        if wasInteractive { NSCursor.arrow.set() }
    }
}

@MainActor
private final class RecordingBorderView: NSView {
    var onRegionChanged: ((RecordingRegion) -> Void)?
    var onInteractionStateChanged: ((Bool) -> Void)?

    private enum CursorKind: Equatable {
        case crosshair, openHand, closedHand, arrow, resize(RecordingResizeHandle)
    }

    private(set) var currentRegion: RecordingRegion
    private var adjuster: RecordingFrameAdjuster
    private var topInset: CGFloat
    private var settings: RecordingSettings
    private var phase: RecordingPhase = .ready
    private var isInteractive = true

    private var isSpaceDown = false
    private var lastMousePoint: CGPoint?
    private var lastCursorKind: CursorKind?
    private var lastSizeLabelText: String?
    private var lastRenderedBounds: CGRect = .zero
    private var trackingArea: NSTrackingArea?
    private(set) var renderCount = 0

    // Four plain solid CALayers partition the dimmed exterior around the active selection
    // with zero CABackingStore memory (replacing a full-display even-odd CAShapeLayer).
    private let dimLayers: [CALayer] = (0..<4).map { _ in CALayer() }
    private let contrastBorderLayer = CALayer()
    private let captureBorderLayer = CALayer()
    // Four thin edge-strip CAShapeLayers render dashed borders during `.ready` with <1% of a full-rect backing store.
    private let dashedTopEdge = CAShapeLayer()
    private let dashedBottomEdge = CAShapeLayer()
    private let dashedLeftEdge = CAShapeLayer()
    private let dashedRightEdge = CAShapeLayer()
    // Eight plain CALayer squares render the resize handles with zero backing-store allocation.
    private let handleLayers: [CALayer] = (0..<RecordingResizeHandle.allCases.count).map { _ in CALayer() }
    private let sizeLabel = NonInteractiveBorderLabel(labelWithString: "")
    private let countdownBadgeView = NSView()
    private let countdownBadgeLabel = NonInteractiveBorderLabel(labelWithString: "")

    var isActivelyAdjusting: Bool { isInteractive && adjuster.isInteracting }
    var isRedrawing: Bool { isInteractive && adjuster.isRedrawing }
    var isSizeLabelHidden: Bool { sizeLabel.isHidden }
    var sizeLabelText: String { sizeLabel.stringValue }
    var sizeLabelCornerCurve: CALayerCornerCurve? { sizeLabel.layer?.cornerCurve }
    var isCountdownBadgeVisible: Bool { !countdownBadgeView.isHidden }
    var countdownBadgeText: String { countdownBadgeLabel.stringValue }
    var hasActiveShapeLayerBacking: Bool {
        dashedEdges.contains { !$0.isHidden || $0.path != nil }
    }

    private var dashedEdges: [CAShapeLayer] {
        [dashedTopEdge, dashedBottomEdge, dashedLeftEdge, dashedRightEdge]
    }

    init(region: RecordingRegion, topInset: CGFloat, settings: RecordingSettings) {
        self.topInset = topInset
        self.settings = settings
        let localBounds = CGRect(origin: .zero, size: region.displayFrame.size)
        let adjuster = RecordingFrameAdjuster(bounds: localBounds, initialRect: region.localRect)
        self.adjuster = adjuster
        self.currentRegion = region.updating(localRect: adjuster.rect)
        super.init(frame: localBounds)
        wantsLayer = true
        setUpLayers()
        setUpSizeLabel()
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { isInteractive }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isInteractive }
    override var isFlipped: Bool { false }

    override func layout() {
        super.layout()
        syncLayerBounds()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerContentsScale()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        guard isInteractive else {
            self.trackingArea = nil
            return
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func applyInteractiveReady(region: RecordingRegion, settings: RecordingSettings) {
        let oldInteractive = self.isInteractive
        let oldPhase = self.phase
        let oldSettings = self.settings
        let oldRegion = self.currentRegion

        self.isInteractive = true
        self.phase = .ready
        self.settings = settings
        var adjusterChanged = false
        if !adjuster.isInteracting && !rectsNearlyEqual(region.localRect, adjuster.rect) {
            adjuster.setRect(region.localRect)
            adjusterChanged = true
        }
        let updatedRegion = region.updating(localRect: adjuster.activeRect)
        self.currentRegion = updatedRegion
        if !oldInteractive || trackingArea == nil {
            updateTrackingAreas()
        }
        if !oldInteractive || oldPhase != .ready || oldSettings != settings || adjusterChanged || updatedRegion != oldRegion {
            render()
        }
    }

    func applyCaptureChrome(phase: RecordingPhase, region: RecordingRegion) {
        guard self.isInteractive || self.phase != phase || self.currentRegion != region else { return }
        self.adjuster.cancelInteraction()
        self.isInteractive = false
        self.isSpaceDown = false
        self.lastMousePoint = nil
        self.lastCursorKind = nil
        self.phase = phase
        self.currentRegion = region
        if trackingArea != nil {
            updateTrackingAreas()
        }
        render()
    }

    func updateDisplayBounds(region: RecordingRegion, topInset: CGFloat, settings: RecordingSettings) {
        guard isInteractive else { return }
        self.topInset = topInset
        self.settings = settings
        let localBounds = CGRect(origin: .zero, size: region.displayFrame.size)
        frame = localBounds
        let updatedAdjuster = RecordingFrameAdjuster(bounds: localBounds, initialRect: region.localRect)
        self.adjuster = updatedAdjuster
        self.currentRegion = region.updating(localRect: updatedAdjuster.rect)
        updateLayerContentsScale()
        render()
    }

    func tearDown() {
        adjuster.cancelInteraction()
        isInteractive = false
        isSpaceDown = false
        lastMousePoint = nil
        lastCursorKind = nil
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
    }

    func nudge(dx: CGFloat, dy: CGFloat) -> RecordingRegion? {
        applyAdjusterMutation { $0.nudge(dx: dx, dy: dy) }
    }

    func resizeBy(dw: CGFloat, dh: CGFloat) -> RecordingRegion? {
        applyAdjusterMutation { $0.resizeBy(dw: dw, dh: dh) }
    }

    func selectAll() -> RecordingRegion? {
        applyAdjusterMutation { $0.selectAll() }
    }

    private func applyAdjusterMutation(_ mutate: (inout RecordingFrameAdjuster) -> Bool) -> RecordingRegion? {
        guard isInteractive, mutate(&adjuster) else { return nil }
        currentRegion = currentRegion.updating(localRect: adjuster.rect)
        render()
        updateCursor()
        return currentRegion
    }

    func cancelActiveAdjustment() -> RecordingRegion? {
        guard isInteractive, adjuster.isInteracting else { return nil }
        adjuster.cancelInteraction()
        isSpaceDown = false
        let restored = currentRegion.updating(localRect: adjuster.rect)
        currentRegion = restored
        render()
        updateCursor()
        onRegionChanged?(restored)
        onInteractionStateChanged?(false)
        return restored
    }

    // MARK: - Mouse & Keyboard

    override func mouseEntered(with event: NSEvent) {
        guard isInteractive else { return }
        lastMousePoint = convert(event.locationInWindow, from: nil)
        lastCursorKind = nil
        updateCursor()
    }

    override func mouseMoved(with event: NSEvent) {
        guard isInteractive else { return }
        lastMousePoint = convert(event.locationInWindow, from: nil)
        updateCursor()
    }

    override func mouseExited(with event: NSEvent) {
        guard isInteractive, !adjuster.isInteracting else { return }
        lastMousePoint = nil
        lastCursorKind = nil
        NSCursor.arrow.set()
    }

    override func cursorUpdate(with event: NSEvent) {
        guard isInteractive else {
            super.cursorUpdate(with: event)
            return
        }
        lastCursorKind = nil
        updateCursor()
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractive else {
            super.mouseDown(with: event)
            return
        }
        window?.makeKey()
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        lastMousePoint = point
        adjuster.mouseDown(at: point)
        render()
        updateCursor()
        if adjuster.isInteracting {
            onInteractionStateChanged?(true)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isInteractive, adjuster.isInteracting else {
            super.mouseDragged(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        lastMousePoint = point
        let previousActiveRect = adjuster.activeRect
        let constrain = event.modifierFlags.contains(.shift)
        adjuster.mouseDragged(to: point, constrainSquare: constrain, moveOrigin: isSpaceDown)
        let nextActiveRect = adjuster.activeRect
        let updated = currentRegion.updating(localRect: nextActiveRect)
        if updated != currentRegion {
            currentRegion = updated
            onRegionChanged?(updated)
        }
        if nextActiveRect != previousActiveRect {
            render()
        }
        updateCursor()
    }

    override func mouseUp(with event: NSEvent) {
        guard isInteractive, adjuster.isInteracting else {
            super.mouseUp(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        lastMousePoint = point
        adjuster.mouseUp(at: point)
        isSpaceDown = false
        let updated = currentRegion.updating(localRect: adjuster.rect)
        if updated != currentRegion {
            currentRegion = updated
            onRegionChanged?(updated)
        }
        render()
        updateCursor()
        onInteractionStateChanged?(false)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 && isInteractive && adjuster.isRedrawing {
            isSpaceDown = true
            return
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            isSpaceDown = false
            return
        }
        super.keyUp(with: event)
    }

    // MARK: - Layer Setup & Rendering

    private func setUpLayers() {
        guard let root = layer else { return }

        let dimColor = NSColor.black.withAlphaComponent(0.32).cgColor
        for dim in dimLayers {
            dim.backgroundColor = dimColor
            dim.zPosition = 1
            root.addSublayer(dim)
        }

        contrastBorderLayer.backgroundColor = nil
        contrastBorderLayer.borderColor = NSColor.white.withAlphaComponent(0.7).cgColor
        contrastBorderLayer.borderWidth = 3.0
        contrastBorderLayer.zPosition = 2
        root.addSublayer(contrastBorderLayer)

        captureBorderLayer.backgroundColor = nil
        captureBorderLayer.borderWidth = 2.5
        captureBorderLayer.cornerCurve = .continuous
        captureBorderLayer.zPosition = 3
        captureBorderLayer.isHidden = true
        root.addSublayer(captureBorderLayer)

        let dashColor = NSColor.systemBlue.cgColor
        for edge in dashedEdges {
            edge.fillColor = nil
            edge.strokeColor = dashColor
            edge.lineWidth = 2.0
            edge.lineDashPattern = [6, 4]
            edge.zPosition = 3
            root.addSublayer(edge)
        }

        let handleFill = NSColor.white.cgColor
        let handleStroke = NSColor.systemBlue.cgColor
        for handleLayer in handleLayers {
            handleLayer.backgroundColor = handleFill
            handleLayer.borderColor = handleStroke
            handleLayer.borderWidth = 1.5
            handleLayer.cornerRadius = 3
            handleLayer.cornerCurve = .continuous
            handleLayer.zPosition = 4
            root.addSublayer(handleLayer)
        }

        updateLayerContentsScale()
    }

    private func setUpSizeLabel() {
        sizeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        sizeLabel.textColor = .white
        sizeLabel.drawsBackground = true
        sizeLabel.backgroundColor = NSColor.black.withAlphaComponent(0.78)
        sizeLabel.wantsLayer = true
        sizeLabel.layer?.cornerRadius = 6
        sizeLabel.layer?.cornerCurve = .continuous
        sizeLabel.layer?.borderWidth = 0.75
        sizeLabel.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        sizeLabel.layer?.masksToBounds = true
        sizeLabel.layer?.zPosition = 10
        sizeLabel.isHidden = true
        addSubview(sizeLabel)

        countdownBadgeView.wantsLayer = true
        countdownBadgeView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        countdownBadgeView.layer?.cornerRadius = 18
        countdownBadgeView.layer?.cornerCurve = .continuous
        countdownBadgeView.layer?.borderWidth = 0.75
        countdownBadgeView.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        countdownBadgeView.layer?.zPosition = 12
        countdownBadgeView.isHidden = true
        countdownBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 38, weight: .bold)
        countdownBadgeLabel.textColor = .white
        countdownBadgeLabel.alignment = .center
        countdownBadgeLabel.drawsBackground = false
        countdownBadgeView.addSubview(countdownBadgeLabel)
        addSubview(countdownBadgeView)
    }

    private func syncLayerBounds() {
        guard bounds != lastRenderedBounds else { return }
        if !isInteractive {
            render()
        }
    }

    private func updateLayerContentsScale() {
        let scale = window?.backingScaleFactor ?? currentRegion.scale
        layer?.contentsScale = scale
        for dim in dimLayers { dim.contentsScale = scale }
        contrastBorderLayer.contentsScale = scale
        captureBorderLayer.contentsScale = scale
        for edge in dashedEdges { edge.contentsScale = scale }
        for handle in handleLayers { handle.contentsScale = scale }
    }

    private func hideDashedEdges() {
        for edge in dashedEdges {
            edge.isHidden = true
            edge.path = nil
        }
    }

    private func updateDashedEdges(around rect: CGRect, lineWidth: CGFloat) {
        guard !rect.isNull, rect.width > 0, rect.height > 0 else {
            hideDashedEdges()
            return
        }
        let stripThickness = max(2.0, ceil(lineWidth))
        let halfStrip = stripThickness / 2.0

        func configureHorizontal(_ edge: CAShapeLayer, y: CGFloat) {
            edge.isHidden = false
            edge.lineWidth = lineWidth
            edge.frame = CGRect(x: rect.minX, y: y - halfStrip, width: rect.width, height: stripThickness)
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 0, y: halfStrip))
            path.addLine(to: CGPoint(x: rect.width, y: halfStrip))
            edge.path = path
        }

        func configureVertical(_ edge: CAShapeLayer, x: CGFloat) {
            edge.isHidden = false
            edge.lineWidth = lineWidth
            edge.frame = CGRect(x: x - halfStrip, y: rect.minY, width: stripThickness, height: rect.height)
            let path = CGMutablePath()
            path.move(to: CGPoint(x: halfStrip, y: 0))
            path.addLine(to: CGPoint(x: halfStrip, y: rect.height))
            edge.path = path
        }

        configureHorizontal(dashedTopEdge, y: rect.maxY)
        configureHorizontal(dashedBottomEdge, y: rect.minY)
        configureVertical(dashedLeftEdge, x: rect.minX)
        configureVertical(dashedRightEdge, x: rect.maxX)
    }

    private func render() {
        renderCount += 1
        lastRenderedBounds = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard isInteractive else {
            renderCaptureChrome()
            return
        }

        countdownBadgeView.isHidden = true
        captureBorderLayer.isHidden = true
        let rect = adjuster.activeRect

        // Non-overlapping 4-strip exterior dimming partition of `bounds \ rect`.
        let clampedMinX = min(max(rect.minX, bounds.minX), bounds.maxX)
        let clampedMaxX = min(max(rect.maxX, clampedMinX), bounds.maxX)
        let clampedMinY = min(max(rect.minY, bounds.minY), bounds.maxY)
        let clampedMaxY = min(max(rect.maxY, clampedMinY), bounds.maxY)
        let middleHeight = max(0, clampedMaxY - clampedMinY)

        let dimRects = [
            CGRect(x: bounds.minX, y: clampedMaxY, width: bounds.width, height: max(0, bounds.maxY - clampedMaxY)),
            CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(0, clampedMinY - bounds.minY)),
            CGRect(x: bounds.minX, y: clampedMinY, width: max(0, clampedMinX - bounds.minX), height: middleHeight),
            CGRect(x: clampedMaxX, y: clampedMinY, width: max(0, bounds.maxX - clampedMaxX), height: middleHeight),
        ]
        for (dimLayer, strip) in zip(dimLayers, dimRects) {
            let empty = strip.width <= 0 || strip.height <= 0
            dimLayer.isHidden = empty
            if !empty {
                dimLayer.frame = strip
            }
        }

        let inset = min(1.0, min(rect.width, rect.height) / 2)
        let borderRect = rect.insetBy(dx: inset, dy: inset)
        if !borderRect.isNull, borderRect.width > 0, borderRect.height > 0 {
            contrastBorderLayer.isHidden = false
            contrastBorderLayer.frame = borderRect.insetBy(dx: -1.5, dy: -1.5)
            updateDashedEdges(around: borderRect, lineWidth: 2.0)
        } else {
            contrastBorderLayer.isHidden = true
            hideDashedEdges()
        }

        let minCenterX = bounds.minX + 5
        let maxCenterX = max(minCenterX, bounds.maxX - 5)
        let minCenterY = bounds.minY + 5
        let maxCenterY = max(minCenterY, bounds.maxY - 5)
        for (handle, handleLayer) in zip(RecordingResizeHandle.allCases, handleLayers) {
            let rawCenter = RecordingFrameAdjuster.handlePoint(handle, for: rect)
            let cx = min(max(rawCenter.x, minCenterX), maxCenterX)
            let cy = min(max(rawCenter.y, minCenterY), maxCenterY)
            handleLayer.isHidden = false
            handleLayer.frame = CGRect(x: cx - 4.75, y: cy - 4.75, width: 9.5, height: 9.5)
        }

        updateSizeLabel(for: rect)
    }

    private func renderCaptureChrome() {
        for dim in dimLayers { dim.isHidden = true }
        contrastBorderLayer.isHidden = true
        for handle in handleLayers { handle.isHidden = true }
        sizeLabel.isHidden = true
        countdownBadgeView.isHidden = true

        if case .ready = phase {
            captureBorderLayer.isHidden = true
            let strokeRect = bounds.insetBy(dx: 2, dy: 2)
            updateDashedEdges(around: strokeRect, lineWidth: 2.5)
            return
        }

        hideDashedEdges()
        // Plain CALayer border uses zero backing store memory during recording/paused/completed.
        let outerRect = bounds.insetBy(dx: 0.75, dy: 0.75)
        if !outerRect.isNull, outerRect.width > 0, outerRect.height > 0 {
            captureBorderLayer.isHidden = false
            captureBorderLayer.frame = outerRect
            captureBorderLayer.borderWidth = 2.5
            captureBorderLayer.cornerRadius = max(0, min(6.25, outerRect.width / 2, outerRect.height / 2))
        } else {
            captureBorderLayer.isHidden = true
        }

        switch phase {
        case .ready:
            break
        case .countdown(let remaining):
            captureBorderLayer.borderColor = NSColor.systemYellow.withAlphaComponent(0.92).cgColor
            let minSide = min(bounds.width, bounds.height)
            if minSide >= 48 {
                let badgeSide = min(72, max(36, floor(minSide * 0.55)))
                let fontSize = max(18, floor(badgeSide * 0.54))
                countdownBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
                countdownBadgeLabel.stringValue = "\(max(1, remaining))"
                countdownBadgeLabel.sizeToFit()
                let origin = CGPoint(x: (bounds.width - badgeSide) / 2, y: (bounds.height - badgeSide) / 2)
                countdownBadgeView.frame = CGRect(origin: origin, size: CGSize(width: badgeSide, height: badgeSide))
                countdownBadgeView.layer?.cornerRadius = min(18, badgeSide * 0.25)
                let labelSize = countdownBadgeLabel.bounds.size
                countdownBadgeLabel.frame = CGRect(
                    x: (badgeSide - labelSize.width) / 2,
                    y: (badgeSide - labelSize.height) / 2,
                    width: labelSize.width,
                    height: labelSize.height
                )
                countdownBadgeView.isHidden = false
            }
        case .recording:
            captureBorderLayer.borderColor = NSColor.systemRed.cgColor
        case .paused:
            captureBorderLayer.borderColor = NSColor.systemOrange.cgColor
        case .finalizing:
            captureBorderLayer.borderColor = NSColor.white.withAlphaComponent(0.75).cgColor
        case .completed:
            captureBorderLayer.borderColor = NSColor.systemGreen.cgColor
        }
    }

    private func updateSizeLabel(for rect: CGRect) {
        let liveRegion = currentRegion.updating(localRect: rect)
        let pixelSize = liveRegion.pixelSize(for: settings.format)
        let formatted = " \(Int(pixelSize.width)) × \(Int(pixelSize.height)) · \(settings.effectiveFPS) fps "
        if formatted != lastSizeLabelText {
            lastSizeLabelText = formatted
            sizeLabel.stringValue = formatted
            sizeLabel.sizeToFit()
        }

        let usableMaxY = max(bounds.minY, bounds.maxY - topInset)
        var origin = CGPoint(x: rect.minX, y: rect.maxY + 6)
        if origin.y + sizeLabel.frame.height > usableMaxY {
            let insideTopY = min(rect.maxY, usableMaxY) - sizeLabel.frame.height - 6
            origin.y = insideTopY >= rect.minY ? insideTopY : rect.minY - sizeLabel.frame.height - 6
        }
        let maxOriginX = max(bounds.minX + 4, bounds.maxX - sizeLabel.frame.width - 4)
        let maxOriginY = max(bounds.minY + 4, usableMaxY - sizeLabel.frame.height - 4)
        origin.x = min(max(origin.x, bounds.minX + 4), maxOriginX)
        origin.y = min(max(origin.y, bounds.minY + 4), maxOriginY)
        sizeLabel.setFrameOrigin(origin)
        if sizeLabel.isHidden { sizeLabel.isHidden = false }
    }

    private func updateCursor() {
        guard isInteractive else {
            applyCursor(.arrow, cursor: .arrow)
            return
        }
        let (kind, cursor): (CursorKind, NSCursor)
        switch adjuster.interaction {
        case .moving:
            (kind, cursor) = (.closedHand, .closedHand)
        case let .resizing(_, handle):
            (kind, cursor) = (.resize(handle), Self.cursor(for: handle))
        case .redrawing:
            (kind, cursor) = (.crosshair, .crosshair)
        case .idle:
            guard let point = lastMousePoint else { return }
            switch adjuster.hitTarget(at: point) {
            case let .handle(handle): (kind, cursor) = (.resize(handle), Self.cursor(for: handle))
            case .interior: (kind, cursor) = (.openHand, .openHand)
            case .outside: (kind, cursor) = (.crosshair, .crosshair)
            }
        }
        applyCursor(kind, cursor: cursor)
    }

    private func applyCursor(_ kind: CursorKind, cursor: NSCursor) {
        guard kind != lastCursorKind || NSCursor.current != cursor else { return }
        lastCursorKind = kind
        cursor.set()
    }

    private static func cursor(for handle: RecordingResizeHandle) -> NSCursor {
        let position: NSCursor.FrameResizePosition = switch handle {
        case .topLeft: .topLeft
        case .top: .top
        case .topRight: .topRight
        case .right: .right
        case .bottomRight: .bottomRight
        case .bottom: .bottom
        case .bottomLeft: .bottomLeft
        case .left: .left
        }
        return NSCursor.frameResize(position: position, directions: .all)
    }

    private func rectsNearlyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) < 0.25 && abs(lhs.minY - rhs.minY) < 0.25
            && abs(lhs.width - rhs.width) < 0.25 && abs(lhs.height - rhs.height) < 0.25
    }
}

private final class NonInteractiveBorderLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
