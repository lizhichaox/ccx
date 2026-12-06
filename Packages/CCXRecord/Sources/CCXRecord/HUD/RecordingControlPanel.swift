import AppKit
import CCXCore
import Foundation
import QuartzCore

/// Floating Liquid Glass control HUD shown below/above/inside the recorded region across
/// `ready`, `recording`, `paused`, `finalizing`, and `completed` phases.
@MainActor
final class RecordingControlPanel: NSPanel, NSWindowDelegate {
    private static let panelHeight: CGFloat = 44
    private static let cornerRadius: CGFloat = 14
    private static let controlHeight: CGFloat = 30
    private static let pulseAnimationKey = "ccx.recording.pulse"

    var onSettingsChanged: ((RecordingSettings) -> Void)?
    var onStart: (() -> Void)?
    var onSwitchToSnip: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onQuickSave: (() -> Void)?
    var onReveal: (() -> Void)?
    var onDiscard: (() -> Void)?

    private(set) var renderedPhase: RecordingPhase = .ready
    private(set) var hasCustomPosition = false
    private var isProgrammaticFrameUpdate = false
    private var lastRenderedSettings: RecordingSettings?
    private var lastRenderedTimerText = "00:00"
    private var lastRenderedFinalizingPercent: Int?
    private var settings: RecordingSettings
    private var captureRect: CGRect
    private var visibleFrame: CGRect

    private let contentContainer = ArrowCursorContainerView(frame: .zero)
    private let readyRow = NSStackView()
    private let countdownRow = NSStackView()
    private let recordingRow = NSStackView()
    private let finalizingRow = NSStackView()
    private let completedRow = NSStackView()
    private weak var activeRow: NSStackView?

    private let formatControl = FormatSegmentedControl()
    private let fpsPicker = FPSPickerControl()
    private let systemAudioButton = HUDIconToggleButton(
        activeSymbol: "speaker.wave.2.fill",
        inactiveSymbol: "speaker.slash",
        activeTint: .systemCyan
    )
    private let micButton = HUDIconToggleButton(
        activeSymbol: "mic.fill",
        inactiveSymbol: "mic.slash",
        activeTint: .systemGreen
    )
    private let cursorButton = HUDIconToggleButton(
        activeSymbol: "cursorarrow",
        inactiveSymbol: "cursorarrow",
        activeTint: .white
    )
    private let countdownButton = HUDIconToggleButton(
        activeSymbol: "timer",
        inactiveSymbol: "timer",
        activeTint: .systemYellow
    )

    private let countdownDot = NSView()
    private let countdownLabel = NSTextField(labelWithString: "")

    private let statusDot = NSView()
    private let timerLabel = NSTextField(labelWithString: "00:00")
    private let recordingBadgeLabel = NSTextField(labelWithString: "")
    private let micLevelMeter = MicLevelMeterView()
    private let pauseResumeButton = HUDIconToggleButton(
        activeSymbol: "pause.fill",
        inactiveSymbol: "pause.fill",
        activeTint: .white
    )

    private let spinner = NSProgressIndicator()
    private let finalizingLabel = NSTextField(labelWithString: CCXL10n.text("Finalizing...", zh: "正在生成…"))

    private let summaryLabel = NSTextField(labelWithString: "")

    var areAudioTogglesEnabled: Bool {
        systemAudioButton.isEnabled && micButton.isEnabled
    }

