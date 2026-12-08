import AppKit
import CCXCore
import SwiftUI

// MARK: - Shortcut Recording Controller Logic

extension SettingsWindowController {
    func startRecordingShortcut(for action: CCXHotKeyAction = .snip) {
        if hotKeyState.recordingAction == action { return }
        if hotKeyState.recordingAction != nil {
            stopRecordingShortcut()
        }
        hotKeyState.recordingAction = action
        hotKeyState.liveRecordingModifiers = []
        if action == .snip {
            hotKeyState.shortcutFeedback = nil
        } else {
            hotKeyState.optionalFeedbackAction = nil
            hotKeyState.optionalFeedbackMessage = nil
        }
        (window as? DismissibleWindow)?.suppressDismissKeyEquivalents = true
        onBeginShortcutRecording()
        installShortcutMonitor()
        scheduleWindowHeightSync()
    }

    func stopRecordingShortcut(clearFeedback: Bool = true) {
        let wasRecording = hotKeyState.recordingAction != nil
        let hadFeedback = hotKeyState.shortcutFeedback != nil || hotKeyState.optionalFeedbackMessage != nil
        removeShortcutMonitor()
        (window as? DismissibleWindow)?.suppressDismissKeyEquivalents = false
        hotKeyState.liveRecordingModifiers = []
        if clearFeedback {
            hotKeyState.shortcutFeedback = nil
            hotKeyState.optionalFeedbackAction = nil
            hotKeyState.optionalFeedbackMessage = nil
        }
        if wasRecording {
            hotKeyState.recordingAction = nil
            onEndShortcutRecording()
        }
        if wasRecording || (clearFeedback && hadFeedback) {
            scheduleWindowHeightSync()
        }
    }

    func clearOptionalShortcut(for action: CCXHotKeyAction) {
        guard action != .snip else { return }
        stopRecordingShortcut()
        _ = onChangeHotKey(action, nil)
        hotKeyState.optionalBindings.removeValue(forKey: action)
        hotKeyState.unregisteredOptionalActions.remove(action)
        hotKeyState.optionalFeedbackAction = nil
        hotKeyState.optionalFeedbackMessage = nil
        scheduleWindowHeightSync()
    }

    func resetSnipShortcut() {
        stopRecordingShortcut()
        if let conflict = onResetSnipHotKey() {
            hotKeyState.shortcutFeedback = conflict.localizedDescription
            scheduleWindowHeightSync()
            NSSound.beep()
        } else {
            hotKeyState.snipCombo = .defaultSnip
            hotKeyState.isSnipRegistered = true
            hotKeyState.shortcutFeedback = nil
            scheduleWindowHeightSync()
        }
    }

