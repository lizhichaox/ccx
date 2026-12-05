import AppKit
import CCXAnnotate

/// Transparent non-hit-testing canvas rendering all committed, draft, and selected annotations.
///
/// Sized tightly to the active selection `clipRect` (plus selection chrome margin) rather than the
/// full display bounds so small snips on 5K/6K displays save >95% backing-store VRAM while still
/// drawing in overlay-local coordinates via a constant CTM offset.
@MainActor
final class AnnotationCanvasView: NSView {
    /// Extra margin around `clipRect` so selection chrome borders and resize handles on edge-aligned
    /// annotations never clip against the shrunken backing store.
    static let selectionChromeMargin: CGFloat = 12

    let screenBounds: CGRect
    let document: AnnotationDocument
    let mosaicCache: MosaicImageCache
    var clipRect: CGRect?
    var clipCornerRadii: AdaptiveCornerRadii = .zero
    var backingScale: CGFloat = 1
    var editingTextItemID: UUID?
    private var lastDirtyRect: CGRect?
    internal private(set) var lastInvalidatedLocalRectForTesting: CGRect?

    init(
        frame frameRect: NSRect,
        screenBounds: CGRect,
        document: AnnotationDocument,
        mosaicCache: MosaicImageCache,
        backingScale: CGFloat
    ) {
        self.screenBounds = screenBounds
        self.document = document
        self.mosaicCache = mosaicCache
        self.backingScale = backingScale
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private static let redrawPadding: CGFloat = 64

    /// Computes the integral backing-store frame tightly wrapping `clipRect` (plus chrome margin),
    /// clamped to `screenBounds`, or `.zero` when no active selection exists.
    static func canvasFrame(for clipRect: CGRect?, in screenBounds: CGRect) -> CGRect {
        guard let clipRect,
              !clipRect.isNull, !clipRect.isInfinite,
              clipRect.origin.x.isFinite, clipRect.origin.y.isFinite,
              clipRect.size.width.isFinite, clipRect.size.height.isFinite,
              !screenBounds.isNull, !screenBounds.isInfinite
        else {
            return .zero
        }
        let expanded = clipRect.standardized.insetBy(dx: -selectionChromeMargin, dy: -selectionChromeMargin)
        let clamped = expanded.intersection(screenBounds).integral
        guard !clamped.isNull, !clamped.isEmpty else { return .zero }
        return clamped
    }

    /// Synchronizes `clipRect`, `clipCornerRadii`, and backing-store `frame` to the active selection.
    /// Returns `true` when clip geometry, radii, or frame changed.
    @discardableResult
    func updateCanvasLayout(clipRect: CGRect?, cornerRadii: AdaptiveCornerRadii) -> Bool {
        let desiredFrame = Self.canvasFrame(for: clipRect, in: screenBounds)
        let clipChanged = !Self.rectsNearlyEqual(self.clipRect, clipRect)
        let radiiChanged = self.clipCornerRadii != cornerRadii
        let frameChanged = self.frame != desiredFrame
        guard clipChanged || radiiChanged || frameChanged else { return false }

        self.clipRect = clipRect
        self.clipCornerRadii = cornerRadii
        if frameChanged {
            self.frame = desiredFrame
            self.lastDirtyRect = nil
        }
        return true
    }

    /// Resets the canvas frame and cached dirty rect when no selection is active or on teardown.
    func resetCanvasLayout() {
        clipRect = nil
        clipCornerRadii = .zero
        lastDirtyRect = nil
        lastInvalidatedLocalRectForTesting = nil
        if frame != .zero {
            frame = .zero
        }
    }

    /// Invalidates the union of the previous and current active item bounds (in overlay coordinates)
    /// so dragging shapes or resizing annotations stays localized inside the shrunken canvas.
    func invalidate(rect overlayRect: CGRect?) {
        guard !bounds.isEmpty else { return }
        let frameOrigin = frame.origin
        let padded: CGRect? = overlayRect.flatMap { rect in
            guard !rect.isNull, !rect.isInfinite,
                  rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.size.width.isFinite, rect.size.height.isFinite
            else { return nil }
            return rect.standardized
                .offsetBy(dx: -frameOrigin.x, dy: -frameOrigin.y)
                .insetBy(dx: -Self.redrawPadding, dy: -Self.redrawPadding)
        }
        let dirty: CGRect?
        switch (lastDirtyRect, padded) {
        case let (.some(prev), .some(curr)):
            dirty = prev.union(curr)
        case let (.some(prev), .none):
            dirty = prev
        case let (.none, .some(curr)):
            dirty = curr
        case (.none, .none):
            dirty = nil
        }
        lastDirtyRect = padded
        if let dirty {
            let target = dirty.intersection(bounds)
            if !target.isNull, !target.isEmpty {
                lastInvalidatedLocalRectForTesting = target
                setNeedsDisplay(target)
            }
        } else {
            lastDirtyRect = nil
            lastInvalidatedLocalRectForTesting = bounds
            needsDisplay = true
        }
    }

    /// Invalidates only a newly appended freehand stroke segment (in overlay coordinates) without
    /// unioning unrelated prior dirty rects or scanning full polyline bounds.
    func invalidateIncremental(rect overlayRect: CGRect, strokeWidth: CGFloat) {
        guard !overlayRect.isNull, !overlayRect.isInfinite,
              overlayRect.origin.x.isFinite, overlayRect.origin.y.isFinite,
              overlayRect.size.width.isFinite, overlayRect.size.height.isFinite
        else { return }
        let pad = AnnotationInteractionHelpers.freehandDirtyPadding(forStrokeWidth: strokeWidth)
        invalidateIncremental(paddedOverlayRect: overlayRect.standardized.insetBy(dx: -pad, dy: -pad))
    }

    /// Invalidates an already stroke-padded incremental dirty rect (in overlay coordinates), such as
    /// the rect returned by `AnnotationInteractionHelpers.appendFreehandPoint` / `updateDraftItem`.
    func invalidateIncremental(paddedOverlayRect overlayRect: CGRect) {
        guard !bounds.isEmpty,
              !overlayRect.isNull, !overlayRect.isInfinite,
              overlayRect.origin.x.isFinite, overlayRect.origin.y.isFinite,
              overlayRect.size.width.isFinite, overlayRect.size.height.isFinite
        else { return }
        let frameOrigin = frame.origin
        let localRect = overlayRect.standardized
            .offsetBy(dx: -frameOrigin.x, dy: -frameOrigin.y)
        let target = localRect.intersection(bounds)
        guard !target.isNull, !target.isEmpty else { return }
        lastDirtyRect = target
        lastInvalidatedLocalRectForTesting = target
        setNeedsDisplay(target)
    }

    /// Invalidates the full active canvas (which is already tightly sized to `clipRect`).
    func invalidateActiveRegion() {
        lastDirtyRect = nil
        guard !bounds.isEmpty else { return }
        lastInvalidatedLocalRectForTesting = bounds
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, !bounds.isEmpty else { return }
        let frameOrigin = frame.origin
        let overlayDirtyRect = dirtyRect.offsetBy(dx: frameOrigin.x, dy: frameOrigin.y)

        context.saveGState()
        context.translateBy(x: -frameOrigin.x, y: -frameOrigin.y)

        context.saveGState()
        if let clipRect {
            if clipCornerRadii.isAllZero {
                context.clip(to: clipRect)
            } else {
                context.addPath(WindowCornerMaskExtractor.makeRoundedRectPath(rect: clipRect, radii: clipCornerRadii))
                context.clip()
            }
        }
        let scale = backingScale
        let cache = mosaicCache
        let fullScreenBounds = screenBounds
        let cullPadding = Self.redrawPadding
        for item in document.items where item.id != editingTextItemID {
            guard item.boundingBox.insetBy(dx: -cullPadding, dy: -cullPadding).intersects(overlayDirtyRect) else {
                continue
            }
            AnnotationRenderer.draw(item, in: context, screenBounds: fullScreenBounds) { mode, size in
                cache.filteredSurface(mode: mode, size: size, backingScale: scale)
            }
        }
        if let draft = document.draft {
            AnnotationRenderer.draw(draft, in: context, screenBounds: fullScreenBounds) { mode, size in
                cache.filteredSurface(mode: mode, size: size, backingScale: scale)
            }
        }
        for item in document.items where item.id != editingTextItemID && item.id != document.selectedID {
            if case let .mosaic(raw, _) = item.kind,
               item.boundingBox.insetBy(dx: -cullPadding, dy: -cullPadding).intersects(overlayDirtyRect) {
                AnnotationRenderer.drawMosaicGuide(for: raw, isDraft: false, in: context)
            }
        }
        if let draft = document.draft, case let .mosaic(raw, _) = draft.kind {
            AnnotationRenderer.drawMosaicGuide(for: raw, isDraft: true, in: context)
        }
        context.restoreGState()

        if let selected = document.selectedItem,
           selected.id != editingTextItemID,
           selected.boundingBox.insetBy(dx: -cullPadding, dy: -cullPadding).intersects(overlayDirtyRect) {
            AnnotationRenderer.drawSelectionChrome(for: selected, in: context)
        }
        context.restoreGState()
    }

    private static func rectsNearlyEqual(_ lhs: CGRect?, _ rhs: CGRect?) -> Bool {
        switch (lhs, rhs) {
        case (.none, .none):
            return true
        case let (.some(a), .some(b)):
            return abs(a.minX - b.minX) < 0.25 &&
                abs(a.minY - b.minY) < 0.25 &&
                abs(a.width - b.width) < 0.25 &&
                abs(a.height - b.height) < 0.25
        default:
            return false
        }
    }
}
