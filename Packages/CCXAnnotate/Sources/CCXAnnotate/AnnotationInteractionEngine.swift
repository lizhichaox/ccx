import AppKit
import CoreGraphics
import Foundation

/// Ordered progressive Escape-key actions shared by snip and pin annotation sessions.
public enum AnnotationEscapeAction: Equatable, Sendable {
    case exitInlineText
    case cancelToolbarDrag
    case cancelActiveDrag
    case exitDrawingTool
    case closeOrConfirmDiscard
}

/// Coalesces rapid scroll-wheel and slider thickness edits into a single undo snapshot
/// per continuous gesture or target annotation, eliminating duplicated state across Snip and Pin.
public struct AnnotationUndoCoalescer: Equatable, Sendable {
    public static let defaultScrollCoalesceInterval: TimeInterval = 0.45

    public let scrollCoalesceInterval: TimeInterval
    public private(set) var isSliderEditing: Bool = false
    public private(set) var isScrollCoalescing: Bool = false

    private var sliderUndoRecorded: Bool = false
    private var sliderUndoItemID: UUID?
    private var scrollUndoItemID: UUID?
    private var lastScrollTimestamp: TimeInterval = 0

    public init(scrollCoalesceInterval: TimeInterval = defaultScrollCoalesceInterval) {
        self.scrollCoalesceInterval = (scrollCoalesceInterval.isFinite && scrollCoalesceInterval > 0)
            ? scrollCoalesceInterval
            : Self.defaultScrollCoalesceInterval
    }

    // MARK: - Slider Coalescing

    /// Begins a continuous slider drag session and clears scroll coalescing so the drag
    /// pushes at most one undo checkpoint per targeted annotation.
    public mutating func beginSliderDrag(selectedItemID: UUID?) {
        resetScroll()
        isSliderEditing = true
        sliderUndoRecorded = false
        sliderUndoItemID = selectedItemID
    }

    /// Ends the active slider drag session and clears slider coalescing state.
    public mutating func endSliderDrag() {
        resetSlider()
    }

    /// Convenience adapter for `AnnotationActionToolbar.onSizeEditingStateChanged`.
    public mutating func setSliderEditing(_ editing: Bool, selectedItemID: UUID?) {
        if editing {
            beginSliderDrag(selectedItemID: selectedItemID)
        } else {
            endSliderDrag()
        }
    }

    /// Returns whether the next slider-driven stroke-size mutation should record a new undo snapshot.
    public func shouldRecordUndoForSliderChange(
        selectedItemID: UUID?,
        isEditingText: Bool = false
    ) -> Bool {
        guard !isEditingText, let targetID = selectedItemID else { return false }
        guard isSliderEditing else { return true }
        return !sliderUndoRecorded || sliderUndoItemID != targetID
    }

    /// Marks the active slider drag as having recorded an undo snapshot for `selectedItemID`
    /// when the mutation actually changed the item.
    public mutating func recordSliderChange(selectedItemID: UUID?, didMutate: Bool) {
        guard isSliderEditing, didMutate, let targetID = selectedItemID else { return }
        sliderUndoRecorded = true
        sliderUndoItemID = targetID
    }

    // MARK: - Scroll-Wheel Coalescing

    /// Evaluates whether a scroll-wheel thickness step should push a new undo snapshot.
    /// Automatically resets scroll state when `phase` contains `.began`, `.ended`, or `.cancelled`.
    public mutating func beginScrollStep(
        phase: NSEvent.Phase,
        selectedItemID: UUID?,
        isEditingText: Bool = false,
        willMutate: Bool = true,
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        if phase.contains(.began) {
            resetScroll()
        }
        let isGestureEnd = phase.contains(.ended) || phase.contains(.cancelled)
        guard !isGestureEnd else {
            resetScroll()
            return false
        }
        guard !isEditingText, willMutate, let targetID = selectedItemID else { return false }
        let safeTimestamp = timestamp.isFinite ? timestamp : 0
        let elapsed = safeTimestamp - lastScrollTimestamp
        let timedOut = phase.isEmpty && (!isScrollCoalescing || elapsed < 0 || elapsed >= scrollCoalesceInterval)
        let selectionChanged = targetID != scrollUndoItemID
        return !isScrollCoalescing || timedOut || selectionChanged
    }

