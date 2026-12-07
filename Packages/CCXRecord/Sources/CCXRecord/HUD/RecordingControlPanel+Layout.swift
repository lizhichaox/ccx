import AppKit
import CCXCore
import Foundation

extension RecordingControlPanel {
    static let panelLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)

    func badgeSummary(for settings: RecordingSettings, paused: Bool) -> String {
        if paused {
            return CCXL10n.text("\(settings.format.label) · Paused", zh: "\(settings.format.label) · 已暂停")
        }
        let fps = settings.effectiveFPS
        guard settings.format.supportsAudio else { return "GIF · \(fps)fps" }
        switch (settings.effectiveSystemAudio, settings.effectiveMicrophone) {
        case (true, true):
            return CCXL10n.text("\(settings.format.label) · \(fps)fps · Sys+Mic", zh: "\(settings.format.label) · \(fps)fps · 系统+麦")
        case (true, false):
            return CCXL10n.text("\(settings.format.label) · \(fps)fps · Audio", zh: "\(settings.format.label) · \(fps)fps · 音频")
        case (false, true):
            return CCXL10n.text("\(settings.format.label) · \(fps)fps · Mic", zh: "\(settings.format.label) · \(fps)fps · 麦克风")
        case (false, false):
            return CCXL10n.text("\(settings.format.label) · \(fps)fps · Mute", zh: "\(settings.format.label) · \(fps)fps · 静音")
        }
    }

    static func clampedFrame(_ rect: CGRect, within bounds: CGRect) -> CGRect {
        let maxX = max(bounds.minX + 8, bounds.maxX - rect.width - 8)
        let maxY = max(bounds.minY + 6, bounds.maxY - rect.height - 6)
        let clampedX = min(max(rect.minX, bounds.minX + 8), maxX)
        let clampedY = min(max(rect.minY, bounds.minY + 6), maxY)
        return CGRect(x: clampedX.rounded(), y: clampedY.rounded(), width: rect.width, height: rect.height)
    }

    static func makeDivider() -> NSView {
        let divider = CCXLiquidGlassSurface.makeHairlineDivider(
            height: 18,
            wrapperWidth: 9,
            wrapperHeight: 20,
            color: NSColor.white.withAlphaComponent(0.24)
        )
        divider.setContentHuggingPriority(.required, for: .horizontal)
        divider.setContentCompressionResistancePriority(.required, for: .horizontal)
        return divider
    }

    static func frame(for captureRect: CGRect, size: CGSize, visibleFrame: CGRect) -> CGRect {
        let gap: CGFloat = 8
        var origin = CGPoint(x: (captureRect.midX - size.width / 2).rounded(), y: captureRect.minY - gap - size.height)
        if origin.y < visibleFrame.minY + 6 {
            let aboveY = captureRect.maxY + gap
            if aboveY + size.height <= visibleFrame.maxY - 6 {
                origin.y = aboveY
            } else {
                origin.y = visibleFrame.minY + 14
            }
        }
        let maxX = max(visibleFrame.minX + 8, visibleFrame.maxX - size.width - 8)
        let maxY = max(visibleFrame.minY + 6, visibleFrame.maxY - size.height - 6)
        origin.x = min(max(origin.x, visibleFrame.minX + 8), maxX)
        origin.y = min(max(origin.y, visibleFrame.minY + 6), maxY)
        return CGRect(origin: origin, size: size)
    }
}
