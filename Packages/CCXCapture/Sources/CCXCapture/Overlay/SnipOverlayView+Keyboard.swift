import AppKit
import CCXAnnotate
import CCXCore

extension SnipOverlayView {
    // MARK: - Keyboard & Progressive Escape

    /// Progressive ESC handler:
    /// 1. Dismiss modal shortcut cheat sheet.
    /// 2. Cancel active inline text editor.
    /// 3. Cancel active toolbar drag.
    /// 4. Abort an in-flight annotation draft/move/resize without losing prior annotations.
    /// 5. Exit an active drawing tool or clear an annotation selection back to `.select`.
    /// 6. Otherwise cancel the snip session immediately.
    private func handleEscapeAction() {
        if cheatSheetView != nil {
            dismissCheatSheet()
            return
        }
        let hasActiveAnnotationDrag: Bool = switch activeDrag {
        case .drawing, .movingAnnotation, .resizingAnnotation: true
        case .none, .selectionMachine: false
        }
        switch AnnotationInteractionHelpers.resolveEscapeAction(
            isEditingText: isEditingText,
            isDraggingToolbar: toolbar.isDragging,
            hasActiveDrag: hasActiveAnnotationDrag,
            activeTool: activeTool,
            hasSelectedItem: annotations.selectedID != nil
        ) {
        case .exitInlineText:
            cancelInlineTextEditor()
            refresh()
        case .cancelToolbarDrag:
            toolbar.cancelDragging()
            refresh()
        case .cancelActiveDrag:
            cancelActiveAnnotationDrag()
        case .exitDrawingTool:
            undoCoalescer.resetScroll()
            activeTool = .select
            setSelectedAnnotationID(nil)
            refresh()
        case .closeOrConfirmDiscard:
            onFinish?(.cancel)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        handleEscapeAction()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown {
            pendingShiftColorCycle = false
            if cheatSheetView != nil {
                if event.keyCode == 53 || Self.isQuestionMarkKeyEvent(event) {
                    dismissCheatSheet()
                }
                return true
            }
        }
        if handleCommandKeyEquivalent(with: event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func handleCommandKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let char = event.charactersIgnoringModifiers?.lowercased()

        if isEditingText {
            if flags == .command && char == "w" {
                cancelInlineTextEditor()
                onFinish?(.cancel)
                return true
            }
            if flags == .command && (event.keyCode == 36 || event.keyCode == 76) {
                commitInlineTextEditor()
                return true
            }
            if let field = inlineEditor, let editor = field.currentEditor() as? NSTextView {
                if flags == [.command, .shift] && char == "z" {
                    editor.undoManager?.redo()
                    resizeInlineEditor(field)
                    return true
                }
                if flags == .command {
                    switch char {
                    case "a":
                        editor.selectAll(nil)
                        return true
                    case "c":
                        editor.copy(nil)
                        return true
                    case "x":
                        editor.cut(nil)
                        resizeInlineEditor(field)
                        return true
                    case "v":
                        editor.paste(nil)
                        resizeInlineEditor(field)
                        return true
                    case "z":
                        editor.undoManager?.undo()
                        resizeInlineEditor(field)
                        return true
                    default:
                        break
                    }
                }
            }
            return false
        }

        if flags == [.command, .shift], char == "z", selectedRect != nil {
            if annotations.redo() {
                undoCoalescer.resetScroll()
                invalidateAnnotationCanvas()
                refresh()
            }
            return true
        }

        if flags == [.command, .shift], char == "s", let rect = selectedRect {
            finish(.quickSave(rect))
            return true
        }

        guard flags == .command else { return false }

        switch char {
        case "a":
            guard case .none = activeDrag, !toolbar.isDragging, machine.isHovering || machine.isSelected else {
                return false
            }
            if machine.isHovering {
                bumpAXEpoch(cancelPending: hasInFlightAXQuery)
                onBeginInteraction?()
            }
            machine.select(bounds)
            toolbarAnchorPoint = lastMousePoint
            lastRefinedLocalRect = nil
            lastRefinedIsOverlayElement = false
            lastAXQueryPoint = nil
            if selectionMode != .snip {
                finish(selectionMode == .record ? .record(bounds) : .ocr(bounds))
                return true
            }
            refresh()
            return true
        case "c":
            if let rect = selectedRect {
                finish(.copy(rect))
                return true
            } else if selectionMode == .snip, machine.isHovering, let sample = currentSample {
                onFinish?(.copyColor(sample, colorFormat))
                return true
            }
            return false
        case "d":
            if let rect = selectedRect, let item = annotations.selectedItem {
                let oldBox = item.boundingBox
                let copy = AnnotationInteractionHelpers.duplicateItem(
                    item,
                    nextCounterNumber: annotations.nextCounterNumber,
                    within: rect
                )
                annotations.commit(copy)
                invalidateAnnotations(rect: Self.unionRect(oldBox, copy.boundingBox))
                refresh()
                return true
            }
            return false
        case "s":
            if let rect = selectedRect {
                finish(.save(rect))
                return true
            }
            return false
        case "z":
            if selectedRect != nil {
                if annotations.undo() {
                    undoCoalescer.resetScroll()
                    invalidateAnnotationCanvas()
                    refresh()
                }
                return true
            }
            return false
        case "w":
            onFinish?(.cancel)
            return true
        default:
            return false
        }
    }

    override func keyDown(with event: NSEvent) {
        pendingShiftColorCycle = false

        if cheatSheetView != nil {
            if event.keyCode == 53 || Self.isQuestionMarkKeyEvent(event) {
                dismissCheatSheet()
            }
            return
        }

        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let characters = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if isEditingText {
            if event.keyCode == 53 {
                cancelInlineTextEditor()
                refresh()
                return
            }
            super.keyDown(with: event)
            return
        }

        let step: CGFloat = flags.contains(.shift) ? 10 : 1
        let resizeEdges = flags.contains(.option) && selectedRect != nil && annotations.selectedItem == nil
        switch event.keyCode {
        case 53: // Escape
            handleEscapeAction()
            return
        default:
            break
        }

        if Self.isQuestionMarkKeyEvent(event) {
            toggleCheatSheet()
            return
        }

        switch event.keyCode {
        case 49: // Space (moves in-flight selection origin while dragging)
            if case .dragging = machine.state {
                isSpaceDown = true
                refresh()
            }
            return
        case 36, 76: // Return, keypad Enter
            if let rect = selectedRect { finish(.pin(rect)) }
            return
        case 51, 117: // Delete, Forward Delete
            if selectedRect != nil, annotations.deleteSelected() {
                undoCoalescer.resetScroll()
                invalidateAnnotationCanvas()
                refresh()
                return
            }
        case 123:
            if resizeEdges { resizeSelection(dw: -step, dh: 0) } else { nudgeSelectionOrAnnotation(dx: -step, dy: 0) }
            return
        case 124:
            if resizeEdges { resizeSelection(dw: step, dh: 0) } else { nudgeSelectionOrAnnotation(dx: step, dy: 0) }
            return
        case 125:
            if resizeEdges { resizeSelection(dw: 0, dh: -step) } else { nudgeSelectionOrAnnotation(dx: 0, dy: -step) }
            return
        case 126:
            if resizeEdges { resizeSelection(dw: 0, dh: step) } else { nudgeSelectionOrAnnotation(dx: 0, dy: step) }
            return
        default: break
        }

        if handleCommandKeyEquivalent(with: event) {
            return
        }

        if flags.isEmpty, machine.isHovering, characters == "r",
           let prev = previousSelectionRect?.intersection(bounds),
           !prev.isNull, prev.width >= 2, prev.height >= 2 {
            bumpAXEpoch(cancelPending: hasInFlightAXQuery)
            onBeginInteraction?()
            machine.select(prev)
            toolbarAnchorPoint = lastMousePoint
            lastRefinedLocalRect = nil
            lastRefinedIsOverlayElement = false
            lastAXQueryPoint = nil
            if selectionMode != .snip {
                finish(selectionMode == .record ? .record(prev) : .ocr(prev))
                return
            }
            refresh()
            return
        }

        if flags.isEmpty, let rect = selectedRect {
            if characters == "d" {
                finish(.delayedSnip(rect, toolbar.delayedSnipDuration))
                return
            }
            if characters == "l" {
                finish(.scroll(rect))
                return
            }
            if characters == "r" {
                finish(.record(rect))
                return
            }
            if characters == "t" {
                finish(.ocr(rect))
                return
            }
            if characters == "v" {
                setActiveTool(.select)
                return
            }
            if (characters == "[" || characters == "]"),
               (activeTool.showsStyleBar || annotations.selectedItem != nil || isEditingText) {
                let delta: CGFloat = (characters == "]") ? 0.08 : -0.08
                let baseSize = isEditingText ? currentStyle.size : (annotations.selectedItem?.style.size ?? currentStyle.size)
                let nextSize = baseSize.adjusted(byProgressDelta: delta)
                undoCoalescer.resetScroll()
                _ = applyStrokeSize(nextSize, recordUndo: true, showHUD: true)
                return
            }
            if let tool = AnnotationTool.forNumberKey(characters) {
                selectOrToggleTool(tool)
                return
            }
        }

        if (flags.isEmpty || flags == .shift) && characters == "c" {
            if selectionMode == .snip, machine.isHovering, !magnifier.isHidden, let sample = currentSample {
                onFinish?(.copyColor(sample, colorFormat))
            }
        } else {
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            let wasDown = isSpaceDown
            isSpaceDown = false
            if wasDown { refresh() }
            return
        }
        super.keyUp(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let shift = mods.contains(.shift)
        let otherModifiers = mods.subtracting(.shift)
        let changed = shift != isShiftDown

        if shift && !isShiftDown {
            pendingShiftColorCycle = selectionMode == .snip
                && machine.isHovering
                && cheatSheetView == nil
                && !isEditingText
                && otherModifiers.isEmpty
        } else if shift && !otherModifiers.isEmpty {
            pendingShiftColorCycle = false
        } else if !shift && isShiftDown {
            let shouldCycle = pendingShiftColorCycle
                && selectionMode == .snip
                && machine.isHovering
                && cheatSheetView == nil
                && !isEditingText
                && otherModifiers.isEmpty
            pendingShiftColorCycle = false
            isShiftDown = false
            if shouldCycle {
                colorFormat = colorFormat.next
                onColorFormatChanged?(colorFormat)
                refresh()
                return
            }
        }

        isShiftDown = shift
        guard changed, let point = lastMousePoint else { return }
        switch activeDrag {
        case .selectionMachine:
            switch machine.state {
            case .dragging, .resizing:
                machine.mouseDragged(to: point, constrainSquare: shift, moveOrigin: isSpaceDown)
                refresh()
            case .hovering, .selected, .moving:
                break
            }
        case let .drawing(tool, origin):
            let clamped = clampToSelection(point)
            switch updateDraft(tool: tool, origin: origin, current: clamped, constrain: shift) {
            case .unchanged:
                break
            case let .incremental(paddedSegmentRect):
                invalidateIncrementalAnnotations(paddedOverlayRect: paddedSegmentRect)
            case let .full(dirtyRect):
                invalidateAnnotations(rect: dirtyRect)
                refresh()
            }
        case let .resizingAnnotation(initial, handle, didPushUndo):
            if didPushUndo {
                let clamped = clampToSelection(point)
                let updated = initial.resized(handle: handle, to: clamped, constrain: shift, within: selectedRect)
                annotations.replaceItem(updated, recordUndo: false)
                invalidateAnnotations(rect: updated.boundingBox)
                refresh()
            }
        case .none, .movingAnnotation:
            break
        }
    }

    // MARK: - Selection Nudging, Toolbar Actions & Cheat Sheet

    private func nudge(dx: CGFloat, dy: CGFloat) {
        let before = selectedRect
        if machine.nudge(dx: dx, dy: dy) {
            if let before, let after = selectedRect, let anchor = toolbarAnchorPoint {
                toolbarAnchorPoint = CGPoint(
                    x: anchor.x + (after.minX - before.minX),
                    y: anchor.y + (after.minY - before.minY)
                )
            }
            refresh()
        }
    }

    private func resizeSelection(dw: CGFloat, dh: CGFloat) {
        let before = selectedRect
        if machine.resizeBy(dw: dw, dh: dh) {
            if let before, let after = selectedRect, let anchor = toolbarAnchorPoint {
                let tx: CGFloat = before.width > 0 ? min(max((anchor.x - before.minX) / before.width, 0), 1) : 0
                let ty: CGFloat = before.height > 0 ? min(max((anchor.y - before.minY) / before.height, 0), 1) : 0
                let nextX = anchor.x + (after.minX - before.minX) * (1 - tx) + (after.maxX - before.maxX) * tx
                let nextY = anchor.y + (after.minY - before.minY) * (1 - ty) + (after.maxY - before.maxY) * ty
                toolbarAnchorPoint = CGPoint(
                    x: min(max(nextX, bounds.minX), bounds.maxX),
                    y: min(max(nextY, bounds.minY), bounds.maxY)
                )
            }
            refresh()
        }
    }

    private func nudgeSelectionOrAnnotation(dx: CGFloat, dy: CGFloat) {
        if let selection = selectedRect, let selected = annotations.selectedItem {
            let oldBox = selected.boundingBox
            let clamped = AnnotationInteractionHelpers.clampedTranslation(
                for: oldBox,
                desired: CGSize(width: dx, height: dy),
                within: selection
            )
            guard clamped.width != 0 || clamped.height != 0 else { return }
            let moved = selected.translated(by: clamped)
            annotations.replaceItem(moved, recordUndo: true)
            invalidateAnnotations(rect: oldBox.union(moved.boundingBox))
            refresh()
        } else {
            nudge(dx: dx, dy: dy)
        }
    }

    func handleToolbar(_ action: AnnotationToolbarAction) {
        switch action {
        case .undo:
            commitInlineTextEditor()
            if annotations.undo() {
                undoCoalescer.resetScroll()
                invalidateAnnotationCanvas()
                refresh()
            }
        case .redo:
            commitInlineTextEditor()
            if annotations.redo() {
                undoCoalescer.resetScroll()
                invalidateAnnotationCanvas()
                refresh()
            }
        case let .delayedSnip(duration):
            if let rect = selectedRect { finish(.delayedSnip(rect, duration)) }
        case .scroll:
            if let rect = selectedRect { finish(.scroll(rect)) }
        case .record:
            if let rect = selectedRect { finish(.record(rect)) }
        case .ocr:
            if let rect = selectedRect { finish(.ocr(rect)) }
        case .pin:
            if let rect = selectedRect { finish(.pin(rect)) }
        case .done, .closePin:
            break
        case .copy:
            if let rect = selectedRect { finish(.copy(rect)) }
        case .save:
            if let rect = selectedRect { finish(.save(rect)) }
        case .cancel:
            cancelInlineTextEditor()
            onFinish?(.cancel)
        }
    }

    private static func isQuestionMarkKeyEvent(_ event: NSEvent) -> Bool {
        let disallowed = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.command, .control, .option])
        guard disallowed.isEmpty else { return false }
        if event.characters == "?" { return true }
        return event.modifierFlags.contains(.shift) && event.charactersIgnoringModifiers == "/"
    }

    private func toggleCheatSheet() {
        if cheatSheetView != nil {
            dismissCheatSheet()
        } else {
            presentCheatSheet()
        }
    }

    private static func cheatSheetEntries(for mode: SnipSelectionMode) -> [ShortcutCheatSheetEntry] {
        switch mode {
        case .snip:
            return ShortcutCheatSheetView.snipOverlayEntries
        case .ocr:
            return [
                ShortcutCheatSheetEntry(keys: "Click / Drag", description: CCXL10n.text("Recognize window or region", zh: "识别窗口或框选区域")),
                ShortcutCheatSheetEntry(keys: "⌘A", description: CCXL10n.text("Recognize full screen", zh: "识别整个屏幕")),
                ShortcutCheatSheetEntry(keys: "R", description: CCXL10n.text("Repeat last region", zh: "复用上次选区")),
                ShortcutCheatSheetEntry(keys: "Space + Drag", description: CCXL10n.text("Reposition selection", zh: "拖动调整选区位置")),
                ShortcutCheatSheetEntry(keys: "Shift + Drag", description: CCXL10n.text("Lock 1:1 square", zh: "锁定 1:1 正方形")),
                ShortcutCheatSheetEntry(keys: "Esc", description: CCXL10n.text("Cancel Quick OCR", zh: "取消快速识字")),
            ]
        case .record:
            return [
                ShortcutCheatSheetEntry(keys: "Click / Drag", description: CCXL10n.text("Record window or region", zh: "录制窗口或框选区域")),
                ShortcutCheatSheetEntry(keys: "⌘A", description: CCXL10n.text("Record full screen", zh: "录制整个屏幕")),
                ShortcutCheatSheetEntry(keys: "R", description: CCXL10n.text("Repeat last region", zh: "复用上次选区")),
                ShortcutCheatSheetEntry(keys: "Space + Drag", description: CCXL10n.text("Reposition selection", zh: "拖动调整选区位置")),
                ShortcutCheatSheetEntry(keys: "Shift + Drag", description: CCXL10n.text("Lock 1:1 square", zh: "锁定 1:1 正方形")),
                ShortcutCheatSheetEntry(keys: "Esc", description: CCXL10n.text("Cancel recording setup", zh: "取消录屏选区")),
            ]
        }
    }

    private func presentCheatSheet() {
        guard cheatSheetView == nil else { return }
        pendingShiftColorCycle = false
        let hud = ShortcutCheatSheetView(entries: Self.cheatSheetEntries(for: selectionMode))
        hud.wantsLayer = true
        hud.layer?.zPosition = 40
        hud.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hud)
        NSLayoutConstraint.activate([
            hud.centerXAnchor.constraint(equalTo: centerXAnchor),
            hud.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        hud.layoutSubtreeIfNeeded()
        cheatSheetView = hud
    }

    func dismissCheatSheet() {
        cheatSheetView?.removeFromSuperview()
        cheatSheetView = nil
    }

    func finish(_ action: OverlayAction) {
        dismissCheatSheet()
        commitInlineTextEditor()
        onFinish?(action)
    }
}
