import AppKit
import CCXAnnotate
import CCXCore

extension PinAnnotationController {
    // MARK: - Mouse Interactions

    func handleMouseDown(
        at viewPoint: CGPoint,
        clickCount: Int,
        in contentView: NSView,
        panel: PinPanel
    ) -> MouseDownOutcome {
        resumeCursorTrackingIfPaused(on: panel)
        // Clear any orphaned drag/draft left by a lost mouseUp.
        if case .none = activeDrag {} else {
            activeDrag = .none
            document.draft = nil
        }

        let baseSize = panel.baseSize
        let canvasBounds = CGRect(origin: .zero, size: baseSize)
        let canvasPoint = toCanvas(viewPoint, in: contentView.bounds, baseSize: baseSize)
        lastMouseCanvasPoint = canvasPoint

        if inlineEditor != nil {
            commitInlineTextEditor(in: contentView, baseSize: baseSize, on: panel)
            activeDrag = .none
            onNeedRedraw?(nil)
            repositionToolbar(for: panel)
            return .handled
        }

        let handleRadius = hitTolerance(in: contentView.bounds, baseSize: baseSize)
        if let selected = document.selectedItem,
           let handle = selected.hitTestHandle(at: canvasPoint, radius: handleRadius) {
            activeDrag = .resizingAnnotation(initial: selected, handle: handle, didPushUndo: false)
            onNeedRedraw?(nil)
            updateCursor(at: viewPoint, in: contentView.bounds, baseSize: baseSize)
            return .handled
        }

        if let hit = AnnotationInteractionHelpers.hitEditableItem(
            in: document,
            activeTool: activeTool,
            at: canvasPoint,
            tolerance: handleRadius
        ) {
            setSelectedAnnotationID(hit.id, on: panel)
            if activeTool == .select || hit.kind.tool == activeTool {
                currentStyle = hit.style
                onStyleUpdated?(hit.style)
            }
            if clickCount >= 2, case let .text(origin, content) = hit.kind {
                activeDrag = .none
                beginInlineTextEditor(
                    at: origin,
                    existing: hit,
                    initialText: content,
                    canvasBounds: canvasBounds,
                    in: contentView,
                    panel: panel
                )
                return .handled
            }
            activeDrag = .movingAnnotation(initial: hit, startPoint: canvasPoint, didPushUndo: false)
            onNeedRedraw?(nil)
            repositionToolbar(for: panel)
            updateCursor(at: viewPoint, in: contentView.bounds, baseSize: baseSize)
            return .handled
        }

        setSelectedAnnotationID(nil, on: panel)
        if activeTool == .select {
            activeDrag = .none
            if clickCount >= 2 {
                return .doubleClickedEmptyToCommit
            }
            onNeedRedraw?(nil)
            repositionToolbar(for: panel)
            return .passThroughDragPin
        }

        switch activeTool {
        case .select:
            break
        case .counter:
            let badge = AnnotationItem(
                kind: .counter(center: canvasPoint, number: document.nextCounterNumber),
                style: currentStyle
            )
            document.commit(badge)
            activeDrag = .none
        case .text:
            activeDrag = .none
            let maxOriginY = max(4, canvasBounds.maxY - 4)
            let minOriginY = min(canvasBounds.minY + currentStyle.size.fontSize * 1.4, maxOriginY)
            let startOrigin = CGPoint(
                x: min(max(canvasPoint.x, canvasBounds.minX + 4), max(canvasBounds.minX + 4, canvasBounds.maxX - 84)),
                y: min(max(canvasPoint.y + currentStyle.size.fontSize * 0.55, minOriginY), maxOriginY)
            )
            beginInlineTextEditor(
                at: startOrigin,
                existing: nil,
                initialText: "",
                canvasBounds: canvasBounds,
                in: contentView,
                panel: panel
            )
            return .handled
        case .rectangle, .ellipse, .mosaic:
            let kind: AnnotationKind = switch activeTool {
            case .rectangle: .rectangle(CGRect(origin: canvasPoint, size: .zero))
            case .ellipse: .ellipse(CGRect(origin: canvasPoint, size: .zero))
            default: .mosaic(CGRect(origin: canvasPoint, size: .zero), currentStyle.mosaicMode)
            }
            document.draft = AnnotationItem(kind: kind, style: currentStyle)
            activeDrag = .drawing(activeTool, origin: canvasPoint)
        case .arrow:
            document.draft = AnnotationItem(kind: .arrow(start: canvasPoint, end: canvasPoint), style: currentStyle)
            activeDrag = .drawing(.arrow, origin: canvasPoint)
        case .pen:
            document.draft = AnnotationItem(kind: .pen([canvasPoint]), style: currentStyle)
            activeDrag = .drawing(.pen, origin: canvasPoint)
        case .highlighter:
            document.draft = AnnotationItem(kind: .highlighter([canvasPoint]), style: currentStyle)
            activeDrag = .drawing(.highlighter, origin: canvasPoint)
        }

        onNeedRedraw?(nil)
        repositionToolbar(for: panel)
        updateCursor(at: viewPoint, in: contentView.bounds, baseSize: baseSize)
        return .handled
    }

