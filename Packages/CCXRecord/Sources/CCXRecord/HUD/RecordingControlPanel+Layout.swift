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

    // MARK: - Layout & Construction

    func buildHierarchy() {
        buildReadyRow()
        buildCountdownRow()
        buildRecordingRow()
        buildFinalizingRow()
        buildCompletedRow()
    }

    func mountActiveRow(_ row: NSStackView) {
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

    func resizeToFitActiveRow(recenter: Bool) {
        guard let activeRow else { return }
        activeRow.layoutSubtreeIfNeeded()
        let targetWidth = max(156, ceil(activeRow.fittingSize.width))
        let targetSize = CGSize(width: targetWidth, height: Self.panelHeight)
        let shouldRecenter = recenter && !hasCustomPosition
        let widthChanged = abs(frame.width - targetSize.width) >= 1
        let heightChanged = abs(frame.height - targetSize.height) >= 1
        let sizeChanged = widthChanged || heightChanged
        guard shouldRecenter || sizeChanged else { return }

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
        let previousFrame = frame
        isProgrammaticFrameUpdate = true
        setFrame(nextFrame, display: true)
        isProgrammaticFrameUpdate = false
        let boundsRect = CGRect(origin: .zero, size: targetSize)
        contentView?.frame = boundsRect
        contentContainer.frame = boundsRect
        contentView?.layoutSubtreeIfNeeded()
        if sizeChanged {
            invalidateShadow()
        }
        if nextFrame != previousFrame {
            notifyHUDFrameChanged()
        }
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

        let startNowTooltip = CCXL10n.text("Start Now (Return / Space)", zh: "立即开始 (Return / Space)")
        countdownLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        countdownLabel.textColor = .white
        countdownLabel.toolTip = startNowTooltip
        countdownLabel.setContentHuggingPriority(.required, for: .horizontal)
        countdownLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let startNowButton = HUDIconOnlyButton(
            symbol: "play.fill",
            tooltip: startNowTooltip
        ) { [weak self] in
            self?.onSkipCountdown?()
        }
        let cancelButton = CloseIconButton(tooltip: CCXL10n.text("Cancel (Esc)", zh: "取消 (Esc)")) { [weak self] in
            self?.onCancel?()
        }

        countdownRow.addArrangedSubview(countdownDot)
        countdownRow.addArrangedSubview(countdownLabel)
        countdownRow.addArrangedSubview(startNowButton)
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

        pauseResumeButton.onTap = { [weak self] in
            self?.onTogglePause?()
            self?.resignKeyFocusIfNeeded()
        }

        let stopButton = PrimaryPillButton(
            symbol: "stop.fill",
            title: CCXL10n.text("Stop", zh: "停止"),
            backgroundColor: .systemRed,
            tooltip: CCXL10n.text("Stop Recording", zh: "停止录制")
        ) { [weak self] in
            self?.onStop?()
            self?.resignKeyFocusIfNeeded()
        }
        let discardButton = CloseIconButton(tooltip: CCXL10n.text("Cancel Recording", zh: "取消录制")) { [weak self] in
            self?.onCancel?()
            self?.resignKeyFocusIfNeeded()
        }

        recordingRow.addArrangedSubview(statusDot)
        recordingRow.addArrangedSubview(infoStack)
        recordingRow.addArrangedSubview(micLevelMeter)
        recordingRow.addArrangedSubview(Self.makeDivider())
        recordingRow.addArrangedSubview(pauseResumeButton)
        recordingRow.addArrangedSubview(stopButton)
        recordingRow.addArrangedSubview(discardButton)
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

        let cancelButton = CloseIconButton(tooltip: CCXL10n.text("Discard Recording", zh: "丢弃录屏")) { [weak self] in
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
}
