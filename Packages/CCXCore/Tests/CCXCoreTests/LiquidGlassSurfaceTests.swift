import AppKit
@testable import CCXCore
import SwiftUI
import XCTest

@MainActor
final class LiquidGlassSurfaceTests: XCTestCase {
    func testMakeBackgroundViewAppliesContinuousCornerMaskAndFrame() {
        let frame = CGRect(x: 0, y: 0, width: 220, height: 48)
        let surface = CCXLiquidGlassSurface.makeBackgroundView(
            cornerRadius: 16,
            frame: frame,
            fallbackMaterial: .hudWindow
        )

        XCTAssertEqual(surface.frame, frame)
        XCTAssertTrue(surface.wantsLayer)
        XCTAssertEqual(surface.layer?.cornerRadius, 16)
        XCTAssertEqual(surface.layer?.cornerCurve, .continuous)
        XCTAssertEqual(surface.layer?.masksToBounds, true)

        if #available(macOS 26.0, *) {
            let glass = surface as? NSGlassEffectView
            XCTAssertNotNil(glass)
            XCTAssertEqual(glass?.cornerRadius, 16)
        } else {
            let effect = surface as? NSVisualEffectView
            XCTAssertNotNil(effect)
            XCTAssertEqual(effect?.material, .hudWindow)
        }

        CCXLiquidGlassSurface.updateCornerRadius(22, on: surface)
        XCTAssertEqual(surface.layer?.cornerRadius, 22)
        XCTAssertEqual(surface.layer?.cornerCurve, .continuous)
        XCTAssertEqual(surface.layer?.masksToBounds, true)
        if #available(macOS 26.0, *) {
            XCTAssertEqual((surface as? NSGlassEffectView)?.cornerRadius, 22)
        }
    }

    func testMakeBackgroundViewEmbedsContentView() {
        let child = NSView(frame: CGRect(x: 0, y: 0, width: 100, height: 30))
        let surface = CCXLiquidGlassSurface.makeBackgroundView(
            cornerRadius: 12,
            frame: CGRect(x: 0, y: 0, width: 100, height: 30),
            fallbackMaterial: .hudWindow,
            contentView: child
        )

        if #available(macOS 26.0, *) {
            let glass = surface as? NSGlassEffectView
            XCTAssertTrue(glass?.contentView === child)
        } else {
            XCTAssertTrue(child.superview === surface)
        }
    }

    func testMakeHairlineDividerCreatesCentered1ptLine() {
        let divider = CCXLiquidGlassSurface.makeHairlineDivider(height: 18)
        XCTAssertFalse(divider.translatesAutoresizingMaskIntoConstraints)
        XCTAssertEqual(divider.subviews.count, 1)
        XCTAssertEqual(divider.fittingSize, CGSize(width: 9, height: 20))
        XCTAssertEqual(divider.subviews[0].wantsLayer, true)
        XCTAssertNotNil(divider.subviews[0].layer?.backgroundColor)
    }

    func testSwiftUIGlassSurfaceModifierRendersInHostingView() {
        let content = Text("CCX Glass")
            .padding(12)
            .ccxGlassSurface(cornerRadius: 14, fallbackTint: Color.black.opacity(0.08))
        let host = NSHostingView(rootView: content)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertGreaterThan(host.fittingSize.height, 0)
    }
}
