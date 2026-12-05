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
            } else {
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
        .padding(.top, 14)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
        .frame(width: MenuBarPopoverCopy.popoverWidth)
        .fixedSize(horizontal: false, vertical: true)
        .ccxPopoverSurface(cornerRadius: Self.cornerRadius)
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
