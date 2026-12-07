import AppKit
import CCXCore
import SwiftUI

// MARK: - Floating Pins

struct FloatingPinsSection: View {
    let pinCount: Int
    let arePinsHidden: Bool
    let hasClickThroughPins: Bool
    let canReopenClosedPin: Bool
    let onToggleAllPins: () -> Void
    let onUnlockClickThrough: () -> Void
    let onCloseAllPins: () -> Void
    let onReopenClosedPin: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .center, spacing: 6) {
            Divider().opacity(0.45)

            let badgePalette: CCXBadgePalette = pinCount == 0
                ? .teal
                : (arePinsHidden ? .orange : .indigo)
            let statusText = MenuBarPopoverCopy.floatingPinsStatusBadge(
                pinCount: pinCount,
                arePinsHidden: arePinsHidden
            )

            HStack(spacing: 6) {
                Text(MenuBarPopoverCopy.floatingPinsHeader)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.74))
                    .tracking(0.6)

                Text(statusText)
                    .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                    .foregroundStyle(badgePalette.labelColor(for: colorScheme))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badgePalette.accentColor.opacity(0.14), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(badgePalette.accentColor.opacity(0.24), lineWidth: 0.75)
                    )
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(CCXL10n.text(
                "Floating pins, \(statusText)",
                zh: "悬浮贴图，\(statusText)"
            ))

            VStack(spacing: 6) {
                if pinCount > 0 {
                    HStack(spacing: 8) {
                        PinControlPill(
                            title: arePinsHidden ? MenuBarPopoverCopy.showAllPins : MenuBarPopoverCopy.hideAllPins,
                            symbol: arePinsHidden ? "eye" : "eye.slash",
                            tint: CCXBadgePalette.indigo.labelColor(for: colorScheme),
                            isActive: arePinsHidden,
                            action: onToggleAllPins
                        )

                        PinControlPill(
                            title: MenuBarPopoverCopy.closeAllPins,
                            symbol: "xmark.circle",
                            tint: CCXBadgePalette.red.labelColor(for: colorScheme),
                            isDestructive: true,
                            action: onCloseAllPins
                        )
                    }

                    if hasClickThroughPins {
                        PinControlPill(
                            title: MenuBarPopoverCopy.unlockClickThrough,
                            symbol: "cursorarrow.click",
                            tint: CCXBadgePalette.teal.labelColor(for: colorScheme),
                            isActive: true,
                            action: onUnlockClickThrough
                        )
                    }
                }

                if canReopenClosedPin {
                    PinControlPill(
                        title: MenuBarPopoverCopy.reopenClosedPin,
                        symbol: "arrow.uturn.backward.circle",
                        tint: CCXBadgePalette.teal.labelColor(for: colorScheme),
                        action: onReopenClosedPin
                    )
                    .help(CCXL10n.text("Reopen closed pin (⇧⌘T)", zh: "恢复刚关闭的贴图 (⇧⌘T)"))
                }
            }
        }
    }
}

struct PinControlPill: View {
    let title: String
    let symbol: String
    let tint: Color
    var isActive = false
    var isDestructive = false
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(iconColor)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(labelColor)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(backgroundColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovering)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }

    private var iconColor: Color {
        if isDestructive {
            let red = CCXBadgePalette.red.labelColor(for: colorScheme)
            return isHovering ? red : red.opacity(0.86)
        }
        return tint
    }

    private var labelColor: Color {
        if isHovering && isDestructive { return CCXBadgePalette.red.labelColor(for: colorScheme) }
        if isActive { return tint }
        return .primary
    }

    private var backgroundColor: Color {
        if isHovering && isDestructive { return CCXBadgePalette.red.accentColor.opacity(0.12) }
        if isActive { return tint.opacity(isHovering ? 0.22 : 0.14) }
        return isHovering ? tint.opacity(0.10) : Color.primary.opacity(0.05)
    }

    private var borderColor: Color {
        if isHovering && isDestructive { return CCXBadgePalette.red.accentColor.opacity(0.36) }
        if isActive { return tint.opacity(0.38) }
        return isHovering ? tint.opacity(0.28) : Color.primary.opacity(0.10)
    }
}

// MARK: - In-App Update Banner

struct PopoverUpdateBannerSlot: View {
    @ObservedObject var updateManager: AppUpdateManager

    var body: some View {
        if updateManager.shouldShowPopoverBanner {
            UpdateAvailableBanner(updateManager: updateManager)
        }
    }
}

