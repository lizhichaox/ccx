import AppKit
import CCXCore
import Foundation
import QuartzCore

/// Compact 4-bar live microphone RMS level meter displayed in the recording HUD.
@MainActor
final class MicLevelMeterView: NSView {
    private static let barThresholds: [Float] = [0.10, 0.32, 0.58, 0.82]
    private static let idleColor = NSColor.white.withAlphaComponent(0.22).cgColor
    private static let activeColor = NSColor.systemGreen.cgColor
    private static let peakColor = NSColor.systemYellow.cgColor

    private var barLayers: [CALayer] = []
    private(set) var level: Float = 0

    override var intrinsicContentSize: NSSize { NSSize(width: 20, height: 16) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.levelIndicator)
        setAccessibilityLabel(CCXL10n.text("Microphone Input Level", zh: "麦克风输入音量"))
        setAccessibilityValue("0%")
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 20),
            heightAnchor.constraint(equalToConstant: 16),
        ])
        for _ in 0..<4 {
            let bar = CALayer()
            bar.cornerRadius = 1.25
            bar.backgroundColor = Self.idleColor
            layer?.addSublayer(bar)
            barLayers.append(bar)
        }
        updateBars()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        updateBars()
    }

    func setLevel(_ newLevel: Float) {
        let clamped = newLevel.isFinite ? min(max(newLevel, 0), 1) : 0
        guard abs(clamped - level) >= 0.015 || (clamped == 0 && level != 0) else { return }
        level = clamped
        setAccessibilityValue("\(Int((clamped * 100).rounded()))%")
        updateBars()
    }

    private func updateBars() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let barWidth: CGFloat = 3
        let spacing: CGFloat = 2
        let startX: CGFloat = 1
        let baseY: CGFloat = 2
        let minHeight: CGFloat = 3
        let maxHeight: CGFloat = max(4, bounds.height - 4)

        for (index, bar) in barLayers.enumerated() {
            let targetMaxHeight = minHeight + (maxHeight - minHeight) * (CGFloat(index + 1) / 4.0)
            let threshold = Self.barThresholds[index]
            let isLit = level >= threshold
            let barHeight = isLit
                ? max(minHeight, targetMaxHeight * CGFloat(min(1, max(0.35, level / max(0.01, threshold + 0.15)))))
                : minHeight
            bar.frame = CGRect(
                x: startX + CGFloat(index) * (barWidth + spacing),
                y: baseY,
                width: barWidth,
                height: min(targetMaxHeight, barHeight)
            )
            if !isLit {
                bar.backgroundColor = Self.idleColor
            } else if index == 3 && level >= 0.88 {
                bar.backgroundColor = Self.peakColor
            } else {
                bar.backgroundColor = Self.activeColor
            }
        }
    }
}