    func handleMouseDragged(
        at viewPoint: CGPoint,
        constrain: Bool,
        in contentView: NSView,
        panel: PinPanel
    ) {
        let baseSize = panel.baseSize
        let canvasBounds = CGRect(origin: .zero, size: baseSize)
        let canvasPoint = toCanvas(viewPoint, in: contentView.bounds, baseSize: baseSize)
        lastMouseCanvasPoint = canvasPoint

        let dirtyRect: CGRect?
        switch activeDrag {
        case .none:
            return
        case let .drawing(tool, origin):
            guard let draftDirtyRect = AnnotationInteractionHelpers.updateDraftItem(
                document,
                tool: tool,
                origin: origin,
                current: canvasPoint,
                constrain: constrain,
                within: canvasBounds,
                mosaicMode: currentStyle.mosaicMode
            ) else {
                return
            }
            dirtyRect = draftDirtyRect
        case let .movingAnnotation(initial, startPoint, didPushUndo):
            let rawDelta = CGSize(width: canvasPoint.x - startPoint.x, height: canvasPoint.y - startPoint.y)
            let delta = AnnotationInteractionHelpers.clampedTranslation(
                for: initial.boundingBox,
                desired: rawDelta,
                within: canvasBounds
            )
            if !didPushUndo && hypot(delta.width, delta.height) >= 1 {
                document.beginMutationSnapshot()
                activeDrag = .movingAnnotation(initial: initial, startPoint: startPoint, didPushUndo: true)
            }
            if case let .movingAnnotation(_, _, pushed) = activeDrag, pushed {
                let oldBox = document.selectedItem?.boundingBox ?? initial.boundingBox
                let moved = initial.translated(by: delta)
                document.replaceItem(moved, recordUndo: false)
                dirtyRect = oldBox.union(moved.boundingBox)
            } else {
                return
            }
        case let .resizingAnnotation(initial, handle, didPushUndo):
            if !didPushUndo {
                document.beginMutationSnapshot()
                activeDrag = .resizingAnnotation(initial: initial, handle: handle, didPushUndo: true)
            }
            let oldBox = document.selectedItem?.boundingBox ?? initial.boundingBox
            let updated = initial.resized(handle: handle, to: canvasPoint, constrain: constrain, within: canvasBounds)
            document.replaceItem(updated, recordUndo: false)
            dirtyRect = oldBox.union(updated.boundingBox)
        }

        onNeedRedraw?(dirtyRect)
    }

    func handleMouseUp(at viewPoint: CGPoint, in contentView: NSView, panel: PinPanel) {
        let canvasPoint = toCanvas(viewPoint, in: contentView.bounds, baseSize: panel.baseSize)
        lastMouseCanvasPoint = canvasPoint

        if case .none = activeDrag {
            updateCursor(at: viewPoint, in: contentView.bounds, baseSize: panel.baseSize)
            return
        }

        if case let .drawing(tool, _) = activeDrag {
            if let draft = document.draft, AnnotationInteractionHelpers.isMeaningfulDraft(draft, tool: tool) {
                document.commit(draft)
            } else {
                document.draft = nil
            }
        }

        activeDrag = .none
        onNeedRedraw?(nil)
        repositionToolbar(for: panel)
        updateCursor(at: viewPoint, in: contentView.bounds, baseSize: panel.baseSize)
    }