struct PopoverUtilityFooterSlot: View {
    let permissions: CCXPermissionStatus
    @ObservedObject var updateManager: AppUpdateManager
    let onOpenPermissions: () -> Void
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    var body: some View {
        let isReady: Bool = {
            if case .readyToInstall = updateManager.state { return true }
            return false
        }()
        UtilityFooterSection(
            permissions: permissions,
            hasUpdateBadge: updateManager.availableRelease != nil && !updateManager.shouldShowPopoverBanner,
            isUpdateReady: isReady,
            onOpenPermissions: onOpenPermissions,
            onOpenSettings: onOpenSettings,
            onQuit: onQuit
        )
    }
}

private struct UpdateAvailableBanner: View {
    @ObservedObject var updateManager: AppUpdateManager
    @Environment(\.colorScheme) private var colorScheme

    private var palette: CCXBadgePalette {
        switch updateManager.state {
        case .available, .readyToInstall:
            return .green
        case .failed:
            return .orange
        case .downloading, .verifying, .installing:
            return .blue
        case .idle, .checking, .upToDate:
            return .green
        }
    }

    var body: some View {
        let tint = palette.accentColor
        let greenLabel = CCXBadgePalette.green.labelColor(for: colorScheme)
        let blueLabel = CCXBadgePalette.blue.labelColor(for: colorScheme)
        let orangeLabel = CCXBadgePalette.orange.labelColor(for: colorScheme)

        Group {
            switch updateManager.state {
            case .available(let release):
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(greenLabel)

                    Text(MenuBarPopoverCopy.updateAvailableTitle(version: release.version.description))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Button {
                        updateManager.installAvailableUpdate()
                    } label: {
                        Text(MenuBarPopoverCopy.updateButton)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(CCXBadgePalette.green.accentColor, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(CCXL10n.text("Download, verify, and install update", zh: "下载、校验并安装更新"))

                    Button {
                        updateManager.dismissPopoverBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(CCXL10n.text("Dismiss update notice", zh: "关闭更新提示"))
                    .accessibilityLabel(CCXL10n.text("Dismiss update notice", zh: "关闭更新提示"))
                }

            case .downloading(_, let progress):
                let pct = Int((progress * 100).rounded())
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(blueLabel)

                    Text(MenuBarPopoverCopy.downloadingTitle(percent: pct))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .frame(width: 64)

                    Button {
                        updateManager.cancelDownload()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(CCXL10n.text("Cancel download", zh: "取消下载"))
                    .accessibilityLabel(CCXL10n.text("Cancel download", zh: "取消下载"))
                }

            case .verifying:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(CCXL10n.text("Verifying…", zh: "校验中…"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                }

            case .readyToInstall(let release):
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(greenLabel)

                    Text(MenuBarPopoverCopy.updateReadyTitle(version: release.version.description))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Button {
                        updateManager.installAvailableUpdate()
                    } label: {
                        Text(MenuBarPopoverCopy.restartButton)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(CCXBadgePalette.green.accentColor, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(
                        updateManager.automaticallyChecksForUpdates && updateManager.automaticallyInstallsUpdates
                            ? CCXL10n.text("Restart now to update (or installs automatically when idle)", zh: "立即重启完成更新（或空闲时自动安装）")
                            : CCXL10n.text("Restart now to finish updating", zh: "立即重启完成更新")
                    )

                    Button {
                        updateManager.dismissPopoverBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(CCXL10n.text("Dismiss update notice", zh: "关闭更新提示"))
                    .accessibilityLabel(CCXL10n.text("Dismiss update notice", zh: "关闭更新提示"))
                }

            case .installing:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(CCXL10n.text("Installing…", zh: "安装中…"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                }

            case .failed(let message, let release):
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(orangeLabel)

                        Text(MenuBarPopoverCopy.updateFailedTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Button {
                            updateManager.installAvailableUpdate()
                        } label: {
                            Text(MenuBarPopoverCopy.retryButton)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(CCXBadgePalette.orange.accentColor, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize()

                        Button {
                            NSWorkspace.shared.open(release?.releaseURL ?? AppUpdateURLPolicy.releasesPageURL)
                        } label: {
                            Text("GitHub")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(blueLabel)
                        }
                        .buttonStyle(.plain)
                        .pointerStyle(.link)
                        .fixedSize()

                        Button {
                            updateManager.dismissPopoverBanner()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(CCXL10n.text("Dismiss update error", zh: "关闭更新错误提示"))
                        .accessibilityLabel(CCXL10n.text("Dismiss update error", zh: "关闭更新错误提示"))
                    }

                    Text(message)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: false, vertical: true)
                }

            case .idle, .checking, .upToDate:
                EmptyView()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(tint.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tint.opacity(0.28), lineWidth: 1)
        )
    }
}

// MARK: - Utility Dock

private struct UtilityFooterSection: View {
    let permissions: CCXPermissionStatus
    var hasUpdateBadge = false
    var isUpdateReady = false
    let onOpenPermissions: () -> Void
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 8) {
            Divider().opacity(0.45)

            let allGranted = permissions.screenRecording && permissions.accessibility
            HStack(spacing: 6) {
                UtilityDockButton(
                    title: allGranted ? MenuBarPopoverCopy.readyDockTitle : MenuBarPopoverCopy.guideDockTitle,
                    symbol: allGranted ? "checkmark.shield.fill" : "exclamationmark.triangle.fill",
                    symbolTint: allGranted
                        ? CCXBadgePalette.green.labelColor(for: colorScheme)
                        : CCXBadgePalette.orange.labelColor(for: colorScheme),
                    needsAttention: !allGranted,
                    tooltip: allGranted
                        ? CCXL10n.text("All permissions granted — click to open Guide", zh: "权限已就绪，点击打开使用指南")
                        : CCXL10n.text("Setup needed — click to open Permissions & Guide", zh: "需要授权，点击打开权限与使用指南"),
                    action: onOpenPermissions
                )

                UtilityDockButton(
                    title: MenuBarPopoverCopy.settingsDockTitle,
                    symbol: "gearshape.fill",
                    symbolTint: CCXBadgePalette.blue.labelColor(for: colorScheme),
                    showBadgeDot: hasUpdateBadge,
                    tooltip: hasUpdateBadge
                        ? (isUpdateReady
                            ? CCXL10n.text("Settings (⌘,) — Update ready", zh: "设置 (⌘,) · 新版本已就绪")
                            : CCXL10n.text("Settings (⌘,) — Update available", zh: "设置 (⌘,) · 有新版本可用"))
                        : CCXL10n.text("Settings (⌘,)", zh: "设置 (⌘,)"),
                    action: onOpenSettings
                )

                UtilityDockButton(
                    title: MenuBarPopoverCopy.quitDockTitle,
                    symbol: "power",
                    symbolTint: CCXBadgePalette.red.labelColor(for: colorScheme).opacity(0.90),
                    isDestructive: true,
                    tooltip: CCXL10n.text("Quit CCX (⌘Q)", zh: "退出 CCX (⌘Q)"),
                    action: onQuit
                )
            }
        }
    }
}

private struct UtilityDockButton: View {
    let title: String
    let symbol: String
    var symbolTint: Color? = nil
    var needsAttention = false
    var showBadgeDot = false
    var isDestructive = false
    let tooltip: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(resolvedSymbolColor)
                    .overlay(alignment: .topTrailing) {
                        if showBadgeDot {
                            Circle()
                                .fill(CCXBadgePalette.green.labelColor(for: colorScheme))
                                .frame(width: 6, height: 6)
                                .offset(x: 4, y: -2)
                        }
                    }

                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(resolvedLabelColor)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(hoverBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(hoverBorder, lineWidth: 1)
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovering)
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .accessibilityLabel(tooltip)
        .onHover { isHovering = $0 }
    }

    private var resolvedSymbolColor: Color {
        if isDestructive && isHovering { return CCXBadgePalette.red.labelColor(for: colorScheme) }
        if let symbolTint { return symbolTint }
        return isHovering ? .primary : .secondary
    }

    private var resolvedLabelColor: Color {
        if isDestructive && isHovering { return CCXBadgePalette.red.labelColor(for: colorScheme) }
        if needsAttention { return CCXBadgePalette.orange.labelColor(for: colorScheme) }
        return isHovering ? .primary : Color.primary.opacity(0.76)
    }

    private var hoverBackground: Color {
        if isDestructive && isHovering { return CCXBadgePalette.red.accentColor.opacity(0.12) }
        if needsAttention { return CCXBadgePalette.orange.accentColor.opacity(isHovering ? 0.18 : 0.10) }
        return (symbolTint ?? Color.primary).opacity(isHovering ? 0.12 : 0)
    }

    private var hoverBorder: Color {
        if isDestructive && isHovering { return CCXBadgePalette.red.accentColor.opacity(0.32) }
        if needsAttention { return CCXBadgePalette.orange.accentColor.opacity(isHovering ? 0.40 : 0.24) }
        return (symbolTint ?? Color.primary).opacity(isHovering ? 0.30 : 0)
    }
}
