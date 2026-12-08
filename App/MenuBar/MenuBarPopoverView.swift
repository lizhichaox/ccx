import CCXCore
import SwiftUI

/// Refined Liquid Glass menu bar popover replacing the legacy `NSMenu`.
struct MenuBarPopoverView: View {
    static let cornerRadius: CGFloat = 16

    @ObservedObject var model: MenuBarPanelModel
    let updateManager: AppUpdateManager
    let actions: MenuBarPopoverActions

    var body: some View {
        VStack(alignment: .center, spacing: 12) {
            CCXBrandIcon(size: 38)

            if let recordingStatus = model.recordingStatus {
                ActiveRecordingBanner(
                    status: recordingStatus,
                    onTogglePause: actions.onTogglePauseRecording,
                    onStop: actions.onStopRecording,
                    onDiscard: actions.onDiscardRecording
                )
            } else if let remaining = model.delayedSnipRemainingSeconds {
                DelayedSnipBanner(
                    remainingSeconds: remaining,
                    onSnipNow: actions.onSnipNowFromCountdown,
                    onCancel: actions.onCancelDelayedSnip
                )
            } else {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        QuickActionTile(
                            title: MenuBarPopoverCopy.snipTitle,
                            badge: model.isSnipHotKeyRegistered
                                ? model.snipShortcut
                                : MenuBarPopoverCopy.snipConflictBadge,
                            isBadgeDimmed: false,
                            symbol: "viewfinder",
                            palette: model.isSnipHotKeyRegistered ? .blue : .orange,
                            tooltip: model.isSnipHotKeyRegistered
                                ? CCXL10n.text("Capture screen (\(model.snipShortcut))", zh: "截屏 (\(model.snipShortcut))")
                                : CCXL10n.text(
                                    "Shortcut \(model.snipShortcut) is in use by another app — check Settings",
                                    zh: "快捷键 \(model.snipShortcut) 已被其他应用占用，请在设置中修改"
                                ),
                            accessoryMenuTitle: MenuBarPopoverCopy.delayedSnipTitle,
                            accessoryMenuItems: DelayedSnipDuration.allCases.map { duration in
                                (
                                    title: duration.localizedDurationTitle,
                                    action: { actions.onDelayedSnip(duration) }
                                )
                            },
                            action: actions.onSnip
                        )
                        QuickActionTile(
                            title: MenuBarPopoverCopy.pinTitle,
                            badge: model.pinBadge,
                            isBadgeDimmed: model.isPinBadgeDimmed,
                            symbol: "pin.fill",
                            palette: .indigo,
                            tooltip: CCXL10n.text("Pin from clipboard (⌘V)", zh: "从剪贴板贴图 (⌘V)"),
                            accessorySymbol: "xmark.circle.fill",
                            accessoryTooltip: CCXL10n.text("Clear clipboard", zh: "清空剪贴板"),
                            accessoryPalette: .red,
                            onAccessory: model.hasClipboardContent ? actions.onClearClipboard : nil,
                            action: actions.onPastePin
                        )
                        QuickActionTile(
                            title: MenuBarPopoverCopy.recordTitle,
                            badge: MenuBarPopoverCopy.recordBadge,
                            symbol: "record.circle.fill",
                            palette: .red,
                            tooltip: CCXL10n.text("Record screen (MP4, MOV, or GIF)", zh: "录屏 (MP4、MOV 或 GIF)"),
                            accessorySymbol: "folder.fill",
                            accessoryTooltip: CCXL10n.text("Open Recordings Folder", zh: "打开录屏目录"),
                            accessoryPalette: .orange,
                            onAccessory: actions.onOpenRecordingsFolder,
                            action: actions.onRecord
                        )
                    }

                    DelayedSnipQuickBar(
                        defaultDuration: model.delayedSnipDuration,
                        onSelect: actions.onDelayedSnip
                    )
                }
            }