    private func installShortcutMonitor() {
        removeShortcutMonitor()
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            let eventType = event.type
            let eventWindowNumber = event.windowNumber
            let keyCode = event.keyCode
            let modifierFlags = event.modifierFlags
            let isARepeat = eventType == .keyDown ? event.isARepeat : false

            let consumed = MainActor.assumeIsolated {
                guard let self,
                      self.hotKeyState.recordingAction != nil,
                      let window = self.window,
                      window.isVisible,
                      window.isKeyWindow
                else {
                    return false
                }
                if eventWindowNumber != 0 && eventWindowNumber != window.windowNumber {
                    return false
                }
                return self.handleShortcutEvent(
                    type: eventType,
                    keyCode: keyCode,
                    modifierFlags: modifierFlags,
                    isARepeat: isARepeat
                )
            }
            return consumed ? nil : event
        }
        let boxedMonitor = monitor.map(UncheckedSendableBox.init)
        lifecycleState.withLock { $0.shortcutMonitor = boxedMonitor }
    }

    private func removeShortcutMonitor() {
        let monitor = lifecycleState.withLock { state -> UncheckedSendableBox<Any>? in
            let current = state.shortcutMonitor
            state.shortcutMonitor = nil
            return current
        }
        if let monitor {
            NSEvent.removeMonitor(monitor.value)
        }
    }

    private func handleShortcutEvent(
        type: NSEvent.EventType,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        isARepeat: Bool
    ) -> Bool {
        guard let targetAction = hotKeyState.recordingAction else { return false }
        let cleanFlags = modifierFlags.intersection([.control, .option, .shift, .command])

        if type == .flagsChanged {
            hotKeyState.liveRecordingModifiers = cleanFlags
            return false
        }

        guard type == .keyDown else { return false }
        if isARepeat { return true }

        // Pure Esc (53) or pure Delete/ForwardDelete (51 / 117) cancels or clears.
        if cleanFlags.isEmpty && (keyCode == 53 || keyCode == 51 || keyCode == 117) {
            if targetAction != .snip && (keyCode == 51 || keyCode == 117) && hotKeyState.optionalBindings[targetAction] != nil {
                clearOptionalShortcut(for: targetAction)
                return true
            }
            stopRecordingShortcut()
            return true
        }

        let candidate = HotKeyCombo(keyCode: UInt32(keyCode), modifierFlags: cleanFlags)
        if candidate.isModifierOnlyKey {
            return true
        }

        if targetAction == .snip {
            if candidate == hotKeyState.snipCombo && hotKeyState.isSnipRegistered {
                stopRecordingShortcut()
                return true
            }
        } else if hotKeyState.optionalBindings[targetAction] == candidate,
                  !hotKeyState.unregisteredOptionalActions.contains(targetAction)
        {
            stopRecordingShortcut()
            return true
        }

        if let conflict = onChangeHotKey(targetAction, candidate) {
            if targetAction == .snip {
                hotKeyState.shortcutFeedback = conflict.localizedDescription
            } else {
                hotKeyState.optionalFeedbackAction = targetAction
                hotKeyState.optionalFeedbackMessage = conflict.localizedDescription
            }
            scheduleWindowHeightSync()
            NSSound.beep()
            return true
        }

        if targetAction == .snip {
            hotKeyState.snipCombo = candidate
            hotKeyState.isSnipRegistered = true
            hotKeyState.shortcutFeedback = nil
        } else {
            hotKeyState.optionalBindings[targetAction] = candidate
            hotKeyState.unregisteredOptionalActions.remove(targetAction)
            hotKeyState.optionalFeedbackAction = nil
            hotKeyState.optionalFeedbackMessage = nil
        }
        stopRecordingShortcut()
        return true
    }
}

// MARK: - Shortcut Rows & Disclosure Section

struct SnipShortcutRow: View {
    let combo: HotKeyCombo
    let isRegistered: Bool
    let isRecording: Bool
    let liveModifiers: NSEvent.ModifierFlags
    let feedback: String?
    let onStartRecording: () -> Void
    let onCancelRecording: () -> Void
    let onReset: () -> Void
    let onRetry: () -> Void

    @State private var isHoveringKeycaps = false
    @State private var isHoveringReset = false
    @State private var isHoveringCancel = false

    private var iconPalette: CCXBadgePalette {
        if feedback != nil || (!isRecording && !isRegistered) {
            return .orange
        }
        return .blue
    }