    /// Completes a scroll-wheel thickness step after applying the stroke-size change.
    public mutating func completeScrollStep(
        phase: NSEvent.Phase,
        selectedItemID: UUID?,
        didMutate: Bool,
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        if phase.contains(.ended) || phase.contains(.cancelled) {
            resetScroll()
            return
        }
        let safeTimestamp = timestamp.isFinite ? timestamp : 0
        if let targetID = selectedItemID, didMutate {
            isScrollCoalescing = true
            scrollUndoItemID = targetID
            lastScrollTimestamp = safeTimestamp
        } else if selectedItemID == nil {
            lastScrollTimestamp = safeTimestamp
        }
    }

    // MARK: - Reset

    public mutating func resetScroll() {
        isScrollCoalescing = false
        scrollUndoItemID = nil
        lastScrollTimestamp = 0
    }

    public mutating func resetSlider() {
        isSliderEditing = false
        sliderUndoRecorded = false
        sliderUndoItemID = nil
    }

    public mutating func resetAll() {
        resetScroll()
        resetSlider()
    }
}

/// Shared stateless annotation interaction helpers reused by both Snip overlays and Pin panels.
public enum AnnotationInteractionHelpers {
    /// Padding (in canvas points) added around an incremental freehand stroke segment bounding rect
    /// to cover stroke caps, quadratic curve control-point overhang, and anti-aliasing fringes.
    public static func freehandDirtyPadding(forStrokeWidth strokeWidth: CGFloat) -> CGFloat {
        let safeStroke = strokeWidth.isFinite ? max(0, strokeWidth) : 0
        return ceil(max(8, safeStroke / 2 + 6))
    }

    /// Appends `point` to an active freehand `.pen` or `.highlighter` draft in `document` while
    /// preserving unique CoW array ownership (amortized O(1) append without copying the polyline),
    /// returning the stroke-padded incremental dirty segment rect for localized invalidation.
    @MainActor
    public static func appendFreehandPoint(
        _ point: CGPoint,
        to document: AnnotationDocument,
        minDistance: CGFloat = 2.5
    ) -> CGRect? {
        guard point.x.isFinite, point.y.isFinite, var draft = document.draft else { return nil }
        // Detach `document.draft` and swap in `[]` before mutating `points` so the backing
        // buffer retains a reference count of 1 and appends in place in amortized O(1).
        switch draft.kind {
        case var .pen(points):
            document.draft = nil
            draft.kind = .pen([])
            let prevTail = points.last
            let prevPrev = points.count >= 2 ? points[points.count - 2] : prevTail
            let appended = AnnotationItem.appendPointInPlace(point, to: &points, minDistance: minDistance)
            draft.kind = .pen(points)
            document.draft = draft
            guard appended else { return nil }
            return freehandSegmentDirtyRect(prevPrev, prevTail, point, strokeWidth: draft.style.size.lineWidth)

        case var .highlighter(points):
            document.draft = nil
            draft.kind = .highlighter([])
            let prevTail = points.last
            let prevPrev = points.count >= 2 ? points[points.count - 2] : prevTail
            let appended = AnnotationItem.appendPointInPlace(point, to: &points, minDistance: minDistance)
            draft.kind = .highlighter(points)
            document.draft = draft
            guard appended else { return nil }
            return freehandSegmentDirtyRect(prevPrev, prevTail, point, strokeWidth: draft.style.size.highlighterWidth)

        case .rectangle, .ellipse, .arrow, .mosaic, .text, .counter:
            return nil
        }
    }

    /// Resolves progressive Escape-key behavior across Snip and Pin annotation sessions.
    public static func resolveEscapeAction(
        isEditingText: Bool,
        isDraggingToolbar: Bool,
        hasActiveDrag: Bool,
        activeTool: AnnotationTool,
        hasSelectedItem: Bool = false
    ) -> AnnotationEscapeAction {
        if isEditingText { return .exitInlineText }
        if isDraggingToolbar { return .cancelToolbarDrag }
        if hasActiveDrag { return .cancelActiveDrag }
        if activeTool.isDrawingTool || hasSelectedItem { return .exitDrawingTool }
        return .closeOrConfirmDiscard
    }