    var isReadyContainerVisible: Bool { activeRow === readyRow }
    var isCountdownContainerVisible: Bool { activeRow === countdownRow }
    var isRecordingContainerVisible: Bool { activeRow === recordingRow }
    var isFinalizingContainerVisible: Bool { activeRow === finalizingRow }
    var isCompletedContainerVisible: Bool { activeRow === completedRow }
    var countdownTextForTesting: String { countdownLabel.stringValue }
    var isMicLevelMeterVisible: Bool { !micLevelMeter.isHidden && activeRow === recordingRow }
    var micLevelForTesting: Float { micLevelMeter.level }
    var timerText: String { timerLabel.stringValue }
    var finalizingTextForTesting: String { finalizingLabel.stringValue }
    var summaryText: String { summaryLabel.stringValue }
    var summaryToolTipForTesting: String? { summaryLabel.toolTip }
    var isRecordingPulseActiveForTesting: Bool {
        statusDot.layer?.animation(forKey: Self.pulseAnimationKey) != nil
    }
    var isPopupMenuOpen: Bool { fpsPicker.isMenuOpen }
    var fpsBadgeText: String { fpsPicker.displayText }
    var recordingBadgeText: String { recordingBadgeLabel.stringValue }
    var availableFPSMenuOptions: [Int] { fpsPicker.currentOptions }
    var activeRowView: NSView? { activeRow }
    var contentContainerBounds: CGRect { contentContainer.bounds }
    var activeControlFramesInContent: [CGRect] {
        guard let activeRow else { return [] }
        return activeRow.arrangedSubviews
            .filter { !$0.isHidden }
            .map { $0.convert($0.bounds, to: contentContainer) }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(captureRect: CGRect, visibleFrame: CGRect, settings: RecordingSettings) {
        self.captureRect = captureRect
        self.visibleFrame = visibleFrame
        self.settings = settings

        let initialSize = CGSize(width: 420, height: Self.panelHeight)
        let initialFrame = Self.frame(for: captureRect, size: initialSize, visibleFrame: visibleFrame)
        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Keep the control HUD strictly above the full-display interactive border panel.
        isFloatingPanel = true
        level = .statusBarLevelPlusOne
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        sharingType = .none
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        appearance = NSAppearance(named: .darkAqua)
        delegate = self

        buildHierarchy()
        contentContainer.autoresizingMask = [.width, .height]
        let surface = CCXLiquidGlassSurface.makeBackgroundView(
            cornerRadius: Self.cornerRadius,
            frame: CGRect(origin: .zero, size: initialSize),
            tintColor: NSColor(white: 0.09, alpha: 0.78),
            contentView: contentContainer
        )
        surface.appearance = NSAppearance(named: .darkAqua)
        surface.layer?.borderWidth = 0.75
        surface.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        contentView = surface
        initialFirstResponder = nil
        update(phase: .ready, settings: settings, elapsedSeconds: 0)
        makeFirstResponder(nil)
    }

    func windowDidMove(_ notification: Notification) {
        guard !isProgrammaticFrameUpdate else { return }
        hasCustomPosition = true
    }

    func updateCaptureRect(_ newRect: CGRect) {
        captureRect = newRect
        hasCustomPosition = false
        resizeToFitActiveRow(recenter: true)
    }

    func updateVisibleFrame(_ newVisibleFrame: CGRect) {
        guard !newVisibleFrame.isNull, !newVisibleFrame.isInfinite,
              newVisibleFrame.width > 0, newVisibleFrame.height > 0
        else { return }
        visibleFrame = newVisibleFrame
        if hasCustomPosition {
            let clamped = Self.clampedFrame(frame, within: newVisibleFrame)
            if clamped.origin != frame.origin {
                isProgrammaticFrameUpdate = true
                setFrameOrigin(clamped.origin)
                isProgrammaticFrameUpdate = false
            }
        }
        resizeToFitActiveRow(recenter: !hasCustomPosition)
    }

    /// Stops animations, clears delegate and callbacks, and closes the panel cleanly.
    func tearDown() {
        stopRecordingPulse()
        spinner.stopAnimation(nil)
        micLevelMeter.setLevel(0)
        delegate = nil
        onSettingsChanged = nil
        onStart = nil; onSwitchToSnip = nil; onTogglePause = nil; onStop = nil; onCancel = nil
        onCopy = nil; onSave = nil; onQuickSave = nil; onReveal = nil; onDiscard = nil
        orderOut(nil)
        close()
    }

    func setTemporarilyHidden(_ hidden: Bool) {
        alphaValue = hidden ? 0 : 1
        ignoresMouseEvents = hidden
    }

    func updateElapsedSeconds(_ elapsedSeconds: TimeInterval) {
        guard renderedPhase == .recording || renderedPhase == .paused else { return }
        let formatted = RecordingResult.formatDuration(elapsedSeconds)
        guard formatted != lastRenderedTimerText else { return }
        let lengthChanged = formatted.count != lastRenderedTimerText.count
        lastRenderedTimerText = formatted
        timerLabel.stringValue = formatted
        if lengthChanged {
            resizeToFitActiveRow(recenter: false)
        }
    }

    func updateMicrophoneLevel(_ level: Float) {
        guard renderedPhase == .recording, settings.effectiveMicrophone else {
            micLevelMeter.setLevel(0)
            return
        }
        micLevelMeter.setLevel(level)
    }

    func updateFinalizingProgress(_ progress: Double) {
        guard renderedPhase == .finalizing, settings.format == .gif else { return }
        let clamped = progress.isFinite ? min(max(progress, 0), 1) : 0
        let percent = Int((clamped * 100).rounded())
        guard percent != lastRenderedFinalizingPercent else { return }
        lastRenderedFinalizingPercent = percent
        let formatted = CCXL10n.text("Encoding GIF \(percent)%...", zh: "正在生成 GIF \(percent)%…")
        let lengthChanged = formatted.count != finalizingLabel.stringValue.count
        finalizingLabel.stringValue = formatted
        if lengthChanged {
            resizeToFitActiveRow(recenter: false)
        }
    }

    func update(phase: RecordingPhase, settings: RecordingSettings, elapsedSeconds: TimeInterval) {
        self.settings = settings
        let phaseChanged = renderedPhase != phase
        if !phaseChanged, lastRenderedSettings == settings {
            switch phase {
            case .recording, .paused:
                updateElapsedSeconds(elapsedSeconds)
            case .ready, .countdown, .finalizing, .completed:
                break
            }
            return
        }

        renderedPhase = phase
        lastRenderedSettings = settings

        switch phase {
        case .ready:
            mountActiveRow(readyRow)
            lastRenderedTimerText = "00:00"
            formatControl.selectedFormat = settings.format
            fpsPicker.update(format: settings.format, selectedFPS: settings.effectiveFPS)

            let supportsAudio = settings.format.supportsAudio
            systemAudioButton.isEnabled = supportsAudio
            systemAudioButton.isActive = settings.effectiveSystemAudio
            systemAudioButton.toolTip = supportsAudio
                ? (
                    settings.effectiveSystemAudio
                        ? CCXL10n.text("System Audio: On", zh: "系统音频：开启")
                        : CCXL10n.text("System Audio: Off", zh: "系统音频：关闭")
                )
                : CCXL10n.text("System Audio (MP4 / MOV only)", zh: "系统音频（仅支持 MP4 / MOV）")

            micButton.isEnabled = supportsAudio
            micButton.isActive = settings.effectiveMicrophone
            micButton.toolTip = supportsAudio
                ? (
                    settings.effectiveMicrophone
                        ? CCXL10n.text("Microphone: On", zh: "麦克风：开启")
                        : CCXL10n.text("Microphone: Off", zh: "麦克风：关闭")
                )
                : CCXL10n.text("Microphone (MP4 / MOV only)", zh: "麦克风（仅支持 MP4 / MOV）")

            cursorButton.isActive = settings.showsCursor
            cursorButton.toolTip = settings.showsCursor
                ? CCXL10n.text("Mouse Cursor: Shown", zh: "鼠标指针：显示")
                : CCXL10n.text("Mouse Cursor: Hidden", zh: "鼠标指针：隐藏")

            countdownButton.isActive = settings.countdownSeconds > 0
            countdownButton.toolTip = settings.countdownSeconds > 0
                ? CCXL10n.text("Countdown: 3s", zh: "倒计时：3 秒")
                : CCXL10n.text("Countdown: Off", zh: "倒计时：关闭")
            micLevelMeter.setLevel(0)
            stopRecordingPulse()
            spinner.stopAnimation(nil)

        case .countdown(let remaining):
            mountActiveRow(countdownRow)
            stopRecordingPulse()
            spinner.stopAnimation(nil)
            micLevelMeter.setLevel(0)
            let secs = max(1, remaining)
            countdownLabel.stringValue = CCXL10n.text("Starting in \(secs)…", zh: "\(secs) 秒后开始…")

        case .recording:
            mountActiveRow(recordingRow)
            statusDot.layer?.backgroundColor = NSColor.systemRed.cgColor
            startRecordingPulse()
            let formatted = RecordingResult.formatDuration(elapsedSeconds)
            lastRenderedTimerText = formatted
            timerLabel.stringValue = formatted
            recordingBadgeLabel.stringValue = badgeSummary(for: settings, paused: false)
            recordingBadgeLabel.textColor = NSColor.white.withAlphaComponent(0.76)
            micLevelMeter.isHidden = !settings.effectiveMicrophone
            if !settings.effectiveMicrophone {
                micLevelMeter.setLevel(0)
            }
            pauseResumeButton.configure(
                symbol: "pause.fill",
                tint: .white,
                tooltip: CCXL10n.text("Pause (Space)", zh: "暂停 (Space)"),
                isActive: false
            )
            spinner.stopAnimation(nil)

        case .paused:
            mountActiveRow(recordingRow)
            stopRecordingPulse()
            statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            let formatted = RecordingResult.formatDuration(elapsedSeconds)
            lastRenderedTimerText = formatted
            timerLabel.stringValue = formatted
            recordingBadgeLabel.stringValue = badgeSummary(for: settings, paused: true)
            recordingBadgeLabel.textColor = NSColor.systemOrange
            micLevelMeter.isHidden = !settings.effectiveMicrophone
            micLevelMeter.setLevel(0)
            pauseResumeButton.configure(
                symbol: "play.fill",
                tint: .systemCyan,
                tooltip: CCXL10n.text("Resume (Space)", zh: "继续 (Space)"),
                isActive: true
            )
            spinner.stopAnimation(nil)

        case .finalizing:
            mountActiveRow(finalizingRow)
            stopRecordingPulse()
            micLevelMeter.setLevel(0)
            lastRenderedFinalizingPercent = nil
            finalizingLabel.stringValue = settings.format == .gif
                ? CCXL10n.text("Encoding GIF...", zh: "正在生成 GIF…")
                : CCXL10n.text("Saving \(settings.format.label)...", zh: "正在保存 \(settings.format.label)…")
            spinner.startAnimation(nil)

        case .completed(let result):
            mountActiveRow(completedRow)
            stopRecordingPulse()
            micLevelMeter.setLevel(0)
            summaryLabel.stringValue = "\(result.format.label) · \(result.formattedDuration) · \(result.formattedFileSize)"
            let pxW = max(1, Int(result.pixelSize.width.rounded()))
            let pxH = max(1, Int(result.pixelSize.height.rounded()))
            summaryLabel.toolTip = "\(pxW) × \(pxH) · \(result.format.label) · \(result.formattedDuration) · \(result.formattedFileSize)"
            spinner.stopAnimation(nil)
        }

        resizeToFitActiveRow(recenter: phaseChanged)
    }

    private func startRecordingPulse() {
        guard let dotLayer = statusDot.layer else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            dotLayer.removeAnimation(forKey: Self.pulseAnimationKey)
            dotLayer.opacity = 1
            return
        }
        guard dotLayer.animation(forKey: Self.pulseAnimationKey) == nil else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = 0.32
        pulse.duration = 0.9
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        dotLayer.add(pulse, forKey: Self.pulseAnimationKey)
    }

