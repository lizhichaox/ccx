import AppKit
import CCXAnnotate
import CCXCore
@testable import CCXPin
import XCTest

@MainActor
final class PinInteractionPolishTests: XCTestCase {
    private func makeSolidImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(PinLayout.makeRGBContext(
            width: width,
            height: height,
            preferredColorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        ))
        context.setFillColor(CGColor(srgbRed: 0.85, green: 0.88, blue: 0.92, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func makeStore() -> ClipboardStore {
        ClipboardStore(pasteboard: InMemoryClipboardPasteboard())
    }

    private func makeScrollEvent(
        deltaY: Int32,
        deltaX: Int32 = 0,
        isContinuous: Bool = true,
        momentumPhase: Int64 = 0,
        flags: CGEventFlags = []
    ) throws -> NSEvent {
        let cgEvent = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: isContinuous ? .pixel : .line,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ))
        cgEvent.flags = flags
        cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: isContinuous ? 1 : 0)
        cgEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        return try XCTUnwrap(NSEvent(cgEvent: cgEvent))
    }

    private func makeKeyEvent(
        _ characters: String,
        ignoringModifiers: String? = nil,
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: ignoringModifiers ?? characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    private func makeFlagsChangedEvent(flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 56
        ))
    }

    private func makeMouseEvent(
        _ type: NSEvent.EventType,
        at point: CGPoint,
        clickCount: Int = 1,
        flags: NSEvent.ModifierFlags = [],
        eventNumber: Int = 1
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: eventNumber,
            clickCount: clickCount,
            pressure: type == .mouseMoved ? 0 : 1
        ))
    }

    // MARK: - 1. Scroll-wheel font resizing when re-editing existing text annotation

    func testScrollWheelResizesFontAccumulativelyWhileReEditingExistingTextAnnotation() throws {
        let image = try makeSolidImage(width: 320, height: 220)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 320, height: 220)
        )
        defer { panel.close() }

        panel.currentAnnotationStyle = AnnotationStyle(color: .red, size: StrokeSize(progress: 0.2), mosaicMode: .pixelate)
        panel.showAnnotationToolbar(initialTool: .select)
        let doc = try XCTUnwrap(panel.annotationDocumentForTesting)

        let textItem = AnnotationItem(
            kind: .text(origin: CGPoint(x: 40, y: 140), content: "Editable label"),
            style: AnnotationStyle(color: .red, size: StrokeSize(progress: 0.2), mosaicMode: .pixelate),
            textMaxWidth: 200
        )
        doc.commit(textItem)
        doc.selectedID = textItem.id

        // Double-click the existing text annotation to enter inline re-editing.
        let center = CGPoint(x: textItem.boundingBox.midX, y: textItem.boundingBox.midY)
        panel.contentView?.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: center, clickCount: 2))
        let editor = try XCTUnwrap(panel.inlineEditorForTesting)
        XCTAssertEqual(doc.selectedID, textItem.id)

        // Three upward wheel ticks must accumulate on `currentStyle.size` rather than resetting to `selectedItem`.
        let tick = try makeScrollEvent(deltaY: 1, isContinuous: false)
        let p0 = panel.currentAnnotationStyle.size.progress
        panel.scrollWheel(with: tick)
        let p1 = panel.currentAnnotationStyle.size.progress
        panel.scrollWheel(with: tick)
        let p2 = panel.currentAnnotationStyle.size.progress
        panel.scrollWheel(with: tick)
        let p3 = panel.currentAnnotationStyle.size.progress

        XCTAssertGreaterThan(p1, p0 + 0.04)
        XCTAssertGreaterThan(p2, p1 + 0.04)
        XCTAssertGreaterThan(p3, p2 + 0.04)
        XCTAssertGreaterThan(editor.font?.pointSize ?? 0, textItem.style.size.fontSize)

        // Commit inline edit and verify the accumulated font size is saved on the item.
        let cmdReturn = try makeKeyEvent("\r", keyCode: 36, flags: [.command])
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdReturn))
        XCTAssertNil(panel.inlineEditorForTesting)
        XCTAssertEqual(doc.items.first?.style.size.progress ?? 0, p3, accuracy: 0.001)
    }

    // MARK: - 2. Scrolling over Pin toolbar forwards thickness & clears on detach

    func testScrollingOverPinToolbarAdjustsThicknessAndIgnoresOpacityModifiersAndDetach() throws {
        let image = try makeSolidImage(width: 300, height: 200)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 300, height: 200)
        )
        defer { panel.close() }

        panel.currentAnnotationStyle = AnnotationStyle(color: .red, size: StrokeSize(progress: 0.35), mosaicMode: .pixelate)
        panel.showAnnotationToolbar(initialTool: .rectangle)
        let toolbar = try XCTUnwrap(panel.toolbarViewForTesting)
        XCTAssertNotNil(toolbar.onScrollWheel)

        let before = panel.currentAnnotationStyle.size.progress
        toolbar.scrollWheel(with: try makeScrollEvent(deltaY: 1, isContinuous: false))
        let after = panel.currentAnnotationStyle.size.progress
        XCTAssertGreaterThan(after, before)
        XCTAssertNotNil(panel.lastHUDTextForTesting)

        // Option+scroll and Control+scroll over the toolbar must not alter stroke size.
        toolbar.scrollWheel(with: try makeScrollEvent(deltaY: 1, isContinuous: false, flags: .maskAlternate))
        XCTAssertEqual(panel.currentAnnotationStyle.size.progress, after, accuracy: 0.0001)
        toolbar.scrollWheel(with: try makeScrollEvent(deltaY: 1, isContinuous: false, flags: .maskControl))
        XCTAssertEqual(panel.currentAnnotationStyle.size.progress, after, accuracy: 0.0001)

        // Detaching clears onScrollWheel so stale events are safely ignored.
        panel.closeToolbar(commit: false)
        XCTAssertNil(toolbar.onScrollWheel)
        toolbar.scrollWheel(with: try makeScrollEvent(deltaY: 1, isContinuous: false))
        XCTAssertEqual(panel.currentAnnotationStyle.size.progress, after, accuracy: 0.0001)
    }

    // MARK: - 3. Progressive Esc deselects selected annotation in .select mode

    func testProgressiveEscapeDeselectsAnnotationInSelectModeBeforeConfirmingDiscard() throws {
        let image = try makeSolidImage(width: 300, height: 200)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 300, height: 200)
        )
        defer { panel.close() }

        var confirmCalls = 0
        panel.confirmDiscardAnnotationsHandler = {
            confirmCalls += 1
            return false
        }

        panel.showAnnotationToolbar(initialTool: .select)
        let doc = try XCTUnwrap(panel.annotationDocumentForTesting)
        let toolbar = try XCTUnwrap(panel.toolbarViewForTesting)
        let rectItem = AnnotationItem(
            kind: .rectangle(CGRect(x: 40, y: 40, width: 120, height: 80)),
            style: AnnotationStyle(color: .red, size: .medium, mosaicMode: .pixelate)
        )
        doc.commit(rectItem)

        // Click the rectangle edge in .select mode so it becomes selected and opens the style bar.
        panel.contentView?.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: CGPoint(x: 40, y: 80)))
        panel.contentView?.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: CGPoint(x: 40, y: 80)))
        XCTAssertEqual(panel.activeAnnotationToolForTesting, .select)
        XCTAssertEqual(doc.selectedID, rectItem.id)
        XCTAssertTrue(toolbar.isStyleBarVisible)

        let esc = try makeKeyEvent("\u{1B}", keyCode: 53)

        // First Esc deselects the annotation and collapses the style bar without prompting discard.
        panel.keyDown(with: esc)
        XCTAssertNil(doc.selectedID)
        XCTAssertFalse(toolbar.isStyleBarVisible)
        XCTAssertTrue(panel.isToolbarVisible)
        XCTAssertEqual(confirmCalls, 0)

        // Second Esc reaches close/confirm discard.
        panel.keyDown(with: esc)
        XCTAssertEqual(confirmCalls, 1)
        XCTAssertTrue(panel.isToolbarVisible)
    }

    // MARK: - 4. Scroll / trackpad pinch conflicts during annotation mode

    func testPinchSuppressionDuringAnnotationAndMidDragScrollConsumedWithoutZoom() throws {
        let image = try makeSolidImage(width: 300, height: 200)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 300, height: 200)
        )
        defer { panel.close() }

        var fakeUptime: TimeInterval = 50.0
        panel.gestureUptimeProvider = { fakeUptime }
        panel.currentAnnotationStyle = AnnotationStyle(color: .red, size: StrokeSize(progress: 0.4), mosaicMode: .pixelate)
        panel.showAnnotationToolbar(initialTool: .pen)

        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        let scrollUp = try makeScrollEvent(deltaY: 30, isContinuous: true)

        // Active pinch suppresses stroke-thickness scroll as well as zoom.
        panel.handleMagnify(phase: .began, magnification: 0, timestamp: 50.0, screenLocation: center)
        panel.scrollWheel(with: scrollUp)
        XCTAssertEqual(panel.currentAnnotationStyle.size.progress, 0.4, accuracy: 0.0001)
        XCTAssertEqual(panel.state.zoom, 1.0, accuracy: 0.0001)

        // Post-pinch cooldown also suppresses stray scroll events before handleScrollThickness.
        fakeUptime = 50.05
        panel.handleMagnify(phase: .ended, magnification: 0, timestamp: 50.05, screenLocation: center)
        fakeUptime = 50.09
        panel.scrollWheel(with: scrollUp)
        XCTAssertEqual(panel.currentAnnotationStyle.size.progress, 0.4, accuracy: 0.0001)
        XCTAssertEqual(panel.state.zoom, 1.0, accuracy: 0.0001)

        // Momentum scroll during annotation is consumed without zooming the pin or resizing thickness.
        fakeUptime = 50.30
        let momentumScroll = try makeScrollEvent(deltaY: 30, isContinuous: true, momentumPhase: 2)
        panel.scrollWheel(with: momentumScroll)
        XCTAssertEqual(panel.currentAnnotationStyle.size.progress, 0.4, accuracy: 0.0001)
        XCTAssertEqual(panel.state.zoom, 1.0, accuracy: 0.0001)

        // Mid-drag scroll during active drawing must be consumed and never fall through to zoom the pin.
        panel.contentView?.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: CGPoint(x: 40, y: 40)))
        panel.contentView?.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: CGPoint(x: 110, y: 90)))
        let sizeDuringDrag = panel.currentAnnotationStyle.size.progress
        panel.scrollWheel(with: scrollUp)
        XCTAssertEqual(panel.state.zoom, 1.0, accuracy: 0.0001)
        XCTAssertEqual(panel.currentAnnotationStyle.size.progress, sizeDuringDrag, accuracy: 0.0001)
        panel.contentView?.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: CGPoint(x: 110, y: 90)))
    }

    // MARK: - 5. Toolbar controls restore key focus after returning from another app

    func testClickingToolbarControlsAfterResignKeyRestoresKeyFocusAndCursorTracking() throws {
        let image = try makeSolidImage(width: 300, height: 200)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 300, height: 200)
        )
        defer { panel.close() }

        panel.showAnnotationToolbar(initialTool: .rectangle)
        let toolbar = try XCTUnwrap(panel.toolbarViewForTesting)
        let doc = try XCTUnwrap(panel.annotationDocumentForTesting)
        doc.commit(AnnotationItem(
            kind: .rectangle(CGRect(x: 20, y: 20, width: 100, height: 60)),
            style: AnnotationStyle(color: .red, size: .medium, mosaicMode: .pixelate)
        ))

        func simulateResignAndVerify(_ action: () -> Void, label: String) {
            panel.resignKey()
            panel.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
            XCTAssertFalse(panel.isKeyWindow, "\(label) precondition: panel should not be key")
            XCTAssertFalse(panel.acceptsMouseMovedEvents, label)
            let callsBefore = panel.makeKeyCallCountForTesting
            action()
            XCTAssertGreaterThan(panel.makeKeyCallCountForTesting, callsBefore, "\(label) should call makeKey()")
            XCTAssertTrue(panel.acceptsMouseMovedEvents, "\(label) should resume cursor/mouseMoved tracking")
        }

        simulateResignAndVerify({ toolbar.onToolSelected?(.ellipse) }, label: "selectOrToggleTool")
        simulateResignAndVerify({ toolbar.onStyleChanged?(AnnotationStyle(color: .blue, size: .medium, mosaicMode: .pixelate)) }, label: "applyStyle")
        simulateResignAndVerify({ toolbar.onSizeChanged?(StrokeSize(progress: 0.7)) }, label: "handleToolbarSizeChanged")
        simulateResignAndVerify({ toolbar.onAction?(.undo) }, label: "performUndo")
        simulateResignAndVerify({ toolbar.onAction?(.redo) }, label: "performRedo")
    }

    // MARK: - 6. Consistent Close Pin (⌘W) tooltip on hover close button

    func testHoverCloseButtonTooltipMatchesCmdWInEnglishAndChinese() throws {
        let image = try makeSolidImage(width: 240, height: 140)
        let panel = PinPanel(
            content: .image(image, scale: 2),
            frame: CGRect(x: 100, y: 100, width: 120, height: 70)
        )
        defer { panel.close() }

        let enter = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: CGPoint(x: 40, y: 30),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            trackingNumber: 1,
            userData: nil
        ))

        try CCXL10n.withLanguageForTesting(.en) {
            panel.refreshLocalization()
            panel.contentView?.mouseEntered(with: enter)
            let closeButton = try XCTUnwrap(panel.hoverCloseButtonForTesting)
            XCTAssertEqual(closeButton.toolTip, "Close Pin (⌘W)")
        }

        try CCXL10n.withLanguageForTesting(.zhHans) {
            panel.refreshLocalization()
            let closeButton = try XCTUnwrap(panel.hoverCloseButtonForTesting)
            XCTAssertEqual(closeButton.toolTip, "关闭贴图 (⌘W)")
        }
    }

    // MARK: - 7. Context menu shortcuts match active mode

    func testContextMenuShortcutsMatchActiveModeAcrossViewingAnnotatingTextSelectionAndThumbnail() throws {
        try CCXL10n.withLanguageForTesting(.en) {
            let image = try makeSolidImage(width: 240, height: 140)
            let imagePanel = PinPanel(
                content: .image(image, scale: 2),
                frame: CGRect(x: 100, y: 100, width: 120, height: 70)
            )
            defer { imagePanel.close() }

            // Viewing mode: transform, duplicate, toolbar, and OCR shortcuts all attached.
            let viewingMenu = imagePanel.makeContextMenu()
            XCTAssertEqual(viewingMenu.items.first(where: { $0.title == "Show Toolbar" })?.keyEquivalent, "e")
            XCTAssertEqual(viewingMenu.items.first(where: { $0.title == "Copy Text (OCR)" })?.keyEquivalent, "t")
            XCTAssertEqual(viewingMenu.items.first(where: { $0.title == "Duplicate" })?.keyEquivalent, "d")
            XCTAssertEqual(viewingMenu.items.first(where: { $0.title == "Rotate 90°" })?.keyEquivalent, "r")
            XCTAssertEqual(viewingMenu.items.first(where: { $0.title == "Rotate 90° CCW" })?.keyEquivalent, "r")
            XCTAssertEqual(viewingMenu.items.first(where: { $0.title == "Rotate 90° CCW" })?.keyEquivalentModifierMask, [.shift])
            XCTAssertEqual(viewingMenu.items.first(where: { $0.title == "Flip Horizontal" })?.keyEquivalent, "h")
            XCTAssertEqual(viewingMenu.items.first(where: { $0.title == "Flip Vertical" })?.keyEquivalent, "v")

            // Annotation toolbar open: omit Duplicate 'd' and transform r/⇧r/h/v shortcuts.
            imagePanel.showAnnotationToolbar()
            let annotatingMenu = imagePanel.makeContextMenu()
            XCTAssertEqual(annotatingMenu.items.first(where: { $0.title == "Hide Toolbar" })?.keyEquivalent, "e")
            XCTAssertEqual(annotatingMenu.items.first(where: { $0.title == "Copy Text (OCR)" })?.keyEquivalent, "t")
            XCTAssertEqual(annotatingMenu.items.first(where: { $0.title == "Duplicate" })?.keyEquivalent, "")
            XCTAssertEqual(annotatingMenu.items.first(where: { $0.title == "Rotate 90°" })?.keyEquivalent, "")
            XCTAssertEqual(annotatingMenu.items.first(where: { $0.title == "Rotate 90° CCW" })?.keyEquivalent, "")
            XCTAssertEqual(annotatingMenu.items.first(where: { $0.title == "Rotate 90° CCW" })?.keyEquivalentModifierMask, [])
            XCTAssertEqual(annotatingMenu.items.first(where: { $0.title == "Flip Horizontal" })?.keyEquivalent, "")
            XCTAssertEqual(annotatingMenu.items.first(where: { $0.title == "Flip Vertical" })?.keyEquivalent, "")
            imagePanel.closeToolbar(commit: false)

            // Thumbnail mode: omit Show Toolbar 'e', OCR 't', and transform shortcuts.
            imagePanel.toggleThumbnail()
            let thumbMenu = imagePanel.makeContextMenu()
            XCTAssertEqual(thumbMenu.items.first(where: { $0.title == "Show Toolbar" })?.keyEquivalent, "")
            XCTAssertEqual(thumbMenu.items.first(where: { $0.title == "Copy Text (OCR)" })?.keyEquivalent, "")
            XCTAssertEqual(thumbMenu.items.first(where: { $0.title == "Rotate 90°" })?.keyEquivalent, "")
            XCTAssertEqual(thumbMenu.items.first(where: { $0.title == "Rotate 90° CCW" })?.keyEquivalent, "")
            XCTAssertEqual(thumbMenu.items.first(where: { $0.title == "Flip Horizontal" })?.keyEquivalent, "")
            XCTAssertEqual(thumbMenu.items.first(where: { $0.title == "Flip Vertical" })?.keyEquivalent, "")

            // Text pin: transform shortcuts present when viewing, omitted during active text selection.
            let textPanel = PinPanel(
                content: .text("Shortcut menu test"),
                frame: CGRect(x: 260, y: 100, width: 200, height: 80)
            )
            defer { textPanel.close() }
            XCTAssertEqual(textPanel.makeContextMenu().items.first(where: { $0.title == "Rotate 90°" })?.keyEquivalent, "r")
            textPanel.setTextSelectionActive(true)
            let selectingMenu = textPanel.makeContextMenu()
            XCTAssertEqual(selectingMenu.items.first(where: { $0.title == "Rotate 90°" })?.keyEquivalent, "")
            XCTAssertEqual(selectingMenu.items.first(where: { $0.title == "Rotate 90° CCW" })?.keyEquivalent, "")
            XCTAssertEqual(selectingMenu.items.first(where: { $0.title == "Flip Horizontal" })?.keyEquivalent, "")
            XCTAssertEqual(selectingMenu.items.first(where: { $0.title == "Flip Vertical" })?.keyEquivalent, "")
        }
    }

    // MARK: - 8. Contextual & modal ? Cheat Sheet on PinPanel

    func testContextualAndModalCheatSheetAcrossPinKindsAndModes() throws {
        let manager = PinManager(clipboardStore: makeStore())
        defer { manager.closeAllPins() }

        let image = try makeSolidImage(width: 240, height: 140)
        XCTAssertTrue(manager.pin(content: .image(image, scale: 2), at: CGRect(x: 100, y: 100, width: 120, height: 70)))
        XCTAssertTrue(manager.pin(content: .text("Cheat sheet text"), at: CGRect(x: 260, y: 100, width: 180, height: 70)))
        XCTAssertTrue(manager.pin(
            content: .color(CCXColorSample(red: 40, green: 120, blue: 220)),
            at: CGRect(x: 460, y: 100, width: 236, height: 88)
        ))

        let imagePanel = manager.panels[0]
        let textPanel = manager.panels[1]
        let colorPanel = manager.panels[2]

        // Contextual presets match each pin content & mode.
        imagePanel.toggleCheatSheet()
        XCTAssertEqual(imagePanel.cheatSheetViewForTesting?.entries, ShortcutCheatSheetView.pinWindowEntries)

        // Programmatically entering annotation toolbar dismisses the stale viewing cheat sheet.
        imagePanel.showAnnotationToolbar()
        XCTAssertFalse(imagePanel.isCheatSheetVisibleForTesting)
        imagePanel.toggleCheatSheet()
        XCTAssertEqual(imagePanel.cheatSheetViewForTesting?.entries, ShortcutCheatSheetView.pinAnnotationEntries)
        imagePanel.closeToolbar(commit: false)
        XCTAssertFalse(imagePanel.isCheatSheetVisibleForTesting)

        textPanel.toggleCheatSheet()
        XCTAssertEqual(textPanel.cheatSheetViewForTesting?.entries, ShortcutCheatSheetView.pinTextEntries)
        // Entering text selection mode dismisses any visible cheat sheet.
        textPanel.setTextSelectionActive(true)
        XCTAssertFalse(textPanel.isCheatSheetVisibleForTesting)
        // Opening cheat sheet while text selection is active: any key on text view dismisses & consumes.
        textPanel.toggleCheatSheet()
        XCTAssertTrue(textPanel.isCheatSheetVisibleForTesting)
        textPanel.textSelectionViewForTesting?.keyDown(with: try makeKeyEvent("a", keyCode: 0))
        XCTAssertFalse(textPanel.isCheatSheetVisibleForTesting)
        textPanel.setTextSelectionActive(false)

        colorPanel.toggleCheatSheet()
        XCTAssertEqual(colorPanel.cheatSheetViewForTesting?.entries, ShortcutCheatSheetView.pinColorEntries)
        colorPanel.dismissCheatSheet()

        // Modal keyDown: pressing 'r' dismisses cheat sheet and never rotates the pin behind it.
        imagePanel.toggleCheatSheet()
        XCTAssertTrue(imagePanel.isCheatSheetVisibleForTesting)
        imagePanel.keyDown(with: try makeKeyEvent("r", keyCode: 15))
        XCTAssertFalse(imagePanel.isCheatSheetVisibleForTesting)
        XCTAssertEqual(imagePanel.state.rotationDegrees, 0)

        // Modal performKeyEquivalent: pressing Cmd+W dismisses cheat sheet and never closes the pin.
        imagePanel.toggleCheatSheet()
        XCTAssertTrue(imagePanel.isCheatSheetVisibleForTesting)
        XCTAssertTrue(imagePanel.performKeyEquivalent(with: try makeKeyEvent("w", keyCode: 13, flags: [.command])))
        XCTAssertFalse(imagePanel.isCheatSheetVisibleForTesting)
        XCTAssertEqual(manager.pinCount, 3)

        // Modal performKeyEquivalent: pressing Cmd+C dismisses cheat sheet and never copies behind it.
        var copyCount = 0
        imagePanel.onCopy = { _ in copyCount += 1 }
        imagePanel.toggleCheatSheet()
        XCTAssertTrue(imagePanel.performKeyEquivalent(with: try makeKeyEvent("c", keyCode: 8, flags: [.command])))
        XCTAssertFalse(imagePanel.isCheatSheetVisibleForTesting)
        XCTAssertEqual(copyCount, 0)
    }

    // MARK: - 9. Inline text editor appearance & post-bake toolbar sync

    func testInlineTextEditorAppearanceMatchesInkLuminanceAndBakeSyncsToolbarUndoState() throws {
        let image = try makeSolidImage(width: 280, height: 180)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 280, height: 180)
        )
        defer { panel.close() }

        // Start inline text editor directly with dark charcoal ink -> light .aqua appearance.
        panel.currentAnnotationStyle = AnnotationStyle(color: .charcoal, size: .medium, mosaicMode: .pixelate)
        panel.showAnnotationToolbar(initialTool: .text)
        panel.contentView?.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: CGPoint(x: 30, y: 120)))

        let editor = try XCTUnwrap(panel.inlineEditorForTesting)
        let toolbar = try XCTUnwrap(panel.toolbarViewForTesting)
        XCTAssertEqual(editor.appearance?.name, .aqua)

        // Switch to light ink (.white) -> .darkAqua appearance; switch back to .charcoal -> .aqua.
        toolbar.onStyleChanged?(AnnotationStyle(color: .white, size: .medium, mosaicMode: .pixelate))
        XCTAssertEqual(editor.appearance?.name, .darkAqua)
        toolbar.onStyleChanged?(AnnotationStyle(color: .charcoal, size: .medium, mosaicMode: .pixelate))
        XCTAssertEqual(editor.appearance?.name, .aqua)

        // Export/bake while inline text editor is active commits text and immediately syncs toolbar state.
        editor.stringValue = "Committed on export"
        let doc = try XCTUnwrap(panel.annotationDocumentForTesting)
        XCTAssertFalse(doc.canUndo)
        XCTAssertNotNil(panel.exportImage())
        XCTAssertNil(panel.inlineEditorForTesting)
        XCTAssertTrue(doc.canUndo)
        XCTAssertTrue(toolbar.isStyleBarVisible)
    }

    // MARK: - 10. Pin vs Snip annotation parity

    func testPinAnnotationParityMosaicCrosshairSliderHUDLiveShiftAndSpaceClose() throws {
        let image = try makeSolidImage(width: 300, height: 200)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 300, height: 200)
        )
        defer { panel.close() }

        // 1. Mosaic tool uses crosshair cursor matching Snip.
        panel.showAnnotationToolbar(initialTool: .mosaic)
        panel.contentView?.mouseMoved(with: try makeMouseEvent(.mouseMoved, at: CGPoint(x: 120, y: 100), clickCount: 0))
        XCTAssertTrue(panel.currentAnnotationCursorForTesting === NSCursor.crosshair)

        // 2. Slider size change displays HUD feedback (showHUD: true).
        let toolbar = try XCTUnwrap(panel.toolbarViewForTesting)
        toolbar.onSizeChanged?(StrokeSize(progress: 0.75))
        XCTAssertNotNil(panel.lastHUDTextForTesting)

        // 3. Live Shift toggle via flagsChanged constrains and unconstrains active .drawing draft.
        toolbar.onToolSelected?(.rectangle)
        let doc = try XCTUnwrap(panel.annotationDocumentForTesting)
        panel.contentView?.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: CGPoint(x: 40, y: 40)))
        panel.contentView?.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: CGPoint(x: 160, y: 80)))
        if case let .rectangle(rect) = doc.draft?.kind {
            XCTAssertEqual(rect.width, 120, accuracy: 0.5)
            XCTAssertEqual(rect.height, 40, accuracy: 0.5)
        } else {
            XCTFail("Expected rectangle draft")
        }

        panel.flagsChanged(with: try makeFlagsChangedEvent(flags: [.shift]))
        if case let .rectangle(constrained) = doc.draft?.kind {
            XCTAssertEqual(constrained.width, constrained.height, accuracy: 0.5)
        } else {
            XCTFail("Expected constrained square rectangle draft")
        }

        panel.flagsChanged(with: try makeFlagsChangedEvent(flags: []))
        if case let .rectangle(unconstrained) = doc.draft?.kind {
            XCTAssertEqual(unconstrained.width, 120, accuracy: 0.5)
            XCTAssertEqual(unconstrained.height, 40, accuracy: 0.5)
        } else {
            XCTFail("Expected unconstrained rectangle draft after releasing Shift")
        }
        panel.contentView?.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: CGPoint(x: 160, y: 80)))
        XCTAssertEqual(doc.items.count, 1)

        // 4. Live Shift toggle via flagsChanged constrains active .resizingAnnotation drag.
        let committed = try XCTUnwrap(doc.items.first)
        doc.selectedID = committed.id
        let topRightHandle = CGPoint(x: committed.boundingBox.maxX, y: committed.boundingBox.maxY)
        panel.contentView?.mouseDown(with: try makeMouseEvent(.leftMouseDown, at: topRightHandle))
        panel.contentView?.mouseDragged(with: try makeMouseEvent(.leftMouseDragged, at: CGPoint(x: 200, y: 100)))
        if case let .rectangle(resized) = doc.selectedItem?.kind {
            XCTAssertGreaterThan(abs(resized.width - resized.height), 20)
        } else {
            XCTFail("Expected resized rectangle")
        }
        panel.flagsChanged(with: try makeFlagsChangedEvent(flags: [.shift]))
        if case let .rectangle(squareResized) = doc.selectedItem?.kind {
            XCTAssertEqual(squareResized.width, squareResized.height, accuracy: 0.5)
        } else {
            XCTFail("Expected 1:1 constrained resized rectangle")
        }
        panel.contentView?.mouseUp(with: try makeMouseEvent(.leftMouseUp, at: CGPoint(x: 200, y: 100)))

        // 5. Space commits & closes the annotation toolbar.
        panel.keyDown(with: try makeKeyEvent(" ", keyCode: 49))
        XCTAssertFalse(panel.isToolbarVisible)
    }

    // MARK: - 11. Text/Color pin polish

    func testTextScrollViewForwardsModifierScrollForOpacityAndContentTailoredAccessibilityHelp() throws {
        let image = try makeSolidImage(width: 240, height: 140)
        let imagePanel = PinPanel(content: .image(image, scale: 2), frame: CGRect(x: 100, y: 100, width: 120, height: 70))
        let textPanel = PinPanel(
            content: .text("Line 1\nLine 2\nLine 3\nLine 4\nLine 5\nLine 6"),
            frame: CGRect(x: 240, y: 100, width: 200, height: 80)
        )
        let colorPanel = PinPanel(
            content: .color(CCXColorSample(red: 40, green: 120, blue: 220)),
            frame: CGRect(x: 460, y: 100, width: 236, height: 88)
        )
        defer {
            imagePanel.close()
            textPanel.close()
            colorPanel.close()
        }

        // Option+scroll and Control+scroll on PinTextScrollView forward to panel opacity.
        textPanel.setTextSelectionActive(true)
        let scrollView = try XCTUnwrap(textPanel.textSelectionScrollViewForTesting)
        XCTAssertEqual(textPanel.state.opacity, 1.0, accuracy: 0.0001)
        scrollView.scrollWheel(with: try makeScrollEvent(deltaY: -40, flags: .maskAlternate))
        let afterOption = textPanel.state.opacity
        XCTAssertLessThan(afterOption, 0.95)
        scrollView.scrollWheel(with: try makeScrollEvent(deltaY: -40, flags: .maskControl))
        XCTAssertLessThan(textPanel.state.opacity, afterOption)

        // Tailored accessibilityHelp in English and Simplified Chinese.
        CCXL10n.withLanguageForTesting(.en) {
            imagePanel.refreshLocalization()
            textPanel.refreshLocalization()
            colorPanel.refreshLocalization()
            XCTAssertTrue(imagePanel.contentView?.accessibilityHelp()?.contains("double-click to annotate") == true)
            XCTAssertTrue(textPanel.contentView?.accessibilityHelp()?.contains("double-click to toggle thumbnail") == true)
            XCTAssertTrue(colorPanel.contentView?.accessibilityHelp()?.contains("double-click to toggle thumbnail") == true)
        }

        CCXL10n.withLanguageForTesting(.zhHans) {
            imagePanel.refreshLocalization()
            textPanel.refreshLocalization()
            colorPanel.refreshLocalization()
            XCTAssertTrue(imagePanel.contentView?.accessibilityHelp()?.contains("双击标注") == true)
            XCTAssertTrue(textPanel.contentView?.accessibilityHelp()?.contains("双击切换缩略图") == true)
            XCTAssertTrue(colorPanel.contentView?.accessibilityHelp()?.contains("双击切换缩略图") == true)
        }
    }
}