    /// Reads the live text from an inline `NSTextField`, preferring the active `NSTextView` field
    /// editor so uncommitted IME composition and unsynced edits are never dropped, and applies
    /// `AnnotationItem.boundedText`.
    @MainActor
    public static func liveInlineEditorText(from field: NSTextField) -> String {
        let raw = (field.currentEditor() as? NSTextView)?.string ?? field.stringValue
        return AnnotationItem.boundedText(raw)
    }

    /// Truncates an inline `NSTextField` (and its active field editor) in place when UTF-8 length
    /// exceeds `AnnotationItem.maxTextLength`, returning the bounded text.
    @MainActor
    @discardableResult
    public static func enforceInlineEditorTextLimit(on field: NSTextField) -> String {
        let raw = (field.currentEditor() as? NSTextView)?.string ?? field.stringValue
        let bounded = AnnotationItem.boundedText(raw)
        if bounded.utf8.count != raw.utf8.count {
            if let editor = field.currentEditor() as? NSTextView {
                editor.string = bounded
                editor.setSelectedRange(NSRange(location: (bounded as NSString).length, length: 0))
            }
            if field.stringValue != bounded {
                field.stringValue = bounded
            }
        }
        return bounded
    }

    /// Computes the wrap width (`measureWidth`) and top-left anchored AppKit frame for an inline
    /// text editor so live typing and committed `AnnotationItem` rendering wrap identically.
    public static func measureInlineTextLayout(
        origin: CGPoint,
        text: String,
        fontSize: CGFloat,
        maxAvailableWidth: CGFloat,
        maxAvailableHeight: CGFloat
    ) -> (frame: CGRect, measureWidth: CGFloat) {
        let safeOrigin = (origin.x.isFinite && origin.y.isFinite) ? origin : .zero
        let safeFontSize = fontSize.isFinite ? max(1, min(fontSize, 256)) : 14
        let safeAvailableWidth = maxAvailableWidth.isFinite ? max(24, maxAvailableWidth) : 24
        let measureWidth = max(24, safeAvailableWidth - 12)
        let bounded = AnnotationItem.boundedText(text)
        let box = AnnotationItem.textBoundingBox(
            origin: safeOrigin,
            content: bounded,
            fontSize: safeFontSize,
            maxWidth: measureWidth
        )
        let minWidth = min(88, safeAvailableWidth)
        let width = min(max(box.width + 12, minWidth), safeAvailableWidth)

        let rawMinHeight = ceil(safeFontSize * 1.45)
        let safeAvailableHeight = maxAvailableHeight.isFinite ? max(18, maxAvailableHeight) : max(18, rawMinHeight)
        let minHeight = min(rawMinHeight, safeAvailableHeight)
        let height = min(max(box.height + 6, minHeight), safeAvailableHeight)

        let frame = CGRect(
            x: safeOrigin.x,
            y: safeOrigin.y - height,
            width: width,
            height: height
        )
        return (frame: frame, measureWidth: measureWidth)
    }