    func handleMouseMoved(at viewPoint: CGPoint, in contentView: NSView, baseSize: CGSize) {
        guard !isCursorOverridePaused else { return }
        lastMouseCanvasPoint = toCanvas(viewPoint, in: contentView.bounds, baseSize: baseSize)
        updateCursor(at: viewPoint, in: contentView.bounds, baseSize: baseSize)
    }

    func handleMouseExited() {
        lastMouseCanvasPoint = nil
        let hadOverride = lastCursor != nil
        lastCursor = nil
        if !isCursorOverridePaused, hadOverride {
            NSCursor.arrow.set()
        }
    }

    /// Returns `true` when right-click closed an editor or exited an active drawing tool;
    /// returns `false` when in `.select` tool so the pin's context menu can appear.
    func handleRightMouseDown(on panel: PinPanel) -> Bool {
        if isEditingText {
            cancelInlineTextEditor(in: hostContentView)
            onNeedRedraw?(nil)
            repositionToolbar(for: panel)
            return true
        }
        if activeTool.isDrawingTool {
            setActiveTool(.select, on: panel)
            return true
        }
        return false
    }

    // MARK: - Scroll Thickness & Keyboard

    @discardableResult
    func handleScrollThickness(_ event: NSEvent, on panel: PinPanel) -> Bool {
        if case .none = activeDrag {} else { return true }
        guard shouldShowStyleBar else { return false }
        // Consume trackpad momentum so leftover inertia never falls through to PinPanel zoom.
        guard event.momentumPhase.isEmpty else { return true }

        guard let progressDelta = AnnotationInteractionHelpers.scrollProgressDelta(
            deltaY: event.scrollingDeltaY,
            deltaX: event.scrollingDeltaX,
            isPrecise: event.hasPreciseScrollingDeltas,
            isDirectionInverted: event.isDirectionInvertedFromDevice
        ) else {
            if event.phase.contains(.began) || event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                undoCoalescer.resetScroll()
            }
            return true
        }