    private func stopRecordingPulse() {
        statusDot.layer?.removeAnimation(forKey: Self.pulseAnimationKey)
        statusDot.layer?.opacity = 1
    }

    private static func clampedFrame(_ rect: CGRect, within bounds: CGRect) -> CGRect {
        let maxX = max(bounds.minX + 8, bounds.maxX - rect.width - 8)
        let maxY = max(bounds.minY + 6, bounds.maxY - rect.height - 6)
        let clampedX = min(max(rect.minX, bounds.minX + 8), maxX)
        let clampedY = min(max(rect.minY, bounds.minY + 6), maxY)
        return CGRect(x: clampedX.rounded(), y: clampedY.rounded(), width: rect.width, height: rect.height)
    }

    // MARK: - Test & Control Helpers

    func selectFormat(_ format: RecordingFormat) {
        var updated = settings
        updated.format = format
        settings = updated
        onSettingsChanged?(updated)
    }

    func selectFPS(_ fps: Int) {
        var updated = settings
        updated.setFPS(fps)
        guard updated != settings else { return }
        settings = updated
        onSettingsChanged?(updated)
    }

    func toggleSystemAudio() {
        guard settings.format.supportsAudio else { return }
        var updated = settings
        updated.capturesSystemAudio.toggle()
        settings = updated
        onSettingsChanged?(updated)
    }