    var body: some View {
        let recordingLabel = SettingsCopy.liveRecordingLabel(for: liveModifiers)
        VStack(alignment: .leading, spacing: 5) {
            SettingsRow(
                symbol: "viewfinder",
                palette: iconPalette,
                title: SettingsCopy.snipShortcutTitle
            ) {
                if isRecording {
                    HStack(spacing: 5) {
                        Text(recordingLabel)
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                            .padding(.horizontal, 9)
                            .frame(minHeight: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                    .fill(Color.accentColor.opacity(0.12))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                    .strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1.25)
                            )
                            .fixedSize()
                            .accessibilityLabel(CCXL10n.text(
                                "Recording new shortcut: \(recordingLabel). Press keys or Escape to cancel.",
                                zh: "正在录制新快捷键：\(recordingLabel)，按下按键或按 Esc 取消"
                            ))

                        Button(action: onCancelRecording) {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(isHoveringCancel ? Color.primary : Color.secondary)
                                .frame(width: 22, height: 22)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isHoveringCancel ? Color.primary.opacity(0.10) : Color.primary.opacity(0.05))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(isHoveringCancel ? 0.18 : 0.10), lineWidth: 0.75)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(CCXL10n.text("Cancel recording (Esc)", zh: "取消录制 (Esc)"))
                        .accessibilityLabel(CCXL10n.text("Cancel shortcut recording", zh: "取消录制快捷键"))
                        .onHover { isHoveringCancel = $0 }
                    }
                } else {
                    HStack(spacing: 5) {
                        if combo != .defaultSnip {
                            Button(action: onReset) {
                                Image(systemName: "arrow.counterclockwise")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(isHoveringReset ? Color.primary : Color.secondary)
                                    .frame(width: 22, height: 22)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(isHoveringReset ? Color.primary.opacity(0.10) : Color.primary.opacity(0.05))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(isHoveringReset ? 0.18 : 0.10), lineWidth: 0.75)
                                    )
                                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help(CCXL10n.text(
                                "Reset to default (\(HotKeyCombo.defaultSnip.displayString))",
                                zh: "恢复默认快捷键 (\(HotKeyCombo.defaultSnip.displayString))"
                            ))
                            .accessibilityLabel(CCXL10n.text("Reset shortcut to default", zh: "恢复默认快捷键"))
                            .onHover { isHoveringReset = $0 }
                        }

                        Button(action: onStartRecording) {
                            KeycapComboView(combo: combo)
                                .padding(2)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(isHoveringKeycaps ? Color.accentColor.opacity(0.08) : Color.clear)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(
                                            isHoveringKeycaps ? Color.accentColor.opacity(0.50) : Color.clear,
                                            lineWidth: 1
                                        )
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(CCXL10n.text("Click to customize shortcut", zh: "点击自定义快捷键"))
                        .accessibilityLabel(CCXL10n.text(
                            "Snip shortcut \(combo.displayString). Click to customize.",
                            zh: "截屏快捷键 \(combo.displayString)，点击自定义"
                        ))
                        .onHover { isHoveringKeycaps = $0 }
                    }
                }
            }

            if let feedback {
                Text(feedback)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 43)
                    .padding(.trailing, 10)
                    .padding(.bottom, 7)
            } else if isRecording {
                Text(SettingsCopy.snipRecordingHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 43)
                    .padding(.trailing, 10)
                    .padding(.bottom, 7)
            } else if !isRegistered {
                HStack(spacing: 6) {
                    Text(SettingsCopy.shortcutInUseHint(for: combo))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(SettingsCopy.retryButton, action: onRetry)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .fixedSize()
                }
                .padding(.leading, 43)
                .padding(.trailing, 10)
                .padding(.bottom, 7)
            }
        }
    }
}

struct MoreShortcutsDisclosureSection: View {
    @ObservedObject var hotKeyState: SettingsHotKeyState
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    let onStartRecording: @MainActor (CCXHotKeyAction) -> Void
    let onCancelRecording: @MainActor () -> Void
    let onClear: @MainActor (CCXHotKeyAction) -> Void
    let onRetry: @MainActor (CCXHotKeyAction) -> Void
    let onChangeDelayedSnipDuration: @MainActor (DelayedSnipDuration) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var activeCount: Int {
        CCXHotKeyAction.optionalActions.reduce(into: 0) { count, action in
            if hotKeyState.optionalBindings[action] != nil {
                count += 1
            }
        }
    }