        let baseSize = isEditingText ? currentStyle.size : (document.selectedItem?.style.size ?? currentStyle.size)
        let nextSize = baseSize.adjusted(byProgressDelta: progressDelta)
        let targetID = document.selectedID
        let shouldRecordUndo = undoCoalescer.beginScrollStep(
            phase: event.phase,
            selectedItemID: targetID,
            isEditingText: isEditingText,
            willMutate: nextSize != baseSize,
            timestamp: event.timestamp
        )
        let mutated = applyStrokeSize(nextSize, recordUndo: shouldRecordUndo, showHUD: true, on: panel)
        undoCoalescer.completeScrollStep(
            phase: event.phase,
            selectedItemID: targetID,
            didMutate: mutated,
            timestamp: event.timestamp
        )
        return true
    }

    @discardableResult
    func duplicateSelectedAnnotation(on panel: PinPanel) -> Bool {
        guard !isEditingText, let item = document.selectedItem else { return false }
        let copy = AnnotationInteractionHelpers.duplicateItem(
            item,
            nextCounterNumber: document.nextCounterNumber,
            within: CGRect(origin: .zero, size: panel.baseSize)
        )
        document.commit(copy)
        undoCoalescer.resetAll()
        onNeedRedraw?(nil)
        repositionToolbar(for: panel)
        return true
    }

    func handleEscape(on panel: PinPanel) {
        let hasActiveDrag: Bool = if case .none = activeDrag { false } else { true }
        switch AnnotationInteractionHelpers.resolveEscapeAction(
            isEditingText: isEditingText,
            isDraggingToolbar: toolbarView?.isDragging == true,
            hasActiveDrag: hasActiveDrag,
            activeTool: activeTool,
            hasSelectedItem: document.selectedID != nil
        ) {
        case .exitInlineText:
            cancelInlineTextEditor(in: hostContentView)
            onNeedRedraw?(nil)
            repositionToolbar(for: panel)
        case .cancelToolbarDrag:
            toolbarView?.cancelDragging()
            repositionToolbar(for: panel)
        case .cancelActiveDrag:
            switch activeDrag {
            case .drawing:
                let oldBox = document.draft?.boundingBox
                document.draft = nil
                activeDrag = .none
                onNeedRedraw?(oldBox)
                repositionToolbar(for: panel)
                refreshCursorAtLastMousePoint(for: panel)
            case let .movingAnnotation(initial, _, didPushUndo),
                 let .resizingAnnotation(initial, _, didPushUndo):
                let oldBox = document.selectedItem?.boundingBox
                if didPushUndo {
                    _ = document.undo()
                } else {
                    document.replaceItem(initial, recordUndo: false)
                }
                activeDrag = .none
                let dirty = oldBox.map { $0.union(initial.boundingBox) } ?? initial.boundingBox
                onNeedRedraw?(dirty)
                repositionToolbar(for: panel)
                refreshCursorAtLastMousePoint(for: panel)
            case .none:
                break
            }
        case .exitDrawingTool:
            let wasSelectTool = activeTool == .select
            setSelectedAnnotationID(nil, on: panel)
            if wasSelectTool {
                onNeedRedraw?(nil)
                repositionToolbar(for: panel)
                refreshCursorAtLastMousePoint(for: panel)
            } else {
                setActiveTool(.select, on: panel)
            }
        case .closeOrConfirmDiscard:
            requestCancelSession(on: panel)
        }
    }

    func handleKeyDown(_ event: NSEvent, on panel: PinPanel) -> Bool {
        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if isEditingText {
            if event.keyCode == 53 {
                handleEscape(on: panel)
                return true
            }
            return false
        }

        if event.keyCode == 53 { // Escape: step back progressively before confirming discard
            handleEscape(on: panel)
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter: commit & hide toolbar
            onToolbarAction?(.done)
            return true
        }
        if event.keyCode == 51 || event.keyCode == 117 { // Delete / Forward Delete
            if document.deleteSelected() {
                undoCoalescer.resetAll()
                onNeedRedraw?(nil)
                repositionToolbar(for: panel)
                return true
            }
        }

        let step: CGFloat = flags.contains(.shift) ? 10 : 1
        if let selected = document.selectedItem, (123...126).contains(event.keyCode) {
            let desired: CGSize = switch event.keyCode {
            case 123: CGSize(width: -step, height: 0)
            case 124: CGSize(width: step, height: 0)
            case 125: CGSize(width: 0, height: -step)
            case 126: CGSize(width: 0, height: step)
            default: .zero
            }
            let canvasBounds = CGRect(origin: .zero, size: panel.baseSize)
            let clamped = AnnotationInteractionHelpers.clampedTranslation(
                for: selected.boundingBox,
                desired: desired,
                within: canvasBounds
            )
            if clamped.width != 0 || clamped.height != 0 {
                document.replaceItem(selected.translated(by: clamped), recordUndo: true)
                onNeedRedraw?(nil)
            }
            return true
        }

        if flags == .command {
            if chars == "z" {
                performUndo(on: panel)
                return true
            }
            if chars == "d", duplicateSelectedAnnotation(on: panel) {
                return true
            }
        }
        if flags == [.command, .shift], chars == "z" {
            performRedo(on: panel)
            return true
        }

        if flags.isEmpty {
            if chars == "e" || chars == " " || event.keyCode == 49 {
                onToolbarAction?(.done)
                return true
            }
            if chars == "v" {
                setActiveTool(.select, on: panel)
                return true
            }
            if chars == "t" {
                onToolbarAction?(.ocr)
                return true
            }
            if (chars == "[" || chars == "]"), shouldShowStyleBar {
                let delta: CGFloat = (chars == "]") ? 0.08 : -0.08
                let baseSize = document.selectedItem?.style.size ?? currentStyle.size
                let nextSize = baseSize.adjusted(byProgressDelta: delta)
                undoCoalescer.resetAll()
                applyStrokeSize(nextSize, recordUndo: true, showHUD: true, on: panel)
                return true
            }
            if let tool = AnnotationTool.forNumberKey(chars) {
                selectOrToggleTool(tool, on: panel)
                return true
            }
        }

        return false
    }

    func handleFlagsChanged(_ event: NSEvent, on panel: PinPanel) -> Bool {
        guard !isEditingText, let canvasPoint = lastMouseCanvasPoint else { return false }
        let constrain = event.modifierFlags.contains(.shift)
        let canvasBounds = CGRect(origin: .zero, size: panel.baseSize)

        switch activeDrag {
        case let .drawing(tool, origin):
            guard tool != .pen && tool != .highlighter else { return false }
            guard let dirtyRect = AnnotationInteractionHelpers.updateDraftItem(
                document,
                tool: tool,
                origin: origin,
                current: canvasPoint,
                constrain: constrain,
                within: canvasBounds,
                mosaicMode: currentStyle.mosaicMode
            ) else {
                return false
            }
            onNeedRedraw?(dirtyRect)
            return true
        case let .resizingAnnotation(initial, handle, didPushUndo):
            guard didPushUndo else { return false }
            let oldBox = document.selectedItem?.boundingBox ?? initial.boundingBox
            let updated = initial.resized(handle: handle, to: canvasPoint, constrain: constrain, within: canvasBounds)
            guard updated != document.selectedItem else { return false }
            document.replaceItem(updated, recordUndo: false)
            onNeedRedraw?(oldBox.union(updated.boundingBox))
            return true
        case .none, .movingAnnotation:
            return false
        }
    }

    // MARK: - Tool, Style & Undo Actions

    private func restoreKeyFocusIfNeeded(on panel: PinPanel?) {
        guard let resolved = panel ?? hostPanel else { return }
        if !resolved.isKeyWindow {
            resolved.makeKey()
        }
        resumeCursorTrackingIfPaused(on: resolved)
    }

    func selectOrToggleTool(_ tool: AnnotationTool, on panel: PinPanel?) {
        restoreKeyFocusIfNeeded(on: panel)
        if let hostContentView, isEditingText {
            commitInlineTextEditor(
                in: hostContentView,
                baseSize: panel?.baseSize ?? hostPanel?.baseSize ?? .zero,
                on: panel ?? hostPanel
            )
        }
        let target: AnnotationTool = (tool != .select && activeTool == tool) ? .select : tool
        setActiveTool(target, on: panel)
    }

    func applyStyle(_ style: AnnotationStyle, on panel: PinPanel?) {
        restoreKeyFocusIfNeeded(on: panel)
        undoCoalescer.resetScroll()
        currentStyle = style
        onStyleUpdated?(style)
        if let field = inlineEditor, let hostContentView, let resolvedPanel = panel ?? hostPanel {
            syncInlineEditorAppearance(field, in: hostContentView, baseSize: resolvedPanel.baseSize)
        } else {
            document.updateSelectedStyle { $0 = style }
        }
        onNeedRedraw?(nil)
        if let panel {
            repositionToolbar(for: panel)
            refreshCursorAtLastMousePoint(for: panel)
        }
    }

    func handleSliderSizeEditingStateChanged(_ editing: Bool) {
        undoCoalescer.setSliderEditing(editing, selectedItemID: document.selectedID)
    }

    func handleToolbarSizeChanged(_ size: StrokeSize, on panel: PinPanel?) {
        restoreKeyFocusIfNeeded(on: panel)
        let targetID = document.selectedID
        let shouldRecordUndo = undoCoalescer.shouldRecordUndoForSliderChange(
            selectedItemID: targetID,
            isEditingText: isEditingText
        )
        let mutated = applyStrokeSize(size, recordUndo: shouldRecordUndo, showHUD: true, on: panel)
        undoCoalescer.recordSliderChange(selectedItemID: targetID, didMutate: mutated)
    }

    @discardableResult
    func applyStrokeSize(
        _ size: StrokeSize,
        recordUndo: Bool,
        showHUD: Bool,
        on panel: PinPanel?
    ) -> Bool {
        currentStyle.size = size
        onStyleUpdated?(currentStyle)

        let mutatedSelected: Bool
        if let field = inlineEditor, let hostContentView, let resolvedPanel = panel ?? hostPanel {
            syncInlineEditorAppearance(field, in: hostContentView, baseSize: resolvedPanel.baseSize)
            mutatedSelected = false
        } else {
            mutatedSelected = document.updateSelectedStyle(recordUndo: recordUndo) { $0.size = size }
        }

        if showHUD {
            let selectedItem = document.selectedItem
            let effectiveTool = isEditingText ? .text : (selectedItem?.kind.tool ?? activeTool)
            let effectiveStyle = isEditingText ? currentStyle : (selectedItem?.style ?? currentStyle)
            onShowHUD?(effectiveTool.formattedSizeHUDLabel(for: size, mosaicMode: effectiveStyle.mosaicMode))
        }

        onNeedRedraw?(nil)
        if let panel {
            syncToolbar(on: panel)
            refreshCursorAtLastMousePoint(for: panel)
        }
        return mutatedSelected
    }

    func setSelectedAnnotationID(_ id: UUID?, on panel: PinPanel?) {
        guard document.selectedID != id else { return }
        document.selectedID = id
        undoCoalescer.resetAll()
    }

    func performUndo(on panel: PinPanel? = nil) {
        restoreKeyFocusIfNeeded(on: panel)
        if let hostContentView {
            commitInlineTextEditor(in: hostContentView, baseSize: panel?.baseSize ?? hostPanel?.baseSize ?? .zero, on: panel ?? hostPanel)
        }
        guard document.undo() else { return }
        undoCoalescer.resetAll()
        onNeedRedraw?(nil)
        if let resolved = panel ?? hostPanel {
            repositionToolbar(for: resolved)
        }
    }

    func performRedo(on panel: PinPanel? = nil) {
        restoreKeyFocusIfNeeded(on: panel)
        if let hostContentView {
            commitInlineTextEditor(in: hostContentView, baseSize: panel?.baseSize ?? hostPanel?.baseSize ?? .zero, on: panel ?? hostPanel)
        }
        guard document.redo() else { return }
        undoCoalescer.resetAll()
        onNeedRedraw?(nil)
        if let resolved = panel ?? hostPanel {
            repositionToolbar(for: resolved)
        }
    }

    // MARK: - Coordinate Conversion & Cursors

    func toCanvas(_ viewPoint: CGPoint, in bounds: CGRect, baseSize: CGSize) -> CGPoint {
        guard baseSize.width.isFinite, baseSize.height.isFinite, baseSize.width > 0, baseSize.height > 0 else {
            return .zero
        }
        guard viewPoint.x.isFinite, viewPoint.y.isFinite,
              bounds.width.isFinite, bounds.height.isFinite
        else { return .zero }
        let sx = bounds.width > 0 ? baseSize.width / bounds.width : 1
        let sy = bounds.height > 0 ? baseSize.height / bounds.height : 1
        return CGPoint(
            x: min(max(viewPoint.x * sx, 0), baseSize.width),
            y: min(max(viewPoint.y * sy, 0), baseSize.height)
        )
    }

    func toView(_ canvasPoint: CGPoint, in bounds: CGRect, baseSize: CGSize) -> CGPoint {
        guard canvasPoint.x.isFinite, canvasPoint.y.isFinite,
              bounds.width.isFinite, bounds.height.isFinite,
              baseSize.width.isFinite, baseSize.height.isFinite
        else { return .zero }
        let vx = baseSize.width > 0 ? bounds.width / baseSize.width : 1
        let vy = baseSize.height > 0 ? bounds.height / baseSize.height : 1
        return CGPoint(x: canvasPoint.x * vx, y: canvasPoint.y * vy)
    }

    func hitTolerance(in bounds: CGRect, baseSize: CGSize) -> CGFloat {
        guard bounds.width.isFinite, bounds.width > 0, baseSize.width.isFinite, baseSize.width > 0 else { return 8 }
        let scale = baseSize.width / bounds.width
        return max(4, min(20, 8 * scale))
    }

    func refreshCursorAtLastMousePoint(for panel: PinPanel) {
        guard isToolbarVisible, !isCursorOverridePaused, let hostContentView, let last = lastMouseCanvasPoint else { return }
        let viewPt = toView(last, in: hostContentView.bounds, baseSize: panel.baseSize)
        updateCursor(at: viewPt, in: hostContentView.bounds, baseSize: panel.baseSize)
    }

    func updateCursor(at viewPoint: CGPoint, in bounds: CGRect, baseSize: CGSize) {
        guard isToolbarVisible, !isCursorOverridePaused else { return }
        if isEditingText, let editor = inlineEditor, editor.frame.contains(viewPoint) {
            setCursor(.iBeam)
            return
        }
        let canvasPoint = toCanvas(viewPoint, in: bounds, baseSize: baseSize)
        let tolerance = hitTolerance(in: bounds, baseSize: baseSize)

        let zoomScale = bounds.width / max(1, baseSize.width)
        let desired: NSCursor
        switch activeDrag {
        case .movingAnnotation:
            desired = .closedHand
        case let .resizingAnnotation(_, handle, _):
            desired = Self.cursor(for: handle)
        case let .drawing(tool, _):
            desired = Self.drawingCursor(for: tool, style: currentStyle, zoomScale: zoomScale)
        case .none:
            if let selected = document.selectedItem, let handle = selected.hitTestHandle(at: canvasPoint, radius: tolerance) {
                desired = Self.cursor(for: handle)
            } else if AnnotationInteractionHelpers.hitEditableItem(
                in: document,
                activeTool: activeTool,
                at: canvasPoint,
                tolerance: tolerance
            ) != nil {
                desired = .openHand
            } else if activeTool == .text {
                desired = .iBeam
            } else if activeTool.isDrawingTool {
                desired = Self.drawingCursor(for: activeTool, style: currentStyle, zoomScale: zoomScale)
            } else {
                desired = .arrow
            }
        }
        setCursor(desired)
    }

    private static func drawingCursor(
        for tool: AnnotationTool,
        style: AnnotationStyle,
        zoomScale: CGFloat
    ) -> NSCursor {
        let safeZoom = (zoomScale.isFinite && zoomScale > 0) ? zoomScale : 1
        switch tool {
        case .pen:
            return BrushCursorCache.shared.cursor(diameter: style.size.lineWidth * safeZoom, kind: .freehand)
        case .highlighter:
            return BrushCursorCache.shared.cursor(diameter: style.size.highlighterWidth * safeZoom, kind: .freehand)
        case .text:
            return .iBeam
        case .select, .rectangle, .ellipse, .arrow, .counter, .mosaic:
            return .crosshair
        }
    }

    private func setCursor(_ cursor: NSCursor) {
        guard lastCursor !== cursor || NSCursor.current != cursor else { return }
        lastCursor = cursor
        cursor.set()
    }

    private static let cachedResizeCursors: [AnnotationHandle: NSCursor] = [
        .topLeft: NSCursor.frameResize(position: .topLeft, directions: .all),
        .top: NSCursor.frameResize(position: .top, directions: .all),
        .topRight: NSCursor.frameResize(position: .topRight, directions: .all),
        .right: NSCursor.frameResize(position: .right, directions: .all),
        .bottomRight: NSCursor.frameResize(position: .bottomRight, directions: .all),
        .bottom: NSCursor.frameResize(position: .bottom, directions: .all),
        .bottomLeft: NSCursor.frameResize(position: .bottomLeft, directions: .all),
        .left: NSCursor.frameResize(position: .left, directions: .all),
    ]

    private static func cursor(for handle: AnnotationHandle) -> NSCursor {
        cachedResizeCursors[handle] ?? .crosshair
    }
}
