import AppKit
import CCXAnnotate
import CCXCore
@testable import CCXPin
import XCTest

@MainActor
final class PinRefactorPrimitiveTests: XCTestCase {
    private func makeSolidImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(PinLayout.makeRGBContext(
            width: width,
            height: height,
            preferredColorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        ))
        context.setFillColor(CGColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func hasLiquidGlassBacking(in view: NSView) -> Bool {
        if #available(macOS 26.0, *) {
            return view.subviews.contains { $0 is NSGlassEffectView }
        }
        return view.subviews.contains { $0 is NSVisualEffectView }
    }

    func testAuxiliaryViewsAdoptLiquidGlassSurfaceAndHitTestContracts() throws {
        let image = try makeSolidImage(width: 240, height: 140)
        let panel = PinPanel(
            content: .image(image, scale: 2),
            frame: CGRect(x: 100, y: 100, width: 120, height: 70)
        )
        defer { panel.close() }

        let hud = panel.hudViewForTesting
        let badge = panel.clickThroughBadgeForTesting
        let hoverButton = try XCTUnwrap(panel.hoverToolbarButtonForTesting)

        XCTAssertTrue(hasLiquidGlassBacking(in: hud))
        XCTAssertTrue(hasLiquidGlassBacking(in: badge))
        XCTAssertTrue(hasLiquidGlassBacking(in: hoverButton))

        XCTAssertNil(hud.hitTest(CGPoint(x: 10, y: 10)))
        XCTAssertNil(badge.hitTest(CGPoint(x: 10, y: 10)))

        // Hover button must remain non-hittable while hidden, and route clicks to itself when visible.
        XCTAssertTrue(hoverButton.isHidden)
        let centerInSuperview = CGPoint(x: hoverButton.frame.midX, y: hoverButton.frame.midY)
        XCTAssertNil(hoverButton.hitTest(centerInSuperview))

        let enterEvent = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: CGPoint(x: 60, y: 35),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            trackingNumber: 1,
            userData: nil
        ))
        panel.contentView?.mouseEntered(with: enterEvent)
        XCTAssertFalse(hoverButton.isHidden)
        XCTAssertTrue(hoverButton.hitTest(centerInSuperview) === hoverButton)
    }

    func testAnnotationControllerAdoptsUndoCoalescerForSliderEdits() throws {
        let image = try makeSolidImage(width: 300, height: 200)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 300, height: 200)
        )
        defer { panel.close() }

        panel.showAnnotationToolbar(initialTool: .rectangle)
        let doc = try XCTUnwrap(panel.annotationDocumentForTesting)
        let toolbar = try XCTUnwrap(panel.toolbarViewForTesting)
        let initialStyle = AnnotationStyle(color: .red, size: StrokeSize(progress: 0.25), mosaicMode: .pixelate)
        let rectItem = AnnotationItem(kind: .rectangle(CGRect(x: 20, y: 20, width: 100, height: 80)), style: initialStyle)
        doc.commit(rectItem)
        doc.selectedID = rectItem.id

        // Simulate a continuous slider drag with multiple intermediate ticks: must push only 1 undo step.
        toolbar.onSizeEditingStateChanged?(true)
        toolbar.onSizeChanged?(StrokeSize(progress: 0.45))
        toolbar.onSizeChanged?(StrokeSize(progress: 0.65))
        toolbar.onSizeChanged?(StrokeSize(progress: 0.85))
        toolbar.onSizeEditingStateChanged?(false)

        XCTAssertEqual(doc.selectedItem?.style.size.progress ?? 0, 0.85, accuracy: 0.001)
        toolbar.onAction?(.undo)
        XCTAssertEqual(doc.selectedItem?.style.size.progress ?? 0, 0.25, accuracy: 0.001)
    }

    func testAnnotationControllerAdoptsFreehandCoWAppendAndDirtyRects() throws {
        let image = try makeSolidImage(width: 300, height: 200)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 300, height: 200)
        )
        defer { panel.close() }

        panel.showAnnotationToolbar(initialTool: .pen)
        let contentView = try XCTUnwrap(panel.contentView)
        let doc = try XCTUnwrap(panel.annotationDocumentForTesting)

        let p0 = CGPoint(x: 30, y: 40)
        let p1 = CGPoint(x: 60, y: 55)
        let p2 = CGPoint(x: 95, y: 80)

        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: p0, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let drag1 = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: p1, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 2, clickCount: 1, pressure: 1
        ))
        let drag2 = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: p2, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 3, clickCount: 1, pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: p2, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 4, clickCount: 1, pressure: 1
        ))

        contentView.mouseDown(with: down)
        contentView.mouseDragged(with: drag1)
        contentView.mouseDragged(with: drag2)
        if case let .pen(points) = doc.draft?.kind {
            XCTAssertEqual(points.count, 3)
        } else {
            XCTFail("Expected active pen draft with 3 points")
        }
        contentView.mouseUp(with: up)
        XCTAssertEqual(doc.items.count, 1)

        // Sub-threshold tap should be discarded by AnnotationInteractionHelpers.isMeaningfulDraft.
        let tapDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: CGPoint(x: 150, y: 100), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 5, clickCount: 1, pressure: 1
        ))
        let tapUp = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: CGPoint(x: 150.5, y: 100.5), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 6, clickCount: 1, pressure: 1
        ))
        contentView.mouseDown(with: tapDown)
        contentView.mouseUp(with: tapUp)
        XCTAssertEqual(doc.items.count, 1)
    }

    func testInlineTextEnforcesUTF8LimitViaSharedHelpers() throws {
        let image = try makeSolidImage(width: 300, height: 200)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 300, height: 200)
        )
        defer { panel.close() }

        panel.showAnnotationToolbar(initialTool: .text)
        let contentView = try XCTUnwrap(panel.contentView)
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: CGPoint(x: 24, y: 120), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        contentView.mouseDown(with: down)

        let editor = try XCTUnwrap(panel.inlineEditorForTesting)
        let oversized = String(repeating: "a", count: AnnotationItem.maxTextLength + 128)
        editor.stringValue = oversized
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: editor)

        XCTAssertLessThanOrEqual(editor.stringValue.utf8.count, AnnotationItem.maxTextLength)
    }

    private func centerPixelAlpha(of view: NSView) throws -> CGFloat {
        let size = view.bounds.size
        let width = max(1, Int(size.width.rounded()))
        let height = max(1, Int(size.height.rounded()))
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let gfxContext = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gfxContext
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
        let color = try XCTUnwrap(rep.colorAt(x: width / 2, y: height / 2))
        return color.alphaComponent
    }

    func testClickThroughLowOpacityKeepsOutlineAndBadgeLegibleAndRestoresCleanly() throws {
        // 1. Image pin: dimmed to 0.1 in normal mode vs click-through mode and restored cleanly.
        let image = try makeSolidImage(width: 320, height: 180)
        let imagePanel = PinPanel(
            content: .image(image, scale: 2),
            frame: CGRect(x: 100, y: 100, width: 160, height: 90)
        )
        defer { imagePanel.close() }

        imagePanel.setOpacity(0.1)
        XCTAssertEqual(imagePanel.alphaValue, 0.1, accuracy: 0.001)
        XCTAssertEqual(imagePanel.contentOpacityForTesting, 1.0, accuracy: 0.001)
        XCTAssertEqual(Double(imagePanel.imageLayerForTesting.opacity), 1.0, accuracy: 0.001)
        XCTAssertTrue(imagePanel.clickThroughBadgeForTesting.isHidden)

        imagePanel.setClickThrough(true)
        XCTAssertEqual(imagePanel.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertEqual(imagePanel.contentOpacityForTesting, 0.1, accuracy: 0.001)
        XCTAssertEqual(Double(imagePanel.imageLayerForTesting.opacity), 0.1, accuracy: 0.001)
        XCTAssertFalse(imagePanel.borderLayerForTesting.isHidden)
        XCTAssertEqual(imagePanel.borderLayerForTesting.borderWidth, 3.0, accuracy: 0.001)
        XCTAssertEqual(Double(imagePanel.borderLayerForTesting.opacity), 1.0, accuracy: 0.001)
        XCTAssertFalse(imagePanel.clickThroughBadgeForTesting.isHidden)
        XCTAssertEqual(imagePanel.clickThroughBadgeForTesting.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertEqual(Double(imagePanel.clickThroughBadgeForTesting.layer?.opacity ?? 1.0), 1.0, accuracy: 0.001)

        // Updating opacity while click-through keeps panel alphaValue at 1.0 and tracks content layer opacity.
        imagePanel.setOpacity(0.35)
        XCTAssertEqual(imagePanel.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertEqual(Double(imagePanel.imageLayerForTesting.opacity), 0.35, accuracy: 0.001)
        imagePanel.setOpacity(0.1)
        XCTAssertEqual(imagePanel.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertEqual(Double(imagePanel.imageLayerForTesting.opacity), 0.1, accuracy: 0.001)

        // Turning click-through off restores normal window-level opacity cleanly.
        imagePanel.setClickThrough(false)
        XCTAssertEqual(imagePanel.alphaValue, 0.1, accuracy: 0.001)
        XCTAssertEqual(imagePanel.contentOpacityForTesting, 1.0, accuracy: 0.001)
        XCTAssertEqual(Double(imagePanel.imageLayerForTesting.opacity), 1.0, accuracy: 0.001)
        XCTAssertTrue(imagePanel.clickThroughBadgeForTesting.isHidden)

        // 2. Direct-drawn color & text pins: card content dims to ~0.1 while panel/border/badge stay at 1.0.
        let colorPanel = PinPanel(
            content: .color(CCXColorSample(red: 51, green: 153, blue: 230)),
            frame: CGRect(x: 100, y: 100, width: 236, height: 88),
            state: PinState(opacity: 0.1, isClickThrough: true)
        )
        defer { colorPanel.close() }
        let colorView = try XCTUnwrap(colorPanel.contentView)

        XCTAssertEqual(colorPanel.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertEqual(colorPanel.contentOpacityForTesting, 0.1, accuracy: 0.001)
        XCTAssertEqual(colorPanel.borderLayerForTesting.borderWidth, 3.0, accuracy: 0.001)
        XCTAssertEqual(Double(colorPanel.borderLayerForTesting.opacity), 1.0, accuracy: 0.001)
        XCTAssertFalse(colorPanel.clickThroughBadgeForTesting.isHidden)
        XCTAssertEqual(colorPanel.clickThroughBadgeForTesting.alphaValue, 1.0, accuracy: 0.001)
        let dimmedColorAlpha = try centerPixelAlpha(of: colorView)
        XCTAssertEqual(dimmedColorAlpha, 0.1, accuracy: 0.08)

        colorPanel.setClickThrough(false)
        XCTAssertEqual(colorPanel.alphaValue, 0.1, accuracy: 0.001)
        XCTAssertEqual(colorPanel.contentOpacityForTesting, 1.0, accuracy: 0.001)
        let restoredColorAlpha = try centerPixelAlpha(of: colorView)
        XCTAssertGreaterThan(restoredColorAlpha, 0.9)

        let textPanel = PinPanel(
            content: .text("Click-through opacity test"),
            frame: CGRect(x: 100, y: 100, width: 200, height: 80)
        )
        defer { textPanel.close() }
        let textView = try XCTUnwrap(textPanel.contentView)
        textPanel.setOpacity(0.1)
        textPanel.setClickThrough(true)
        XCTAssertEqual(textPanel.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertEqual(textPanel.contentOpacityForTesting, 0.1, accuracy: 0.001)
        XCTAssertFalse(textPanel.clickThroughBadgeForTesting.isHidden)
        let dimmedTextAlpha = try centerPixelAlpha(of: textView)
        XCTAssertEqual(dimmedTextAlpha, 0.1, accuracy: 0.08)

        textPanel.setClickThrough(false)
        XCTAssertEqual(textPanel.alphaValue, 0.1, accuracy: 0.001)
        XCTAssertEqual(textPanel.contentOpacityForTesting, 1.0, accuracy: 0.001)
        let restoredTextAlpha = try centerPixelAlpha(of: textView)
        XCTAssertGreaterThan(restoredTextAlpha, 0.9)
    }
}