    private var hasConflict: Bool {
        !hotKeyState.unregisteredOptionalActions.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsDisclosureHeader(
                symbol: "command",
                palette: hasConflict ? .orange : .indigo,
                title: SettingsCopy.moreShortcutsTitle,
                subtitle: SettingsCopy.moreShortcutsSubtitle,
                isExpanded: isExpanded,
                accessibilityLabel: SettingsCopy.moreShortcutsTitle,
                onToggle: onToggleExpand
            ) {
                if hasConflict {
                    SettingsDisclosureBadge(
                        text: SettingsCopy.conflictBadge,
                        palette: .orange
                    )
                } else if activeCount > 0 {
                    SettingsDisclosureBadge(
                        text: "\(activeCount)",
                        palette: .indigo
                    )
                }
            }

            if isExpanded {
                VStack(spacing: 0) {
                    Divider().padding(.horizontal, 10)
                    ForEach(CCXHotKeyAction.optionalActions, id: \.self) { action in
                        if action != CCXHotKeyAction.optionalActions.first {
                            Divider().padding(.leading, 43)
                        }
                        OptionalShortcutRow(
                            action: action,
                            combo: hotKeyState.optionalBindings[action],
                            isRegistered: !hotKeyState.unregisteredOptionalActions.contains(action),
                            isRecording: hotKeyState.recordingAction == action,
                            liveModifiers: hotKeyState.liveRecordingModifiers,
                            feedback: hotKeyState.optionalFeedbackAction == action ? hotKeyState.optionalFeedbackMessage : nil,
                            delayedSnipDuration: action == .delayedSnip ? hotKeyState.delayedSnipDuration : nil,
                            onStartRecording: { onStartRecording(action) },
                            onCancelRecording: onCancelRecording,
                            onClear: { onClear(action) },
                            onRetry: { onRetry(action) },
                            onChangeDelayedSnipDuration: action == .delayedSnip ? onChangeDelayedSnipDuration : nil
                        )
                    }
                }
                .padding(.bottom, 4)
                .background(colorScheme == .dark ? Color.white.opacity(0.028) : Color.black.opacity(0.018))
                .transition(.identity)
            }
        }
    }
}

private struct OptionalShortcutRow: View {
    let action: CCXHotKeyAction
    let combo: HotKeyCombo?
    let isRegistered: Bool
    let isRecording: Bool
    let liveModifiers: NSEvent.ModifierFlags
    let feedback: String?
    var delayedSnipDuration: DelayedSnipDuration? = nil
    let onStartRecording: @MainActor () -> Void
    let onCancelRecording: @MainActor () -> Void
    let onClear: @MainActor () -> Void
    let onRetry: @MainActor () -> Void
    var onChangeDelayedSnipDuration: (@MainActor (DelayedSnipDuration) -> Void)? = nil

    @State private var isHoveringPill = false
    @State private var isHoveringClear = false
    @State private var isHoveringCancel = false

