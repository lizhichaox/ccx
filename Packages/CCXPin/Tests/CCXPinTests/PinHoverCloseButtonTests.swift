import AppKit
import CCXAnnotate
import CCXCore
@testable import CCXPin
import XCTest

@MainActor
final class PinHoverCloseButtonTests: XCTestCase {
    private func makeSolidImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(PinLayout.makeRGBContext(
            width: width,
            height: height,
            preferredColorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        ))
        context.setFillColor(CGColor(srgbRed: 0.25, green: 0.55, blue: 0.85, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func makeStore() -> ClipboardStore {
        ClipboardStore(pasteboard: InMemoryClipboardPasteboard())
    }

    private func makeEnterEvent(at point: CGPoint = CGPoint(x: 40, y: 30)) throws -> NSEvent {
        try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: point,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            trackingNumber: 1,
            userData: nil
        ))
    }

    private func makeExitEvent() throws -> NSEvent {
        try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseExited,
            location: CGPoint(x: -5, y: -5),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            trackingNumber: 1,
            userData: nil
        ))
    }

    func testHoverCloseButtonLazyCreationTopLeftLayoutAndClickClosesIntoReopenHistory() throws {
        let manager = PinManager(clipboardStore: makeStore())
        defer { manager.closeAllPins() }

        let image = try makeSolidImage(width: 240, height: 140)
        XCTAssertTrue(manager.pin(content: .image(image, scale: 2), at: CGRect(x: 120, y: 120, width: 120, height: 70)))
        let panel = try XCTUnwrap(manager.panels.first)
        let contentView = try XCTUnwrap(panel.contentView)

        // Lazily created: zero close button before first hover.
        XCTAssertFalse(panel.hasHoverCloseButtonForTesting)

        let enter = try makeEnterEvent()
        let exit = try makeExitEvent()
        contentView.mouseEntered(with: enter)
        XCTAssertTrue(panel.hasHoverCloseButtonForTesting)

        let closeButton = try XCTUnwrap(panel.hoverCloseButtonForTesting)
        let toolbarButton = try XCTUnwrap(panel.hoverToolbarButtonForTesting)
        XCTAssertFalse(closeButton.isHidden)
        XCTAssertTrue(closeButton.acceptsFirstMouse(for: nil))
        XCTAssertFalse(closeButton.mouseDownCanMoveWindow)
        XCTAssertEqual(closeButton.frame.size, CGSize(width: 26, height: 26))
        XCTAssertEqual(closeButton.frame.minX, 8, accuracy: 0.5)
        XCTAssertEqual(closeButton.frame.maxY, contentView.bounds.maxY - 8, accuracy: 0.5)
        XCTAssertEqual(closeButton.layer?.cornerRadius ?? 0, 13, accuracy: 0.1)
        XCTAssertNotNil(closeButton.layer?.shadowPath)
        XCTAssertFalse(closeButton.frame.intersects(toolbarButton.frame))

        // Mouse exit hides the close button and removes its own hover tracking area.
        contentView.mouseExited(with: exit)
        XCTAssertTrue(closeButton.isHidden)
        XCTAssertTrue(closeButton.trackingAreas.filter { ($0.owner as AnyObject?) === closeButton }.isEmpty)

        // Single click closes the pin and records it for LIFO reopen (Shift+Cmd+T).
        contentView.mouseEntered(with: enter)
        XCTAssertFalse(closeButton.isHidden)
        closeButton.performClick(nil)
        XCTAssertEqual(manager.pinCount, 0)
        XCTAssertTrue(manager.canReopenClosedPin)
        XCTAssertTrue(manager.reopenLastClosedPin())
        XCTAssertEqual(manager.pinCount, 1)
    }

    func testHoverCloseButtonCompactSizesAndStateSuppression() throws {
        let manager = PinManager(clipboardStore: makeStore())
        defer { manager.closeAllPins() }

        let image = try makeSolidImage(width: 240, height: 140)
        XCTAssertTrue(manager.pin(content: .image(image, scale: 2), at: CGRect(x: 120, y: 120, width: 120, height: 70)))
        let panel = try XCTUnwrap(manager.panels.first)
        let contentView = try XCTUnwrap(panel.contentView)
        let enter = try makeEnterEvent()

        contentView.mouseEntered(with: enter)
        let closeButton = try XCTUnwrap(panel.hoverCloseButtonForTesting)
        XCTAssertFalse(closeButton.isHidden)

        // Opening annotation toolbar hides hover close button so corner drawing cannot misclick close.
        panel.showAnnotationToolbar()
        XCTAssertTrue(closeButton.isHidden)
        panel.closeToolbar(commit: false)
        XCTAssertFalse(closeButton.isHidden)

        // Collapsing to 72x72 thumbnail keeps close button visible in compact 20x20 top-left form.
        panel.toggleThumbnail()
        XCTAssertTrue(panel.state.isThumbnail)
        XCTAssertFalse(closeButton.isHidden)
        XCTAssertEqual(closeButton.frame.size, CGSize(width: 20, height: 20))
        XCTAssertEqual(closeButton.frame.minX, 5, accuracy: 0.5)
        XCTAssertEqual(closeButton.frame.maxY, contentView.bounds.maxY - 5, accuracy: 0.5)
        XCTAssertEqual(closeButton.layer?.cornerRadius ?? 0, 10, accuracy: 0.1)
        panel.toggleThumbnail()
        XCTAssertEqual(closeButton.frame.size, CGSize(width: 26, height: 26))

        // Click-through hides hover close button even on mouseEntered.
        panel.setClickThrough(true)
        XCTAssertTrue(closeButton.isHidden)
        contentView.mouseEntered(with: enter)
        XCTAssertTrue(closeButton.isHidden)
        panel.setClickThrough(false)

        // Small pin (60x40) shows compact 20x20 close button; ultra-tiny sliver (40x30) stays lazy & hidden.
        let smallImage = try makeSolidImage(width: 60, height: 40)
        let smallPanel = PinPanel(content: .image(smallImage, scale: 1), frame: CGRect(x: 300, y: 120, width: 60, height: 40))
        defer { smallPanel.close() }
        smallPanel.contentView?.mouseEntered(with: enter)
        let smallClose = try XCTUnwrap(smallPanel.hoverCloseButtonForTesting)
        XCTAssertFalse(smallClose.isHidden)
        XCTAssertEqual(smallClose.frame.size, CGSize(width: 20, height: 20))

        let tinyImage = try makeSolidImage(width: 40, height: 30)
        let tinyPanel = PinPanel(content: .image(tinyImage, scale: 1), frame: CGRect(x: 380, y: 120, width: 40, height: 30))
        defer { tinyPanel.close() }
        tinyPanel.contentView?.mouseEntered(with: enter)
        XCTAssertFalse(tinyPanel.hasHoverCloseButtonForTesting)
    }

    func testHoverCloseButtonWorksOnTextAndColorPinsAndHitsAboveTextSelectionScrollView() throws {
        let manager = PinManager(clipboardStore: makeStore())
        defer { manager.closeAllPins() }

        XCTAssertTrue(manager.pin(
            content: .text("Selectable pinned text\nLine 2\nLine 3"),
            at: CGRect(x: 100, y: 100, width: 220, height: 96)
        ))
        XCTAssertTrue(manager.pin(
            content: .color(CCXColorSample(red: 44, green: 130, blue: 220)),
            at: CGRect(x: 360, y: 100, width: 236, height: 88)
        ))

        let textPanel = manager.panels[0]
        let colorPanel = manager.panels[1]
        let enter = try makeEnterEvent()

        colorPanel.contentView?.mouseEntered(with: enter)
        XCTAssertTrue(colorPanel.hasHoverCloseButtonForTesting)
        XCTAssertFalse(colorPanel.hasHoverToolbarButtonForTesting)
        XCTAssertFalse(colorPanel.hoverCloseButtonForTesting?.isHidden ?? true)

        // Mount text selection scroll view AFTER hovering and verify close button stays clickable on top.
        textPanel.contentView?.mouseEntered(with: enter)
        textPanel.setTextSelectionActive(true)
        let textContentView = try XCTUnwrap(textPanel.contentView)
        let textClose = try XCTUnwrap(textPanel.hoverCloseButtonForTesting)
        XCTAssertFalse(textClose.isHidden)
        let hitCenter = CGPoint(x: textClose.frame.midX, y: textClose.frame.midY)
        XCTAssertTrue(textContentView.hitTest(hitCenter) === textClose)

        textClose.performClick(nil)
        XCTAssertEqual(manager.pinCount, 1)
    }

    func testPinToolbarPanelEnforcesDarkAquaShadowAndSmokedGlassContrast() throws {
        let image = try makeSolidImage(width: 240, height: 140)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 120, y: 120, width: 240, height: 140)
        )
        defer { panel.close() }

        panel.showAnnotationToolbar(initialTool: .pen)
        let toolbarPanel = try XCTUnwrap(panel.toolbarPanelForTesting)
        XCTAssertEqual(toolbarPanel.appearance?.name, .darkAqua)
        XCTAssertTrue(toolbarPanel.hasShadow)
        XCTAssertFalse(toolbarPanel.canBecomeKey)
        XCTAssertFalse(toolbarPanel.firstResponder is NSButton)

        if #available(macOS 26.0, *) {
            let toolbarView = try XCTUnwrap(panel.toolbarViewForTesting)
            let glassSubviews = toolbarView.subviews.compactMap { $0 as? NSGlassEffectView }
            XCTAssertEqual(glassSubviews.count, 2)
            for glass in glassSubviews {
                XCTAssertEqual(glass.style, .clear)
                XCTAssertNotNil(glass.contentView?.layer?.backgroundColor)
            }
        }
    }

    private func findButton(in root: NSView, matchingTooltip tooltip: String) -> NSButton? {
        if let button = root as? NSButton, button.toolTip == tooltip {
            return button
        }
        for subview in root.subviews {
            if let match = findButton(in: subview, matchingTooltip: tooltip) {
                return match
            }
        }
        return nil
    }

    func testPinToolbarCloseButtonClosesPinDirectlyAndCommitsAnnotationsForReopen() throws {
        try CCXL10n.withLanguageForTesting(.en) {
            let manager = PinManager(clipboardStore: makeStore())
            defer { manager.closeAllPins() }

            // 1. Without edits: clicking toolbar X closes the pin immediately and records reopen history.
            let imageA = try makeSolidImage(width: 240, height: 140)
            XCTAssertTrue(manager.pin(content: .image(imageA, scale: 2), at: CGRect(x: 120, y: 120, width: 120, height: 70)))
            let panelA = try XCTUnwrap(manager.panels.first)
            var confirmCallsA = 0
            panelA.confirmDiscardAnnotationsHandler = {
                confirmCallsA += 1
                return false
            }

            panelA.showAnnotationToolbar()
            let toolbarA = try XCTUnwrap(panelA.toolbarViewForTesting)
            let closeButtonA = try XCTUnwrap(findButton(in: toolbarA, matchingTooltip: "Close Pin (⌘W)"))
            closeButtonA.performClick(nil)

            XCTAssertEqual(confirmCallsA, 0)
            XCTAssertFalse(panelA.isToolbarVisible)
            XCTAssertNil(panelA.toolbarPanelForTesting)
            XCTAssertEqual(manager.pinCount, 0)
            XCTAssertTrue(manager.canReopenClosedPin)

            // 2. With uncommitted annotations: clicking toolbar X commits edits (matching Cmd+W), closes
            //    the pin without a discard modal, and preserves the annotated pixels when reopened.
            let imageB = try makeSolidImage(width: 240, height: 140)
            XCTAssertTrue(manager.pin(content: .image(imageB, scale: 2), at: CGRect(x: 160, y: 140, width: 120, height: 70)))
            let panelB = try XCTUnwrap(manager.panels.first)
            var confirmCallsB = 0
            panelB.confirmDiscardAnnotationsHandler = {
                confirmCallsB += 1
                return false
            }

            panelB.showAnnotationToolbar(initialTool: .rectangle)
            let down = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: CGPoint(x: 20, y: 15), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            let drag = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDragged, location: CGPoint(x: 90, y: 55), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 1
            ))
            let up = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseUp, location: CGPoint(x: 90, y: 55), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 3, clickCount: 1, pressure: 1
            ))
            panelB.contentView?.mouseDown(with: down)
            panelB.contentView?.mouseDragged(with: drag)
            panelB.contentView?.mouseUp(with: up)
            XCTAssertEqual(panelB.annotationDocumentForTesting?.items.count, 1)

            let toolbarB = try XCTUnwrap(panelB.toolbarViewForTesting)
            let closeButtonB = try XCTUnwrap(findButton(in: toolbarB, matchingTooltip: "Close Pin (⌘W)"))
            closeButtonB.performClick(nil)

            XCTAssertEqual(confirmCallsB, 0)
            XCTAssertFalse(panelB.isToolbarVisible)
            XCTAssertNil(panelB.toolbarPanelForTesting)
            XCTAssertEqual(manager.pinCount, 0)

            XCTAssertTrue(manager.reopenLastClosedPin())
            let reopened = try XCTUnwrap(manager.panels.first)
            let exported = try XCTUnwrap(reopened.exportImage())
            let strokePixel = try XCTUnwrap(CCXColorSample.samplePixel(from: exported, pixelX: 40, pixelY: 30))
            XCTAssertGreaterThan(strokePixel.red, 180)
            XCTAssertLessThan(strokePixel.blue, 100)
        }
    }
}