    /// Updates `document.draft` for shape, arrow, mosaic, or freehand drags inside `bounds`.
    ///
    /// Returns the dirty region needing redraw (incremental stroke-padded segment rect for freehand
    /// tools, or union of previous and updated draft bounds for shapes/arrows/mosaic), or `nil`
    /// when the draft was unchanged.
    @MainActor
    public static func updateDraftItem(
        _ document: AnnotationDocument,
        tool: AnnotationTool,
        origin: CGPoint,
        current: CGPoint,
        constrain: Bool,
        within bounds: CGRect,
        mosaicMode: MosaicMode
    ) -> CGRect? {
        guard origin.x.isFinite, origin.y.isFinite, current.x.isFinite, current.y.isFinite else {
            return nil
        }
        let safeBounds = sanitizedBounds(bounds)

        // Dispatch freehand tools before binding `document.draft` into a local variable so
        // `appendFreehandPoint` retains unique CoW ownership of the polyline storage.
        if tool == .pen || tool == .highlighter {
            guard document.draft?.kind.tool == tool else { return nil }
            let clampedCurrent = safeBounds.map { clampPoint(current, to: $0) } ?? current
            return appendFreehandPoint(clampedCurrent, to: document)
        }

        guard var draft = document.draft else { return nil }
        let previousKind = draft.kind
        let previousBox = draft.boundingBox

        switch tool {
        case .rectangle:
            draft.kind = .rectangle(
                AnnotationItem.constrainedRect(from: origin, to: current, square: constrain, within: safeBounds)
            )
        case .ellipse:
            draft.kind = .ellipse(
                AnnotationItem.constrainedRect(from: origin, to: current, square: constrain, within: safeBounds)
            )
        case .mosaic:
            draft.kind = .mosaic(
                AnnotationItem.constrainedRect(from: origin, to: current, square: constrain, within: safeBounds),
                mosaicMode
            )
        case .arrow:
            let clampedOrigin = safeBounds.map { clampPoint(origin, to: $0) } ?? origin
            let end = AnnotationItem.constrainedEnd(
                from: clampedOrigin,
                to: current,
                snapAngle: constrain,
                within: safeBounds
            )
            draft.kind = .arrow(start: clampedOrigin, end: end)
        case .pen, .highlighter, .select, .text, .counter:
            return nil
        }

        guard draft.kind != previousKind else { return nil }
        document.draft = draft

        let newBox = draft.boundingBox
        if previousBox.isNull || (previousBox.width == 0 && previousBox.height == 0) {
            return newBox
        }
        return previousBox.union(newBox)
    }

    /// Returns whether a finished draft has enough spatial extent to be committed rather than
    /// discarded as an accidental click.
    public static func isMeaningfulDraft(_ item: AnnotationItem, tool: AnnotationTool) -> Bool {
        switch item.kind {
        case let .rectangle(rect), let .ellipse(rect), let .mosaic(rect, _):
            let standardized = rect.standardized
            return standardized.width >= 3 && standardized.height >= 3
        case let .arrow(start, end):
            return hypot(end.x - start.x, end.y - start.y) >= 4
        case let .pen(points), let .highlighter(points):
            guard let first = points.first, let last = points.last else { return false }
            return points.count >= 2 && (points.count > 2 || hypot(last.x - first.x, last.y - first.y) >= 2)
        case .text, .counter:
            return tool == .text || tool == .counter
        }
    }

    /// Clamps a desired translation delta so `box` stays within `bounds` whenever `box` fits
    /// along each axis.
    public static func clampedTranslation(
        for box: CGRect,
        desired: CGSize,
        within bounds: CGRect
    ) -> CGSize {
        guard isFiniteRect(box), isFiniteRect(bounds),
              desired.width.isFinite, desired.height.isFinite
        else { return .zero }
        let safeBox = box.standardized
        let safeBounds = bounds.standardized
        let dx: CGFloat = if safeBox.width <= safeBounds.width {
            min(max(safeBox.minX + desired.width, safeBounds.minX), safeBounds.maxX - safeBox.width) - safeBox.minX
        } else {
            desired.width
        }
        let dy: CGFloat = if safeBox.height <= safeBounds.height {
            min(max(safeBox.minY + desired.height, safeBounds.minY), safeBounds.maxY - safeBox.height) - safeBox.minY
        } else {
            desired.height
        }
        return CGSize(width: dx, height: dy)
    }