    var body: some View {
        let recordingLabel = SettingsCopy.liveRecordingLabel(for: liveModifiers)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(action.displayName)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .layoutPriority(1)

                Spacer(minLength: 8)

                if isRecording {
                    HStack(spacing: 4) {
                        Text(recordingLabel)
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .frame(minHeight: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.accentColor.opacity(0.12))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1.2)
                            )
                            .fixedSize()
                            .accessibilityLabel(CCXL10n.text(
                                "Recording shortcut for \(action.displayName): \(recordingLabel). Press keys, Escape to cancel, or Delete to clear.",
                                zh: "正在录制「\(action.displayName)」快捷键：\(recordingLabel)，按下按键、按 Esc 取消或按 Delete 清除"
                            ))

                        Button(action: onCancelRecording) {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(isHoveringCancel ? Color.primary : Color.secondary)
                                .frame(width: 20, height: 20)
                                .background(
                                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                        .fill(isHoveringCancel ? Color.primary.opacity(0.10) : Color.primary.opacity(0.05))
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .onHover { isHoveringCancel = $0 }
                        .help(CCXL10n.text("Cancel recording (Esc)", zh: "取消录制 (Esc)"))
                        .accessibilityLabel(CCXL10n.text(
                            "Cancel shortcut recording for \(action.displayName)",
                            zh: "取消录制「\(action.displayName)」快捷键"
                        ))
                    }
                } else if let combo {
                    HStack(spacing: 4) {
                        Button(action: onClear) {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(isHoveringClear ? Color.primary : Color.secondary)
                                .frame(width: 20, height: 20)
                                .background(
                                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                        .fill(isHoveringClear ? Color.primary.opacity(0.10) : Color.primary.opacity(0.05))
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .onHover { isHoveringClear = $0 }
                        .help(CCXL10n.text("Clear shortcut", zh: "清除快捷键"))
                        .accessibilityLabel(CCXL10n.text("Clear shortcut for \(action.displayName)", zh: "清除「\(action.displayName)」快捷键"))

                        Button(action: onStartRecording) {
                            KeycapComboView(combo: combo)
                                .padding(1.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                        .fill(isHoveringPill ? Color.accentColor.opacity(0.08) : Color.clear)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                        .strokeBorder(
                                            isHoveringPill
                                                ? Color.accentColor.opacity(0.50)
                                                : (!isRegistered ? Color.orange.opacity(0.65) : Color.clear),
                                            lineWidth: 1
                                        )
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .onHover { isHoveringPill = $0 }
                        .help(CCXL10n.text("Click to customize shortcut", zh: "点击自定义快捷键"))
                        .accessibilityLabel(CCXL10n.text(
                            "\(action.displayName) shortcut \(combo.displayString). Click to customize.",
                            zh: "「\(action.displayName)」快捷键 \(combo.displayString)，点击自定义"
                        ))
                    }
                } else {
                    Button(action: onStartRecording) {
                        Text(SettingsCopy.notSetPill)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isHoveringPill ? Color.primary : Color.secondary)
                            .padding(.horizontal, 8)
                            .frame(minHeight: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isHoveringPill ? Color.primary.opacity(0.09) : Color.primary.opacity(0.045))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(isHoveringPill ? 0.20 : 0.10), lineWidth: 0.75)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .onHover { isHoveringPill = $0 }
                    .help(CCXL10n.text("Click to assign shortcut", zh: "点击设置快捷键"))
                    .accessibilityLabel(CCXL10n.text(
                        "\(action.displayName) shortcut not set. Click to assign.",
                        zh: "「\(action.displayName)」未设置快捷键，点击设置"
                    ))
                }
            }
            .padding(.leading, 43)
            .padding(.trailing, 10)
            .padding(.top, 5.5)
            .padding(.bottom, action == .delayedSnip ? 2 : 5.5)

            if let feedback {
                Text(feedback)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 43)
                    .padding(.trailing, 10)
                    .padding(.bottom, 5)
            } else if isRecording {
                Text(SettingsCopy.optionalRecordingHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 43)
                    .padding(.trailing, 10)
                    .padding(.bottom, 5)
            } else if let combo, !isRegistered {
                HStack(spacing: 6) {
                    Text(SettingsCopy.shortcutInUseHint(for: combo))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(SettingsCopy.retryButton, action: onRetry)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .fixedSize()
                }
                .padding(.leading, 43)
                .padding(.trailing, 10)
                .padding(.bottom, 5)
            }

            if action == .delayedSnip,
               let delayedSnipDuration,
               let onChangeDelayedSnipDuration
            {
                HStack(spacing: 8) {
                    Text(SettingsCopy.delayedSnipCountdownLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)

                    Spacer(minLength: 8)

                    Picker("", selection: Binding(
                        get: { delayedSnipDuration },
                        set: { newValue in
                            Task { @MainActor in onChangeDelayedSnipDuration(newValue) }
                        }
                    )) {
                        ForEach(DelayedSnipDuration.allCases, id: \.self) { option in
                            Text(option.localizedShortLabel).tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.mini)
                    .fixedSize()
                    .accessibilityLabel(SettingsCopy.delayedSnipCountdownLabel)
                    .help(SettingsCopy.delayedSnipCountdownTooltip)
                }
                .padding(.leading, 43)
                .padding(.trailing, 10)
                .padding(.bottom, 6)
            }
        }
    }
}