            if !model.recentSnips.isEmpty {
                RecentSnipsSection(
                    entries: model.recentSnips,
                    pinnedHistoryIDs: model.pinnedHistoryIDs,
                    onPinHistory: actions.onPinHistory,
                    onCopyHistory: actions.onCopyHistory,
                    onSaveHistory: actions.onSaveHistory,
                    onOCRHistory: actions.onOCRHistory,
                    onClearHistory: actions.onClearHistory
                )
            }

            if model.pinCount > 0 || model.canReopenClosedPin {
                FloatingPinsSection(
                    pinCount: model.pinCount,
                    arePinsHidden: model.arePinsHidden,
                    hasClickThroughPins: model.hasClickThroughPins,
                    canReopenClosedPin: model.canReopenClosedPin,
                    onToggleAllPins: actions.onToggleAllPins,
                    onUnlockClickThrough: actions.onUnlockClickThrough,
                    onCloseAllPins: actions.onCloseAllPins,
                    onReopenClosedPin: actions.onReopenClosedPin
                )
            }

            PopoverUpdateBannerSlot(updateManager: updateManager)

            PopoverUtilityFooterSlot(
                permissions: model.permissions,
                updateManager: updateManager,
                onOpenPermissions: actions.onOpenPermissions,
                onOpenSettings: actions.onOpenSettings,
                onQuit: actions.onQuit
            )
        }
        .id(model.languageRevision)
        .padding(.top, 14)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
        .frame(width: MenuBarPopoverCopy.popoverWidth)
        .fixedSize(horizontal: false, vertical: true)
        .ccxPopoverSurface(cornerRadius: Self.cornerRadius)
    }
}

// MARK: - Always-Visible Delayed Snip Quick Bar

private struct DelayedSnipQuickBar: View {
    let defaultDuration: DelayedSnipDuration
    let onSelect: (DelayedSnipDuration) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "timer")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(CCXBadgePalette.orange.labelColor(for: colorScheme))

                Text(MenuBarPopoverCopy.delayedSnipTitle)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            HStack(spacing: 4) {
                ForEach(DelayedSnipDuration.allCases, id: \.self) { duration in
                    DelayedSnipQuickPill(
                        duration: duration,
                        isDefault: duration == defaultDuration,
                        action: { onSelect(duration) }
                    )
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.038))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.08), lineWidth: 0.75)
        )
    }
}

private struct DelayedSnipQuickPill: View {
    let duration: DelayedSnipDuration
    let isDefault: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    var body: some View {
        let orange = CCXBadgePalette.orange
        let labelColor: Color = (isDefault || isHovering)
            ? orange.labelColor(for: colorScheme)
            : .secondary
        let fillColor: Color = if isHovering {
            orange.accentColor.opacity(0.22)
        } else if isDefault {
            orange.accentColor.opacity(0.13)
        } else {
            Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.05)
        }
        let borderColor: Color = (isDefault || isHovering)
            ? orange.accentColor.opacity(isHovering ? 0.45 : 0.28)
            : Color.primary.opacity(0.08)

        Button(action: action) {
            Text(duration.localizedShortLabel)
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(labelColor)
                .lineLimit(1)
                .padding(.horizontal, 7.5)
                .padding(.vertical, 3)
                .background(Capsule().fill(fillColor))
                .overlay(Capsule().strokeBorder(borderColor, lineWidth: 0.75))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(duration.localizedMenuTitle)
        .accessibilityLabel(duration.localizedMenuTitle)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Surface

private extension View {
    func ccxPopoverSurface(cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let topWash = LinearGradient(
            colors: [
                CCXBadgePalette.blue.topColor.opacity(0.085),
                CCXBadgePalette.indigo.topColor.opacity(0.035),
                .clear,
            ],
            startPoint: .top,
            endPoint: .center
        )
        return self
            .background(topWash, in: shape)
            .ccxGlassSurface(cornerRadius: cornerRadius, borderColor: Color.primary.opacity(0.12))
    }
}
