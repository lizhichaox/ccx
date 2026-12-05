import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import CCXAnnotate

@Suite("AnnotationInteractionEngine")
@MainActor
struct AnnotationInteractionEngineTests {
    // MARK: - Helpers

    /// Captures the backing buffer address and capacity of a freehand draft without retaining
    /// any reference past the return boundary, so callers can verify O(1) unique CoW ownership.
    private func freehandBufferIdentity(of document: AnnotationDocument) -> (address: Int, count: Int, capacity: Int)? {
        switch document.draft?.kind {
        case let .pen(points), let .highlighter(points):
            let addr = points.withUnsafeBufferPointer { buffer in
                buffer.baseAddress.map { Int(bitPattern: $0) } ?? 0
            }
            return (addr, points.count, points.capacity)
        default:
            return nil
        }
    }

    // MARK: - Freehand O(1) CoW Append & Dirty Rect

    @Test func appendFreehandPointPreservesUniqueCoWOwnershipAndReturnsLocalizedDirtyRect() throws {
        let doc = AnnotationDocument()
        let style = AnnotationStyle(color: .red, size: .medium)
        var initialPoints: [CGPoint] = []
        initialPoints.reserveCapacity(128)
        initialPoints.append(CGPoint(x: 10, y: 10))
        doc.draft = AnnotationItem(kind: .pen(initialPoints), style: style)
        initialPoints = [] // Release caller copy so `doc.draft` is the sole owner.

        let before = try #require(freehandBufferIdentity(of: doc))
        #expect(before.capacity >= 128)

        // Appending a point closer than minDistance returns nil and keeps the draft untouched.
        let ignored = AnnotationInteractionHelpers.appendFreehandPoint(CGPoint(x: 11, y: 11), to: doc)
        #expect(ignored == nil)
        #expect(freehandBufferIdentity(of: doc)?.count == 1)

        // Append several points far away from (10, 10) and confirm zero buffer reallocation (O(1) CoW).
        let p1 = CGPoint(x: 50, y: 40)
        let dirty1 = try #require(AnnotationInteractionHelpers.appendFreehandPoint(p1, to: doc))
        let after1 = try #require(freehandBufferIdentity(of: doc))
        #expect(after1.address == before.address)
        #expect(after1.count == 2)

        let p2 = CGPoint(x: 200, y: 180)
        let dirty2 = try #require(AnnotationInteractionHelpers.appendFreehandPoint(p2, to: doc))
        let after2 = try #require(freehandBufferIdentity(of: doc))
        #expect(after2.address == before.address)
        #expect(after2.count == 3)

        let p3 = CGPoint(x: 240, y: 210)
        let dirty3 = try #require(AnnotationInteractionHelpers.appendFreehandPoint(p3, to: doc))
        let after3 = try #require(freehandBufferIdentity(of: doc))
        #expect(after3.address == before.address)
        #expect(after3.count == 4)

        // Incremental dirty rect covers (p1, p2, p3) + stroke padding, NOT the distant initial (10, 10).
        let expectedPad = AnnotationInteractionHelpers.freehandDirtyPadding(forStrokeWidth: style.size.lineWidth)
        let expectedDirty3 = CGRect(
            x: 50 - expectedPad,
            y: 40 - expectedPad,
            width: (240 - 50) + expectedPad * 2,
            height: (210 - 40) + expectedPad * 2
        )
        #expect(dirty3 == expectedDirty3)
        #expect(!dirty3.contains(CGPoint(x: 10, y: 10)))
        #expect(dirty1.contains(CGPoint(x: 10, y: 10)) && dirty1.contains(p1))
        #expect(dirty2.contains(p2))

        // `updateDraftItem` on `.pen` must also preserve unique CoW ownership without reallocating.
        let bounds = CGRect(x: 0, y: 0, width: 500, height: 500)
        let dirty4 = try #require(AnnotationInteractionHelpers.updateDraftItem(
            doc,
            tool: .pen,
            origin: CGPoint(x: 10, y: 10),
            current: CGPoint(x: 280, y: 250),
            constrain: false,
            within: bounds,
            mosaicMode: .pixelate
        ))
        let after4 = try #require(freehandBufferIdentity(of: doc))
        #expect(after4.address == before.address)
        #expect(after4.count == 5)
        #expect(dirty4.contains(CGPoint(x: 280, y: 250)))
        #expect(!dirty4.contains(CGPoint(x: 10, y: 10)))
    }

    @Test func appendFreehandPointHandlesHighlighterPaddingNonFiniteCapAndNonFreehandDrafts() throws {
        let doc = AnnotationDocument()
        let style = AnnotationStyle(color: .yellow, size: .large)
        var initialPoints: [CGPoint] = []
        initialPoints.reserveCapacity(32)
        initialPoints.append(CGPoint(x: 20, y: 20))
        doc.draft = AnnotationItem(kind: .highlighter(initialPoints), style: style)
        initialPoints = []

        let before = try #require(freehandBufferIdentity(of: doc))
        let dirty = try #require(AnnotationInteractionHelpers.appendFreehandPoint(CGPoint(x: 40, y: 30), to: doc))
        let after = try #require(freehandBufferIdentity(of: doc))
        #expect(after.address == before.address)
        #expect(after.count == 2)

        let hlPad = AnnotationInteractionHelpers.freehandDirtyPadding(forStrokeWidth: style.size.highlighterWidth)
        let penPad = AnnotationInteractionHelpers.freehandDirtyPadding(forStrokeWidth: style.size.lineWidth)
        #expect(hlPad > penPad)
        #expect(dirty == CGRect(x: 20 - hlPad, y: 20 - hlPad, width: 20 + hlPad * 2, height: 10 + hlPad * 2))

        // Rejects non-finite coordinates without corrupting the draft.
        #expect(AnnotationInteractionHelpers.appendFreehandPoint(CGPoint(x: CGFloat.nan, y: 40), to: doc) == nil)
        #expect(AnnotationInteractionHelpers.appendFreehandPoint(CGPoint(x: 40, y: CGFloat.infinity), to: doc) == nil)
        #expect(freehandBufferIdentity(of: doc)?.count == 2)

        // Rejects non-freehand drafts and nil draft.
        doc.draft = AnnotationItem(kind: .rectangle(CGRect(x: 0, y: 0, width: 50, height: 50)), style: style)
        #expect(AnnotationInteractionHelpers.appendFreehandPoint(CGPoint(x: 60, y: 60), to: doc) == nil)
        doc.draft = nil
        #expect(AnnotationInteractionHelpers.appendFreehandPoint(CGPoint(x: 60, y: 60), to: doc) == nil)

        // Enforces `AnnotationItem.maxPolylinePoints` cap.
        let cappedPoints = (0..<AnnotationItem.maxPolylinePoints).map { CGPoint(x: CGFloat($0 * 3), y: 10) }
        doc.draft = AnnotationItem(kind: .pen(cappedPoints), style: style)
        #expect(AnnotationInteractionHelpers.appendFreehandPoint(CGPoint(x: 999_999, y: 10), to: doc) == nil)
        #expect(freehandBufferIdentity(of: doc)?.count == AnnotationItem.maxPolylinePoints)
    }

    // MARK: - Undo Coalescer

    @Test func undoCoalescerCoalescesSliderDragsAndScrollBurstsCorrectly() {
        var coalescer = AnnotationUndoCoalescer(scrollCoalesceInterval: 0.45)
        let idA = UUID()
        let idB = UUID()

        // Discrete slider change without drag records undo for a valid selection, never for nil or inline text.
        #expect(!coalescer.shouldRecordUndoForSliderChange(selectedItemID: nil))
        #expect(!coalescer.shouldRecordUndoForSliderChange(selectedItemID: idA, isEditingText: true))
        #expect(coalescer.shouldRecordUndoForSliderChange(selectedItemID: idA))

        // Active slider drag records exactly once per item until selection changes or drag ends.
        coalescer.beginSliderDrag(selectedItemID: idA)
        #expect(coalescer.isSliderEditing)
        #expect(coalescer.shouldRecordUndoForSliderChange(selectedItemID: idA))
        // A no-op tick (didMutate == false) must not consume the undo slot.
        coalescer.recordSliderChange(selectedItemID: idA, didMutate: false)
        #expect(coalescer.shouldRecordUndoForSliderChange(selectedItemID: idA))

        coalescer.recordSliderChange(selectedItemID: idA, didMutate: true)
        #expect(!coalescer.shouldRecordUndoForSliderChange(selectedItemID: idA))
        #expect(!coalescer.shouldRecordUndoForSliderChange(selectedItemID: idA))

        // Selection switching mid-drag triggers one fresh undo checkpoint for the new target.
        #expect(coalescer.shouldRecordUndoForSliderChange(selectedItemID: idB))
        coalescer.recordSliderChange(selectedItemID: idB, didMutate: true)
        #expect(!coalescer.shouldRecordUndoForSliderChange(selectedItemID: idB))

        coalescer.endSliderDrag()
        #expect(!coalescer.isSliderEditing)

        // Discrete mouse-wheel ticks (empty phase) coalesce within 0.45s and split after >= 0.45s.
        let scroll1 = coalescer.beginScrollStep(phase: [], selectedItemID: idA, timestamp: 10.0)
        #expect(scroll1)
        coalescer.completeScrollStep(phase: [], selectedItemID: idA, didMutate: true, timestamp: 10.0)
        #expect(coalescer.isScrollCoalescing)

        let scroll2 = coalescer.beginScrollStep(phase: [], selectedItemID: idA, timestamp: 10.2)
        #expect(!scroll2)
        coalescer.completeScrollStep(phase: [], selectedItemID: idA, didMutate: true, timestamp: 10.2)

        // Exceeding timeout starts a fresh undo step.
        let scroll3 = coalescer.beginScrollStep(phase: [], selectedItemID: idA, timestamp: 10.7)
        #expect(scroll3)
        coalescer.completeScrollStep(phase: [], selectedItemID: idA, didMutate: true, timestamp: 10.7)

        // Changing target selection starts a fresh undo step even within the timeout window.
        let scroll4 = coalescer.beginScrollStep(phase: [], selectedItemID: idB, timestamp: 10.8)
        #expect(scroll4)
        coalescer.completeScrollStep(phase: [], selectedItemID: idB, didMutate: true, timestamp: 10.8)

        // Starting a slider drag resets scroll coalescing.
        coalescer.setSliderEditing(true, selectedItemID: idB)
        #expect(!coalescer.isScrollCoalescing)
        coalescer.setSliderEditing(false, selectedItemID: idB)
        #expect(!coalescer.isSliderEditing)

        // Continuous trackpad phases (.began -> .changed across >0.45s -> .ended) stay coalesced.
        let trackBegan = coalescer.beginScrollStep(phase: .began, selectedItemID: idA, willMutate: false, timestamp: 20.0)
        #expect(!trackBegan)
        let trackChange1 = coalescer.beginScrollStep(phase: .changed, selectedItemID: idA, timestamp: 20.1)
        #expect(trackChange1)
        coalescer.completeScrollStep(phase: .changed, selectedItemID: idA, didMutate: true, timestamp: 20.1)
        let trackChange2 = coalescer.beginScrollStep(phase: .changed, selectedItemID: idA, timestamp: 22.5)
        #expect(!trackChange2)
        coalescer.completeScrollStep(phase: .changed, selectedItemID: idA, didMutate: true, timestamp: 22.5)
        let trackEnded = coalescer.beginScrollStep(phase: .ended, selectedItemID: idA, timestamp: 22.6)
        #expect(!trackEnded)
        #expect(!coalescer.isScrollCoalescing)

        // Invalid coalesce interval sanitizes back to default.
        let fallback = AnnotationUndoCoalescer(scrollCoalesceInterval: .nan)
        #expect(fallback.scrollCoalesceInterval == AnnotationUndoCoalescer.defaultScrollCoalesceInterval)
    }

    @Test func undoCoalescerCollapsesDocumentSnapshotsAcrossScrollAndSliderBursts() {
        let doc = AnnotationDocument()
        let item = AnnotationItem(
            kind: .rectangle(CGRect(x: 10, y: 10, width: 100, height: 60)),
            style: AnnotationStyle(color: .red, size: .small)
        )
        doc.commit(item)
        var coalescer = AnnotationUndoCoalescer()

        // 5 rapid scroll steps -> 1 undo snapshot.
        for step in 1...5 {
            let nextSize = StrokeSize(progress: 0.25 + CGFloat(step) * 0.05)
            let t = 100.0 + Double(step) * 0.05
            let recordUndo = coalescer.beginScrollStep(phase: [], selectedItemID: doc.selectedID, timestamp: t)
            let mutated = doc.updateSelectedStyle(recordUndo: recordUndo) { $0.size = nextSize }
            coalescer.completeScrollStep(phase: [], selectedItemID: doc.selectedID, didMutate: mutated, timestamp: t)
        }

        // 5 slider drag ticks -> 1 undo snapshot.
        coalescer.beginSliderDrag(selectedItemID: doc.selectedID)
        for step in 1...5 {
            let nextSize = StrokeSize(progress: 0.55 + CGFloat(step) * 0.05)
            let recordUndo = coalescer.shouldRecordUndoForSliderChange(selectedItemID: doc.selectedID)
            let mutated = doc.updateSelectedStyle(recordUndo: recordUndo) { $0.size = nextSize }
            coalescer.recordSliderChange(selectedItemID: doc.selectedID, didMutate: mutated)
        }
        coalescer.endSliderDrag()

        // First undo reverts entire slider drag back to end of scroll burst (0.50).
        #expect(doc.undo())
        #expect(doc.selectedItem?.style.size == StrokeSize(progress: 0.50))

        // Second undo reverts entire scroll burst back to initial `.small`.
        #expect(doc.undo())
        #expect(doc.selectedItem?.style.size == .small)
    }

    // MARK: - Progressive Escape Resolution

    @Test func resolveEscapeActionFollowsStrictPriorityOrder() {
        // 1. Inline text editor always takes highest priority.
        #expect(AnnotationInteractionHelpers.resolveEscapeAction(
            isEditingText: true,
            isDraggingToolbar: true,
            hasActiveDrag: true,
            activeTool: .pen
        ) == .exitInlineText)

        // 2. Toolbar drag beats active canvas drag and drawing tool.
        #expect(AnnotationInteractionHelpers.resolveEscapeAction(
            isEditingText: false,
            isDraggingToolbar: true,
            hasActiveDrag: true,
            activeTool: .rectangle
        ) == .cancelToolbarDrag)

        // 3. Active canvas drag beats drawing tool.
        #expect(AnnotationInteractionHelpers.resolveEscapeAction(
            isEditingText: false,
            isDraggingToolbar: false,
            hasActiveDrag: true,
            activeTool: .arrow
        ) == .cancelActiveDrag)

        // 4. Every drawing tool exits back to select.
        for tool in AnnotationTool.drawingTools {
            #expect(AnnotationInteractionHelpers.resolveEscapeAction(
                isEditingText: false,
                isDraggingToolbar: false,
                hasActiveDrag: false,
                activeTool: tool
            ) == .exitDrawingTool)
        }

        // 5. Select mode without selection closes or confirms discard; with selection exits selection first.
        #expect(AnnotationInteractionHelpers.resolveEscapeAction(
            isEditingText: false,
            isDraggingToolbar: false,
            hasActiveDrag: false,
            activeTool: .select
        ) == .closeOrConfirmDiscard)

        #expect(AnnotationInteractionHelpers.resolveEscapeAction(
            isEditingText: false,
            isDraggingToolbar: false,
            hasActiveDrag: false,
            activeTool: .select,
            hasSelectedItem: true
        ) == .exitDrawingTool)
    }

    // MARK: - Inline Text Layout & IME Helper

    @Test func liveInlineEditorTextReadsActiveFieldEditorAndEnforcesMaxLength() {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 32))
        field.stringValue = "Plain text"
        #expect(AnnotationInteractionHelpers.liveInlineEditorText(from: field) == "Plain text")

        // When hosted in a window with an active field editor, prefer the live NSTextView buffer
        // (capturing uncommitted IME edits not yet flushed into `field.stringValue`).
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        if let editor = field.currentEditor() as? NSTextView {
            editor.string = "中文输入法未提交"
            #expect(AnnotationInteractionHelpers.liveInlineEditorText(from: field) == "中文输入法未提交")
        }

        // Oversized input is bounded cleanly to `AnnotationItem.maxTextLength`.
        let oversized = String(repeating: "A", count: AnnotationItem.maxTextLength + 250)
        if let editor = field.currentEditor() as? NSTextView {
            editor.string = oversized
        } else {
            field.stringValue = oversized
        }
        let liveBounded = AnnotationInteractionHelpers.liveInlineEditorText(from: field)
        #expect(liveBounded.utf8.count == AnnotationItem.maxTextLength)

        let enforced = AnnotationInteractionHelpers.enforceInlineEditorTextLimit(on: field)
        #expect(enforced.utf8.count == AnnotationItem.maxTextLength)
        #expect(field.stringValue.utf8.count == AnnotationItem.maxTextLength)
    }

    @Test func measureInlineTextLayoutMatchesCommittedWrappingAndSanitizesInputs() {
        let origin = CGPoint(x: 40, y: 220)
        let shortLayout = AnnotationInteractionHelpers.measureInlineTextLayout(
            origin: origin,
            text: "Hi",
            fontSize: 18,
            maxAvailableWidth: 260,
            maxAvailableHeight: 200
        )
        #expect(shortLayout.measureWidth == 248)
        #expect(shortLayout.frame.minX == origin.x)
        #expect(shortLayout.frame.maxY == origin.y)
        #expect(shortLayout.frame.width >= 88 && shortLayout.frame.width <= 260)
        #expect(shortLayout.frame.height >= ceil(18 * 1.45))

        // Long text wraps at `measureWidth` and grows height relative to single-line text.
        let wrappedText = "The quick brown fox jumps over the lazy dog repeatedly to force wrapping across multiple lines."
        let wrappedLayout = AnnotationInteractionHelpers.measureInlineTextLayout(
            origin: origin,
            text: wrappedText,
            fontSize: 18,
            maxAvailableWidth: 180,
            maxAvailableHeight: 220
        )
        #expect(wrappedLayout.measureWidth == 168)
        #expect(wrappedLayout.frame.width <= 180)
        #expect(wrappedLayout.frame.height > shortLayout.frame.height)

        // Trailing newline (Shift+Enter) immediately expands editor height for the new empty line.
        let trailingNewlineLayout = AnnotationInteractionHelpers.measureInlineTextLayout(
            origin: origin,
            text: "Line 1\n",
            fontSize: 18,
            maxAvailableWidth: 260,
            maxAvailableHeight: 200
        )
        #expect(trailingNewlineLayout.frame.height > shortLayout.frame.height)

        // Committed item using `textMaxWidth: wrappedLayout.measureWidth` wraps within the exact measureWidth.
        let style = AnnotationStyle(color: .white, size: StrokeSize(progress: 0.35))
        let styleLayout = AnnotationInteractionHelpers.measureInlineTextLayout(
            origin: origin,
            text: wrappedText,
            fontSize: style.size.fontSize,
            maxAvailableWidth: 180,
            maxAvailableHeight: 400
        )
        let committed = AnnotationItem(
            kind: .text(origin: origin, content: wrappedText),
            style: style,
            textMaxWidth: styleLayout.measureWidth
        )
        #expect(committed.boundingBox.width <= styleLayout.frame.width)
        #expect(abs((committed.boundingBox.height + 6) - styleLayout.frame.height) <= 1)

        // Non-finite and tiny constraints stay finite and usable.
        let safeLayout = AnnotationInteractionHelpers.measureInlineTextLayout(
            origin: CGPoint(x: CGFloat.nan, y: CGFloat.infinity),
            text: "Safe",
            fontSize: .nan,
            maxAvailableWidth: -50,
            maxAvailableHeight: .nan
        )
        #expect(safeLayout.frame.origin.x.isFinite && safeLayout.frame.origin.y.isFinite)
        #expect(safeLayout.frame.width >= 24 && safeLayout.frame.height >= 18)
        #expect(safeLayout.measureWidth == 24)
    }

    // MARK: - Shared Draft Updates & Interaction Helpers

    @Test func updateDraftItemHandlesShapesArrowsMosaicAndClamping() throws {
        let doc = AnnotationDocument()
        let style = AnnotationStyle(color: .blue, size: .medium, mosaicMode: .blur)
        let bounds = CGRect(x: 10, y: 10, width: 200, height: 150)

        // Rectangle constrained square + clamped to bounds + shrinking returns union dirty rect.
        doc.draft = AnnotationItem(kind: .rectangle(CGRect(origin: CGPoint(x: 50, y: 50), size: .zero)), style: style)
        let rectDirty1 = try #require(AnnotationInteractionHelpers.updateDraftItem(
            doc,
            tool: .rectangle,
            origin: CGPoint(x: 50, y: 50),
            current: CGPoint(x: 180, y: 120),
            constrain: true,
            within: bounds,
            mosaicMode: .pixelate
        ))
        // Available Y from 50 to 160 is 110, so square caps side to 110.
        #expect(rectDirty1 == CGRect(x: 50, y: 50, width: 110, height: 110))
        #expect(doc.draft?.kind == .rectangle(CGRect(x: 50, y: 50, width: 110, height: 110)))

        // Identical update returns nil (no-op).
        #expect(AnnotationInteractionHelpers.updateDraftItem(
            doc,
            tool: .rectangle,
            origin: CGPoint(x: 50, y: 50),
            current: CGPoint(x: 180, y: 120),
            constrain: true,
            within: bounds,
            mosaicMode: .pixelate
        ) == nil)

        // Shrinking rectangle returns union covering the previous larger box so erased edges redraw.
        let shrinkDirty = try #require(AnnotationInteractionHelpers.updateDraftItem(
            doc,
            tool: .rectangle,
            origin: CGPoint(x: 50, y: 50),
            current: CGPoint(x: 90, y: 80),
            constrain: false,
            within: bounds,
            mosaicMode: .pixelate
        ))
        #expect(shrinkDirty == CGRect(x: 50, y: 50, width: 110, height: 110))
        #expect(doc.draft?.kind == .rectangle(CGRect(x: 50, y: 50, width: 40, height: 30)))

        // Mosaic propagates mosaicMode and clamps inside bounds.
        doc.draft = AnnotationItem(kind: .mosaic(CGRect(origin: CGPoint(x: 20, y: 20), size: .zero), .pixelate), style: style)
        let mosaicDirty = try #require(AnnotationInteractionHelpers.updateDraftItem(
            doc,
            tool: .mosaic,
            origin: CGPoint(x: 20, y: 20),
            current: CGPoint(x: 500, y: 500),
            constrain: false,
            within: bounds,
            mosaicMode: .blur
        ))
        #expect(mosaicDirty == CGRect(x: 20, y: 20, width: 190, height: 140))
        #expect(doc.draft?.kind == .mosaic(CGRect(x: 20, y: 20, width: 190, height: 140), .blur))

        // Arrow with 15-degree snap stays inside bounds.
        doc.draft = AnnotationItem(kind: .arrow(start: CGPoint(x: 30, y: 30), end: CGPoint(x: 30, y: 30)), style: style)
        let arrowDirty = try #require(AnnotationInteractionHelpers.updateDraftItem(
            doc,
            tool: .arrow,
            origin: CGPoint(x: 30, y: 30),
            current: CGPoint(x: 130, y: 34),
            constrain: true,
            within: bounds,
            mosaicMode: .pixelate
        ))
        if case let .arrow(start, end) = doc.draft?.kind {
            #expect(start == CGPoint(x: 30, y: 30))
            #expect(abs(end.y - 30) < 0.01)
            #expect(bounds.contains(end))
        } else {
            Issue.record("Expected arrow draft")
        }
        #expect(arrowDirty.minX == 30)

        // Pen draft clamps out-of-bounds points into `bounds` and rejects tool mismatch.
        doc.draft = AnnotationItem(kind: .pen([CGPoint(x: 50, y: 50)]), style: style)
        #expect(AnnotationInteractionHelpers.updateDraftItem(
            doc,
            tool: .highlighter,
            origin: CGPoint(x: 50, y: 50),
            current: CGPoint(x: 100, y: 100),
            constrain: false,
            within: bounds,
            mosaicMode: .pixelate
        ) == nil)
        let penDirty = try #require(AnnotationInteractionHelpers.updateDraftItem(
            doc,
            tool: .pen,
            origin: CGPoint(x: 50, y: 50),
            current: CGPoint(x: 999, y: -50),
            constrain: false,
            within: bounds,
            mosaicMode: .pixelate
        ))
        if case let .pen(pts) = doc.draft?.kind {
            #expect(pts.last == CGPoint(x: bounds.maxX, y: bounds.minY))
        } else {
            Issue.record("Expected pen draft")
        }
        #expect(penDirty.contains(CGPoint(x: bounds.maxX, y: bounds.minY)))
    }

    @Test func sharedDraftValidationTranslationDuplicationHitTestAndScrollDelta() {
        let style = AnnotationStyle()
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)

        // isMeaningfulDraft thresholds.
        #expect(!AnnotationInteractionHelpers.isMeaningfulDraft(
            AnnotationItem(kind: .rectangle(CGRect(x: 10, y: 10, width: 2, height: 2)), style: style),
            tool: .rectangle
        ))
        #expect(AnnotationInteractionHelpers.isMeaningfulDraft(
            AnnotationItem(kind: .rectangle(CGRect(x: 10, y: 10, width: 4, height: 4)), style: style),
            tool: .rectangle
        ))
        #expect(!AnnotationInteractionHelpers.isMeaningfulDraft(
            AnnotationItem(kind: .arrow(start: CGPoint(x: 0, y: 0), end: CGPoint(x: 2, y: 2)), style: style),
            tool: .arrow
        ))
        #expect(AnnotationInteractionHelpers.isMeaningfulDraft(
            AnnotationItem(kind: .arrow(start: CGPoint(x: 0, y: 0), end: CGPoint(x: 5, y: 0)), style: style),
            tool: .arrow
        ))
        #expect(!AnnotationInteractionHelpers.isMeaningfulDraft(
            AnnotationItem(kind: .pen([CGPoint(x: 0, y: 0)]), style: style),
            tool: .pen
        ))
        #expect(AnnotationInteractionHelpers.isMeaningfulDraft(
            AnnotationItem(kind: .pen([CGPoint(x: 0, y: 0), CGPoint(x: 3, y: 0)]), style: style),
            tool: .pen
        ))

        // clampedTranslation keeps box inside bounds.
        let clamped = AnnotationInteractionHelpers.clampedTranslation(
            for: CGRect(x: 80, y: 10, width: 20, height: 20),
            desired: CGSize(width: 50, height: -50),
            within: bounds
        )
        #expect(clamped == CGSize(width: 0, height: -10))

        // duplicateItem reverses offset near bottom-right corner and advances counter numbers.
        let cornerCounter = AnnotationItem(kind: .counter(center: CGPoint(x: 90, y: 10), number: 1), style: style)
        let dupCounter = AnnotationInteractionHelpers.duplicateItem(cornerCounter, nextCounterNumber: 2, within: bounds)
        #expect(dupCounter.id != cornerCounter.id)
        if case let .counter(center, number) = dupCounter.kind {
            #expect(number == 2)
            #expect(center.x < 90 || center.y > 10)
        } else {
            Issue.record("Expected duplicated counter")
        }

        // duplicateItem preserves textMaxWidth.
        let textItem = AnnotationItem(
            kind: .text(origin: CGPoint(x: 10, y: 80), content: "Label"),
            style: style,
            textMaxWidth: 140
        )
        let dupText = AnnotationInteractionHelpers.duplicateItem(textItem, nextCounterNumber: 1, within: bounds)
        #expect(dupText.textMaxWidth == 140)

        // hitEditableItem ignores pen/highlighter and filters to matching tool or selected item.
        let doc = AnnotationDocument()
        let rect = AnnotationItem(kind: .rectangle(CGRect(x: 10, y: 10, width: 40, height: 40)), style: style)
        let ellipse = AnnotationItem(kind: .ellipse(CGRect(x: 10, y: 10, width: 40, height: 40)), style: style)
        doc.commit(rect)
        doc.commit(ellipse)
        #expect(AnnotationInteractionHelpers.hitEditableItem(in: doc, activeTool: .pen, at: CGPoint(x: 10, y: 30)) == nil)
        #expect(AnnotationInteractionHelpers.hitEditableItem(in: doc, activeTool: .highlighter, at: CGPoint(x: 10, y: 30)) == nil)
        #expect(AnnotationInteractionHelpers.hitEditableItem(in: doc, activeTool: .select, at: CGPoint(x: 10, y: 30))?.id == ellipse.id)
        doc.selectedID = nil
        #expect(AnnotationInteractionHelpers.hitEditableItem(in: doc, activeTool: .rectangle, at: CGPoint(x: 10, y: 30))?.id == rect.id)

        // scrollProgressDelta handles inversion, horizontal rejection, and precise vs discrete deltas.
        #expect(AnnotationInteractionHelpers.scrollProgressDelta(deltaY: 0, deltaX: 0, isPrecise: true, isDirectionInverted: false) == nil)
        #expect(AnnotationInteractionHelpers.scrollProgressDelta(deltaY: 2, deltaX: 5, isPrecise: true, isDirectionInverted: false) == nil)
        #expect(AnnotationInteractionHelpers.scrollProgressDelta(deltaY: .nan, deltaX: 0, isPrecise: true, isDirectionInverted: false) == nil)
        #expect(AnnotationInteractionHelpers.scrollProgressDelta(deltaY: 10, isPrecise: true, isDirectionInverted: false) == 0.04)
        #expect(AnnotationInteractionHelpers.scrollProgressDelta(deltaY: 10, isPrecise: true, isDirectionInverted: true) == -0.04)
        #expect(AnnotationInteractionHelpers.scrollProgressDelta(deltaY: 1, isPrecise: false, isDirectionInverted: false) == 0.06)
        #expect(AnnotationInteractionHelpers.scrollProgressDelta(deltaY: 1, isPrecise: false, isDirectionInverted: true) == -0.06)
    }
}
