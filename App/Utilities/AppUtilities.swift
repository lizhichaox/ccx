import AppKit
import Foundation

enum AppVersion {
    static var marketingVersion: String {
        marketingVersion(from: Bundle.main.infoDictionary)
    }

    static func marketingVersion(from info: [String: Any]?) -> String {
        (info?["CFBundleShortVersionString"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "0.1.0"
    }

    static var shortDisplay: String {
        shortDisplay(from: Bundle.main.infoDictionary)
    }

    static func shortDisplay(from info: [String: Any]?) -> String {
        let version = marketingVersion(from: info)
        let build = (info?["CFBundleVersion"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "1"
        return "\(version) (\(build))"
    }
}

/// Multi-display screen lookup and clamping helpers shared by Settings, Setup Guide,
/// and the menu bar popover so auxiliary windows always open on the intended display.
@MainActor
enum WindowScreenLocator {
    static func screen(for rect: NSRect) -> NSScreen? {
        let screens = NSScreen.screens
        if let index = matchingScreenIndex(for: rect, in: screens.map(\.frame)) {
            return screens[index]
        }
        return activeCursorScreen()
    }

    /// Selects the index of the display frame containing `rect`'s midpoint, or the display with the
    /// largest positive intersection area when the midpoint lies outside all displays.
    static func matchingScreenIndex(for rect: NSRect, in screenFrames: [NSRect]) -> Int? {
        guard !rect.isNull,
              !rect.isInfinite,
              rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.size.width.isFinite,
              rect.size.height.isFinite
        else {
            return nil
        }

        let center = NSPoint(x: rect.midX, y: rect.midY)
        if let centerIndex = screenFrames.firstIndex(where: { $0.contains(center) }) {
            return centerIndex
        }

        var bestIndex: Int?
        var bestArea: CGFloat = 0
        for (index, frame) in screenFrames.enumerated() {
            let overlap = frame.intersection(rect)
            guard !overlap.isNull, !overlap.isEmpty, overlap.width > 0, overlap.height > 0 else {
                continue
            }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestIndex = index
            }
        }
        return bestIndex
    }

    static func activeCursorScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    static func isSameScreen(_ lhs: NSScreen?, _ rhs: NSScreen?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        if lhs === rhs { return true }
        if let lhsID = displayID(of: lhs), let rhsID = displayID(of: rhs) {
            return lhsID == rhsID
        }
        return lhs == rhs
    }

    static func clampOrigin(
        _ origin: NSPoint,
        windowSize: NSSize,
        to visibleFrame: NSRect,
        horizontalInset: CGFloat = 8,
        bottomInset: CGFloat = 8,
        topInset: CGFloat = 6
    ) -> NSPoint {
        let minX = visibleFrame.minX + horizontalInset
        let maxX = max(minX, visibleFrame.maxX - windowSize.width - horizontalInset)
        let minY = visibleFrame.minY + bottomInset
        let maxY = max(minY, visibleFrame.maxY - windowSize.height - topInset)
        return NSPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(number.uint32Value)
    }
}