    /// Duplicates `item` with a clamped diagonal offset inside `bounds`, advancing step-counter
    /// numbers to `nextCounterNumber` and preserving `textMaxWidth`.
    public static func duplicateItem(
        _ item: AnnotationItem,
        nextCounterNumber: Int,
        within bounds: CGRect,
        offset: CGSize = CGSize(width: 14, height: -14)
    ) -> AnnotationItem {
        let primary = clampedTranslation(for: item.boundingBox, desired: offset, within: bounds)
        let delta: CGSize = (abs(primary.width) >= 1 || abs(primary.height) >= 1)
            ? primary
            : clampedTranslation(
                for: item.boundingBox,
                desired: CGSize(width: -offset.width, height: -offset.height),
                within: bounds
            )
        let shifted = item.translated(by: delta)
        if case let .counter(center, _) = shifted.kind {
            return AnnotationItem(
                kind: .counter(center: center, number: nextCounterNumber),
                style: shifted.style
            )
        }
        return AnnotationItem(
            kind: shifted.kind,
            style: shifted.style,
            textMaxWidth: shifted.textMaxWidth
        )
    }

    /// Returns the front-most annotation eligible for direct selection/re-editing under `point`
    /// given the currently active tool (pen and highlighter always start a fresh stroke).
    @MainActor
    public static func hitEditableItem(
        in document: AnnotationDocument,
        activeTool: AnnotationTool,
        at point: CGPoint,
        tolerance: CGFloat = 8
    ) -> AnnotationItem? {
        switch activeTool {
        case .select:
            return document.items.reversed().first { $0.hitTest(point: point, tolerance: tolerance) }
        case .pen, .highlighter:
            return nil
        case .rectangle, .ellipse, .arrow, .mosaic, .text, .counter:
            if let selected = document.selectedItem, selected.hitTest(point: point, tolerance: tolerance) {
                return selected
            }
            return document.items.reversed().first {
                $0.kind.tool == activeTool && $0.hitTest(point: point, tolerance: tolerance)
            }
        }
    }

    /// Converts vertical scroll deltas into a normalized `StrokeSize` progress delta so physical
    /// upward scrolling thickens and downward scrolling thins regardless of Natural Scrolling.
    /// Returns `nil` for horizontal-dominant, zero, or non-finite deltas.
    public static func scrollProgressDelta(
        deltaY: CGFloat,
        deltaX: CGFloat = 0,
        isPrecise: Bool,
        isDirectionInverted: Bool
    ) -> CGFloat? {
        guard deltaY.isFinite, deltaX.isFinite, abs(deltaY) >= abs(deltaX), deltaY != 0 else {
            return nil
        }
        let upDelta = isDirectionInverted ? -deltaY : deltaY
        return isPrecise ? (upDelta * 0.004) : ((upDelta > 0 ? 1 : -1) * 0.06)
    }

    // MARK: - Private Helpers

    private static func freehandSegmentDirtyRect(
        _ p0: CGPoint?,
        _ p1: CGPoint?,
        _ p2: CGPoint,
        strokeWidth: CGFloat
    ) -> CGRect {
        var minX = p2.x
        var maxX = p2.x
        var minY = p2.y
        var maxY = p2.y
        if let p0, p0.x.isFinite, p0.y.isFinite {
            minX = min(minX, p0.x)
            maxX = max(maxX, p0.x)
            minY = min(minY, p0.y)
            maxY = max(maxY, p0.y)
        }
        if let p1, p1.x.isFinite, p1.y.isFinite {
            minX = min(minX, p1.x)
            maxX = max(maxX, p1.x)
            minY = min(minY, p1.y)
            maxY = max(maxY, p1.y)
        }
        let pad = freehandDirtyPadding(forStrokeWidth: strokeWidth)
        return CGRect(
            x: minX - pad,
            y: minY - pad,
            width: max(0, maxX - minX) + pad * 2,
            height: max(0, maxY - minY) + pad * 2
        )
    }

    private static func isFiniteRect(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite &&
            rect.origin.x.isFinite && rect.origin.y.isFinite &&
            rect.size.width.isFinite && rect.size.height.isFinite &&
            rect.maxX.isFinite && rect.maxY.isFinite
    }

    private static func sanitizedBounds(_ bounds: CGRect) -> CGRect? {
        guard isFiniteRect(bounds) else { return nil }
        let standardized = bounds.standardized
        guard standardized.width >= 0, standardized.height >= 0 else { return nil }
        return standardized
    }

    private static func clampPoint(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }
}