    func toggleMicrophone() {
        guard settings.format.supportsAudio else { return }
        var updated = settings
        updated.capturesMicrophone.toggle()
        settings = updated
        onSettingsChanged?(updated)
    }

    func toggleCursor() {
        var updated = settings
        updated.showsCursor.toggle()
        settings = updated
        onSettingsChanged?(updated)
    }

    func toggleCountdown() {
        var updated = settings
        updated.countdownSeconds = (updated.countdownSeconds == 3) ? 0 : 3
        settings = updated
        onSettingsChanged?(updated)
    }

    private func badgeSummary(for settings: RecordingSettings, paused: Bool) -> String {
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

    // MARK: - Layout & Construction

    private func buildHierarchy() {
        buildReadyRow()
        buildCountdownRow()
        buildRecordingRow()
        buildFinalizingRow()
        buildCompletedRow()
    }

    private func mountActiveRow(_ row: NSStackView) {
        guard activeRow !== row else { return }
        activeRow?.removeFromSuperview()
        row.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            row.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            row.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])
        activeRow = row
        makeFirstResponder(nil)
    }

    private func resizeToFitActiveRow(recenter: Bool) {
        guard let activeRow else { return }
        activeRow.layoutSubtreeIfNeeded()
        let targetWidth = max(156, ceil(activeRow.fittingSize.width))
        let targetSize = CGSize(width: targetWidth, height: Self.panelHeight)
        let shouldRecenter = recenter && !hasCustomPosition
        let widthChanged = abs(frame.width - targetSize.width) >= 1
        let heightChanged = abs(frame.height - targetSize.height) >= 1
        guard shouldRecenter || widthChanged || heightChanged else { return }

        let nextFrame: CGRect
        if shouldRecenter {
            nextFrame = Self.frame(for: captureRect, size: targetSize, visibleFrame: visibleFrame)
        } else {
            let clampFrame = resolvedClampFrameForCustomPosition()
            let centeredX = (frame.midX - targetSize.width / 2).rounded()
            let maxX = max(clampFrame.minX + 8, clampFrame.maxX - targetSize.width - 8)
            let clampedX = min(max(centeredX, clampFrame.minX + 8), maxX)
            let maxY = max(clampFrame.minY + 6, clampFrame.maxY - targetSize.height - 6)
            let clampedY = min(max(frame.minY, clampFrame.minY + 6), maxY)
            nextFrame = CGRect(x: clampedX, y: clampedY, width: targetSize.width, height: targetSize.height)
        }
        isProgrammaticFrameUpdate = true
        setFrame(nextFrame, display: true)
        isProgrammaticFrameUpdate = false
        let boundsRect = CGRect(origin: .zero, size: targetSize)
        contentView?.frame = boundsRect
        contentContainer.frame = boundsRect
        contentView?.layoutSubtreeIfNeeded()
    }

    private func buildReadyRow() {
        readyRow.orientation = .horizontal
        readyRow.alignment = .centerY
        readyRow.spacing = 6
        readyRow.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10)

        formatControl.onSelectFormat = { [weak self] selected in
            self?.selectFormat(selected)
        }
        fpsPicker.onSelectFPS = { [weak self] fps in
            self?.selectFPS(fps)
        }

        systemAudioButton.onTap = { [weak self] in self?.toggleSystemAudio() }
        micButton.onTap = { [weak self] in self?.toggleMicrophone() }
        cursorButton.onTap = { [weak self] in self?.toggleCursor() }
        countdownButton.onTap = { [weak self] in self?.toggleCountdown() }

        let audioTogglesStack = NSStackView(views: [systemAudioButton, micButton, cursorButton, countdownButton])
        audioTogglesStack.orientation = .horizontal
        audioTogglesStack.alignment = .centerY
        audioTogglesStack.spacing = 4
        audioTogglesStack.setHuggingPriority(.required, for: .horizontal)

        let snipButton = HUDIconOnlyButton(
            symbol: "viewfinder",
            tooltip: CCXL10n.text("Switch to Snip (S)", zh: "切换为截屏 (S)")
        ) { [weak self] in
            self?.onSwitchToSnip?()
        }
        let startButton = PrimaryPillButton(
            symbol: "record.circle.fill",
            title: CCXL10n.text("Start", zh: "开始录制"),
            backgroundColor: .systemRed,
            tooltip: CCXL10n.text("Start Recording (Return / Space)", zh: "开始录制 (Return / Space)")
        ) { [weak self] in
            self?.onStart?()
        }
        let cancelButton = CloseIconButton(tooltip: CCXL10n.text("Cancel (Esc)", zh: "取消 (Esc)")) { [weak self] in
            self?.onCancel?()
        }

        readyRow.addArrangedSubview(formatControl)
        readyRow.addArrangedSubview(fpsPicker)
        readyRow.addArrangedSubview(Self.makeDivider())
        readyRow.addArrangedSubview(audioTogglesStack)
        readyRow.addArrangedSubview(Self.makeDivider())
        readyRow.addArrangedSubview(snipButton)
        readyRow.addArrangedSubview(startButton)
        readyRow.addArrangedSubview(cancelButton)
    }

    private func buildCountdownRow() {
        countdownRow.orientation = .horizontal
        countdownRow.alignment = .centerY
        countdownRow.spacing = 8
        countdownRow.edgeInsets = NSEdgeInsets(top: 7, left: 14, bottom: 7, right: 10)

        countdownDot.wantsLayer = true
        countdownDot.layer?.cornerRadius = 4
        countdownDot.layer?.backgroundColor = NSColor.systemYellow.cgColor
        countdownDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            countdownDot.widthAnchor.constraint(equalToConstant: 8),
            countdownDot.heightAnchor.constraint(equalToConstant: 8),
        ])

        countdownLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        countdownLabel.textColor = .white
        countdownLabel.setContentHuggingPriority(.required, for: .horizontal)
        countdownLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let cancelButton = CloseIconButton(tooltip: CCXL10n.text("Cancel (Esc)", zh: "取消 (Esc)")) { [weak self] in
            self?.onCancel?()
        }

        countdownRow.addArrangedSubview(countdownDot)
        countdownRow.addArrangedSubview(countdownLabel)
        countdownRow.addArrangedSubview(cancelButton)
    }

    private func buildRecordingRow() {
        recordingRow.orientation = .horizontal
        recordingRow.alignment = .centerY
        recordingRow.spacing = 6
        recordingRow.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 10)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8),
        ])

        timerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold)
        timerLabel.textColor = .white
        timerLabel.setContentHuggingPriority(.required, for: .horizontal)
        timerLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        recordingBadgeLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        recordingBadgeLabel.textColor = NSColor.white.withAlphaComponent(0.76)
        recordingBadgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        recordingBadgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let infoStack = NSStackView(views: [timerLabel, recordingBadgeLabel])
        infoStack.orientation = .horizontal
        infoStack.alignment = .firstBaseline
        infoStack.spacing = 6
        infoStack.setHuggingPriority(.required, for: .horizontal)

        pauseResumeButton.onTap = { [weak self] in self?.onTogglePause?() }

        let stopButton = PrimaryPillButton(
            symbol: "stop.fill",
            title: CCXL10n.text("Stop", zh: "停止"),
            backgroundColor: .systemRed,
            tooltip: CCXL10n.text("Stop Recording (Return)", zh: "停止录制 (Return)")
        ) { [weak self] in
            self?.onStop?()
        }
        let discardButton = CloseIconButton(tooltip: CCXL10n.text("Cancel Recording (Esc)", zh: "取消录制 (Esc)")) { [weak self] in
            self?.onCancel?()
        }

        recordingRow.addArrangedSubview(statusDot)
        recordingRow.addArrangedSubview(infoStack)
        recordingRow.addArrangedSubview(micLevelMeter)
        recordingRow.addArrangedSubview(Self.makeDivider())
        recordingRow.addArrangedSubview(pauseResumeButton)
        recordingRow.addArrangedSubview(stopButton)
        recordingRow.addArrangedSubview(discardButton)
    }

    private func resolvedClampFrameForCustomPosition() -> CGRect {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let matchingScreen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return matchingScreen.visibleFrame
        }
        if let currentScreen = screen {
            return currentScreen.visibleFrame
        }
        return visibleFrame
    }

    private func buildFinalizingRow() {
        finalizingRow.orientation = .horizontal
        finalizingRow.alignment = .centerY
        finalizingRow.spacing = 8
        finalizingRow.edgeInsets = NSEdgeInsets(top: 7, left: 16, bottom: 7, right: 10)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true

        finalizingLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        finalizingLabel.textColor = .white
        finalizingLabel.setContentHuggingPriority(.required, for: .horizontal)
        finalizingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let cancelButton = CloseIconButton(tooltip: CCXL10n.text("Cancel Finalizing", zh: "取消保存")) { [weak self] in
            self?.onCancel?()
        }

        finalizingRow.addArrangedSubview(spinner)
        finalizingRow.addArrangedSubview(finalizingLabel)
        finalizingRow.addArrangedSubview(cancelButton)
    }

    private func buildCompletedRow() {
        completedRow.orientation = .horizontal
        completedRow.alignment = .centerY
        completedRow.spacing = 6
        completedRow.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 10)

        let doneIcon = NSImageView()
        let doneConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        doneIcon.image = NSImage(
            systemSymbolName: "checkmark.circle.fill",
            accessibilityDescription: CCXL10n.text("Recorded", zh: "录制完成")
        )?
            .withSymbolConfiguration(doneConfig)
        doneIcon.contentTintColor = .systemGreen
        doneIcon.imageScaling = .scaleNone
        doneIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            doneIcon.widthAnchor.constraint(equalToConstant: 16),
            doneIcon.heightAnchor.constraint(equalToConstant: 16),
        ])

        summaryLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        summaryLabel.textColor = .white
        summaryLabel.lineBreakMode = .byTruncatingMiddle
        summaryLabel.setContentHuggingPriority(.required, for: .horizontal)
        summaryLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let summaryStack = NSStackView(views: [doneIcon, summaryLabel])
        summaryStack.orientation = .horizontal
        summaryStack.alignment = .centerY
        summaryStack.spacing = 5
        summaryStack.setHuggingPriority(.required, for: .horizontal)

        let copyButton = HUDIconOnlyButton(symbol: "doc.on.doc", tooltip: CCXL10n.text("Copy File (⌘C)", zh: "拷贝文件 (⌘C)")) { [weak self] in
            self?.onCopy?()
        }
        let saveButton = HUDIconOnlyButton(symbol: "square.and.arrow.down", tooltip: CCXL10n.text("Save As (⌘S)", zh: "另存为 (⌘S)")) { [weak self] in
            self?.onSave?()
        }
        let revealButton = HUDIconOnlyButton(symbol: "folder", tooltip: CCXL10n.text("Save & Reveal in Finder (⌘R)", zh: "保存并在访达中显示 (⌘R)")) { [weak self] in
            self?.onReveal?()
        }
        let actionsStack = NSStackView(views: [saveButton, revealButton])
        actionsStack.orientation = .horizontal
        actionsStack.alignment = .centerY
        actionsStack.spacing = 4
        actionsStack.setHuggingPriority(.required, for: .horizontal)

        let quickSaveButton = PrimaryPillButton(
            symbol: "arrow.down.circle.fill",
            title: CCXL10n.text("Quick Save", zh: "快速保存"),
            backgroundColor: .systemGreen,
            tooltip: CCXL10n.text("Quick Save (Return / ⇧⌘S)", zh: "快速保存 (Return / ⇧⌘S)")
        ) { [weak self] in
            self?.onQuickSave?()
        }
        let discardButton = CloseIconButton(tooltip: CCXL10n.text("Discard (Esc)", zh: "丢弃 (Esc)")) { [weak self] in
            self?.onDiscard?()
        }

        completedRow.addArrangedSubview(summaryStack)
        completedRow.addArrangedSubview(Self.makeDivider())
        completedRow.addArrangedSubview(actionsStack)
        completedRow.addArrangedSubview(quickSaveButton)
        completedRow.addArrangedSubview(copyButton)
        completedRow.addArrangedSubview(discardButton)
    }

    private static func makeDivider() -> NSView {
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

private extension NSWindow.Level {
    static let statusBarLevelPlusOne = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
}
