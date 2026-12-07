import AppKit
import CCXCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    let permissions: PermissionStatusModel
    @ObservedObject var hotKeyState: SettingsHotKeyState
    let launchAtLoginState: SettingsLaunchAtLoginState
    let resourceState: SettingsResourceState
    let updateManager: AppUpdateManager
    let onStartRecordingShortcut: @MainActor (CCXHotKeyAction) -> Void
    let onCancelRecordingShortcut: @MainActor () -> Void
    let onClearOptionalHotKey: @MainActor (CCXHotKeyAction) -> Void
    let onResetSnipHotKey: @MainActor () -> Void
    let onRetryHotKey: @MainActor (CCXHotKeyAction) -> Void
    let onOpenRecordingsFolder: () -> Void
    let onChooseRecordingsFolder: () -> Void
    let onResetRecordingsFolder: () -> Void
    let onCopyRecordingsFolderPath: () -> Void
    let onCopyVersion: (String) -> Void
    let onToggleSection: @MainActor (SettingsDisclosureSection) -> Void
    let onOpenGuide: () -> Void
    let onClearHistory: () -> Void
    let onChangeHistoryRetention: @MainActor (SnipHistoryRetention) -> Void
    let onToggleConcealClipboard: @MainActor (Bool) -> Void
    let onRelaunch: () -> Void
    let onPermissionReset: @MainActor (Bool) -> Void
    let onContentHeightChange: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let innerContent = VStack(alignment: .center, spacing: 12) {
            SettingsIdentityHeader(onCopyVersion: onCopyVersion)

            VStack(spacing: 10) {
                // Card 1 — Core General & Primary Shortcut
                VStack(spacing: 0) {
                    UpdatesSettingRow(updateManager: updateManager)
                    Divider().padding(.leading, 42)
                    LaunchAtLoginRow(state: launchAtLoginState)
                    Divider().padding(.leading, 42)
                    SnipShortcutRow(
                        combo: hotKeyState.snipCombo,
                        isRegistered: hotKeyState.isSnipRegistered,
                        isRecording: hotKeyState.recordingAction == .snip,
                        liveModifiers: hotKeyState.liveRecordingModifiers,
                        feedback: hotKeyState.shortcutFeedback,
                        onStartRecording: { onStartRecordingShortcut(.snip) },
                        onCancelRecording: onCancelRecordingShortcut,
                        onReset: onResetSnipHotKey,
                        onRetry: { onRetryHotKey(.snip) }
                    )
                }
                .ccxSettingsCard(cornerRadius: 12)

                // Card 2 — Collapsible Accordion Sections
                VStack(spacing: 0) {
                    MoreShortcutsDisclosureSection(
                        hotKeyState: hotKeyState,
                        isExpanded: hotKeyState.expandedSection == .moreShortcuts,
                        onToggleExpand: { onToggleSection(.moreShortcuts) },
                        onStartRecording: onStartRecordingShortcut,
                        onCancelRecording: onCancelRecordingShortcut,
                        onClear: onClearOptionalHotKey,
                        onRetry: onRetryHotKey
                    )
                    Divider().padding(.leading, 42)
                    StorageAndPrivacyDisclosureSection(
                        hotKeyState: hotKeyState,
                        isExpanded: hotKeyState.expandedSection == .storageAndPrivacy,
                        onToggleExpand: { onToggleSection(.storageAndPrivacy) },
                        onChooseFolder: onChooseRecordingsFolder,
                        onOpenFolder: onOpenRecordingsFolder,
                        onResetFolder: onResetRecordingsFolder,
                        onCopyFolderPath: onCopyRecordingsFolderPath,
                        onChangeHistoryRetention: onChangeHistoryRetention,
                        onToggleConcealClipboard: onToggleConcealClipboard
                    )
                    Divider().padding(.leading, 42)
                    PermissionsDisclosureSection(
                        permissions: permissions,
                        openedScreenRecordingSettings: $hotKeyState.openedScreenRecordingSettings,
                        isExpanded: hotKeyState.expandedSection == .permissions,
                        onToggleExpand: { onToggleSection(.permissions) },
                        onRelaunch: onRelaunch,
                        onPermissionReset: onPermissionReset
                    )
                    Divider().padding(.leading, 42)
                    ResourceUsageDisclosureSection(
                        resourceState: resourceState,
                        updateManager: updateManager,
                        isExpanded: hotKeyState.expandedSection == .resourceUsage,
                        onToggleExpand: { onToggleSection(.resourceUsage) }
                    )
                }
                .ccxSettingsCard(cornerRadius: 12)
            }

            HStack(spacing: 8) {
                Button {
                    onOpenGuide()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "book.closed.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(CCXBadgePalette.blue.labelColor(for: colorScheme))
                        Text(SettingsCopy.setupGuideButton)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    onClearHistory()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "trash.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(
                                hotKeyState.hasClearableHistory
                                    ? CCXBadgePalette.red.labelColor(for: colorScheme)
                                    : Color.secondary
                            )
                        Text(SettingsCopy.clearHistoryButton)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!hotKeyState.hasClearableHistory)
            }

            SettingsFooter()
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(.horizontal, 16)
        .padding(.top, 28)
        .padding(.bottom, 16)
        .frame(width: SettingsCopy.windowWidth, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { oldHeight, newHeight in
            if abs(hotKeyState.measuredContentHeight - newHeight) > 0.5 {
                hotKeyState.measuredContentHeight = newHeight
                onContentHeightChange()
            } else if abs(oldHeight - newHeight) > 0.5 {
                onContentHeightChange()
            }
        }

        Group {
            if let maxHeight = hotKeyState.maxContentHeight,
               hotKeyState.measuredContentHeight > maxHeight + 0.5
            {
                ScrollView(.vertical, showsIndicators: true) {
                    innerContent
                }
                .frame(width: SettingsCopy.windowWidth, height: maxHeight, alignment: .top)
            } else {
                innerContent
            }
        }
        .background {
            LinearGradient(
                colors: [
                    CCXBadgePalette.blue.topColor.opacity(0.14),
                    CCXBadgePalette.indigo.topColor.opacity(0.05),
                    Color.clear,
                ],
                startPoint: .top,
                endPoint: .center
            )
            .ignoresSafeArea()
        }
        .onChange(of: hotKeyState.recordingAction) { _, _ in
            onContentHeightChange()
        }
        .onChange(of: hotKeyState.shortcutFeedback) { _, _ in
            onContentHeightChange()
        }
        .onChange(of: hotKeyState.optionalFeedbackMessage) { _, _ in
            onContentHeightChange()
        }
        .onChange(of: hotKeyState.maxContentHeight) { _, _ in
            onContentHeightChange()
        }
    }
}

// MARK: - Shared Section Building Blocks

struct SettingsDisclosureHeader<Trailing: View>: View {
    let symbol: String
    let palette: CCXBadgePalette
    let title: String
    let subtitle: String
    var subtitleColor: Color = .secondary
    let isExpanded: Bool
    var tooltip: String? = nil
    let accessibilityLabel: String
    let onToggle: () -> Void
    @ViewBuilder let trailing: () -> Trailing

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        let button = Button(action: onToggle) {
            HStack(spacing: 9) {
                CCXIconBadge(
                    symbol: symbol,
                    palette: palette,
                    size: 24,
                    cornerRadius: 6.5,
                    symbolSize: 12
                )

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(subtitleColor)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 6) {
                    trailing()

                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isExpanded)
                        .frame(width: 12, height: 12)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(isHovering ? Color.primary.opacity(0.045) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(
            isExpanded
                ? CCXL10n.text("Expanded", zh: "已展开")
                : CCXL10n.text("Collapsed", zh: "已收起")
        )
        .onHover { isHovering = $0 }

        if let tooltip {
            button.help(tooltip)
        } else {
            button
        }
    }
}

struct SettingsDisclosureBadge: View {
    let text: String
    let palette: CCXBadgePalette

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(palette.labelColor(for: colorScheme))
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(palette.accentColor.opacity(0.12), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(palette.accentColor.opacity(0.24), lineWidth: 0.75)
            )
            .fixedSize()
    }
}

struct SettingsRow<Trailing: View>: View {
    let symbol: String
    let palette: CCXBadgePalette
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 9) {
            CCXIconBadge(
                symbol: symbol,
                palette: palette,
                size: 24,
                cornerRadius: 6.5,
                symbolSize: 12
            )

            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .layoutPriority(1)

            Spacer(minLength: 8)

            trailing()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7.5)
    }
}

// MARK: - Header, Footer & General Preference Rows

private struct SettingsIdentityHeader: View {
    let onCopyVersion: (String) -> Void

    var body: some View {
        let versionString = "CCX v\(AppVersion.shortDisplay)"
        VStack(spacing: 4) {
            CCXBrandIcon(size: 44)

            VStack(spacing: 1.5) {
                Text("Control · Command · X")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("v\(AppVersion.shortDisplay)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .help(CCXL10n.text("Right-click to copy version", zh: "右键拷贝版本号"))
                    .accessibilityAction(named: Text(CCXL10n.text("Copy Version", zh: "拷贝版本号"))) {
                        onCopyVersion(versionString)
                    }
                    .contextMenu {
                        Button(CCXL10n.text("Copy Version", zh: "拷贝版本号")) {
                            onCopyVersion(versionString)
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

private struct SettingsFooter: View {
    private static let authorURL = URL(string: "https://lizhichao.com")
    @State private var isHoveringAuthor = false

    var body: some View {
        VStack(spacing: 3) {
            Text(SettingsCopy.footerTagline)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 0) {
                Text("Made By ")
                    .foregroundStyle(.tertiary)

                Button {
                    if let url = Self.authorURL {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Text("LIZHICHAO")
                        .fontWeight(.semibold)
                        .foregroundStyle(isHoveringAuthor ? Color.accentColor : Color.secondary)
                        .underline(isHoveringAuthor)
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .onHover { hovering in
                    isHoveringAuthor = hovering
                }

                Text(" with ❤️.")
                    .foregroundStyle(.tertiary)
            }
            .font(.system(size: 11))
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct LaunchAtLoginRow: View {
    @ObservedObject var state: SettingsLaunchAtLoginState

    private var toggleBinding: Binding<Bool> {
        Binding(
            get: { state.serviceStatus == .enabled },
            set: { enabled in
                state.apply(enabled)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingsRow(symbol: "power", palette: .teal, title: SettingsCopy.launchAtLoginTitle) {
                HStack(spacing: 6) {
                    if state.serviceStatus == .requiresApproval {
                        Button(SettingsCopy.launchAtLoginApprove) {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                    }
                    Toggle("", isOn: toggleBinding)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .accessibilityLabel(SettingsCopy.launchAtLoginTitle)
                }
            }

            if state.serviceStatus == .requiresApproval {
                Text(SettingsCopy.launchAtLoginApprovalHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 43)
                    .padding(.trailing, 10)
                    .padding(.bottom, 7)
            } else if let errorMessage = state.errorMessage {
                Text(errorMessage)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 43)
                    .padding(.trailing, 10)
                    .padding(.bottom, 7)
            }
        }
    }
}

private struct UpdatesSettingRow: View {
    @ObservedObject var updateManager: AppUpdateManager
    @Environment(\.colorScheme) private var colorScheme

    private var iconPalette: CCXBadgePalette {
        switch updateManager.state {
        case .available, .readyToInstall:
            return .green
        case .idle, .checking, .upToDate, .downloading, .verifying, .installing, .failed:
            return .blue
        }
    }

    private var statusSubtitle: String {
        switch updateManager.state {
        case .idle:
            return SettingsCopy.updatesIdleSubtitle(
                autoCheck: updateManager.automaticallyChecksForUpdates,
                autoInstall: updateManager.automaticallyInstallsUpdates
            )
        case .checking:
            return CCXL10n.text("Checking…", zh: "检查中…")
        case .upToDate:
            return CCXL10n.text("Up to date", zh: "已是最新")
        case .available(let release):
            return CCXL10n.text(
                "v\(release.version.description) available",
                zh: "有新版本 v\(release.version.description)"
            )
        case .downloading(_, let progress):
            let pct = Int((progress * 100).rounded())
            return CCXL10n.text("Downloading \(pct)%", zh: "下载中 \(pct)%")
        case .verifying:
            return CCXL10n.text("Verifying…", zh: "校验中…")
        case .readyToInstall(let release):
            return CCXL10n.text(
                "v\(release.version.description) ready",
                zh: "v\(release.version.description) 已就绪"
            )
        case .installing:
            return CCXL10n.text("Installing…", zh: "安装中…")
        case .failed:
            return CCXL10n.text("Update failed", zh: "更新失败")
        }
    }

    private var subtitleColor: Color {
        switch updateManager.state {
        case .available, .readyToInstall:
            return CCXBadgePalette.green.labelColor(for: colorScheme)
        case .failed:
            return CCXBadgePalette.red.labelColor(for: colorScheme)
        case .idle, .checking, .upToDate, .downloading, .verifying, .installing:
            return .secondary
        }
    }

    private var hasStatusSubRow: Bool {
        switch updateManager.state {
        case .available, .readyToInstall, .failed:
            return true
        case .idle, .checking, .upToDate, .downloading, .verifying, .installing:
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 9) {
                CCXIconBadge(
                    symbol: "arrow.down.circle.fill",
                    palette: iconPalette,
                    size: 24,
                    cornerRadius: 6.5,
                    symbolSize: 12
                )

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(SettingsCopy.updatesTitle)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)

                    Text(statusSubtitle)
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(subtitleColor)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                trailingControls
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)

            if updateManager.automaticallyChecksForUpdates {
                HStack(spacing: 6) {
                    Text(SettingsCopy.autoInstallUpdatesTitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 6)

                    Toggle("", isOn: $updateManager.automaticallyInstallsUpdates)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .accessibilityLabel(SettingsCopy.autoInstallUpdatesTitle)
                        .help(SettingsCopy.autoInstallUpdatesTooltip)
                }
                .padding(.leading, 43)
                .padding(.trailing, 10)
                .padding(.bottom, hasStatusSubRow ? 2 : 7)
            }

            switch updateManager.state {
            case .available(let release):
                HStack(spacing: 6) {
                    Button {
                        NSWorkspace.shared.open(release.releaseURL)
                    } label: {
                        Text(CCXL10n.text("Release Notes ↗", zh: "更新日志 ↗"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 43)
                .padding(.trailing, 10)
                .padding(.bottom, 7)

            case .readyToInstall(let release):
                HStack(spacing: 6) {
                    Text(
                        SettingsCopy.updateReadyHint(
                            autoCheck: updateManager.automaticallyChecksForUpdates,
                            autoInstall: updateManager.automaticallyInstallsUpdates
                        )
                    )
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 6)

                    Button {
                        NSWorkspace.shared.open(release.releaseURL)
                    } label: {
                        Text(SettingsCopy.notesLink)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                    .fixedSize()
                }
                .padding(.leading, 43)
                .padding(.trailing, 10)
                .padding(.bottom, 7)

            case .failed(let message, let release):
                VStack(alignment: .leading, spacing: 4) {
                    Text(message)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.red)
                        .lineLimit(1)
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        NSWorkspace.shared.open(release?.releaseURL ?? AppUpdateURLPolicy.releasesPageURL)
                    } label: {
                        Text(CCXL10n.text("Open GitHub ↗", zh: "前往 GitHub ↗"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                }
                .padding(.leading, 43)
                .padding(.trailing, 10)
                .padding(.bottom, 7)

            case .idle, .checking, .upToDate, .downloading, .verifying, .installing:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        switch updateManager.state {
        case .idle, .upToDate:
            HStack(spacing: 6) {
                Button(CCXL10n.text("Check", zh: "检查")) {
                    updateManager.checkForUpdates(userInitiated: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                autoCheckToggle
            }

        case .checking:
            HStack(spacing: 6) {
                Button(CCXL10n.text("Checking…", zh: "检查中…")) {}
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(true)
                    .fixedSize()
                autoCheckToggle
            }

        case .available:
            HStack(spacing: 6) {
                Button(CCXL10n.text("Update", zh: "更新")) {
                    updateManager.installAvailableUpdate()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                autoCheckToggle
            }

        case .readyToInstall:
            HStack(spacing: 6) {
                Button(CCXL10n.text("Restart", zh: "立即更新")) {
                    updateManager.installAvailableUpdate()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                autoCheckToggle
            }

        case .downloading(_, let progress):
            HStack(spacing: 6) {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .frame(width: 66)
                Button(CCXL10n.text("Cancel", zh: "取消")) {
                    updateManager.cancelDownload()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
            }

        case .verifying, .installing:
            ProgressView()
                .controlSize(.small)

        case .failed(_, let release):
            HStack(spacing: 6) {
                Button(SettingsCopy.retryButton) {
                    if release != nil {
                        updateManager.installAvailableUpdate()
                    } else {
                        updateManager.checkForUpdates(userInitiated: true)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                autoCheckToggle
            }
        }
    }

    private var autoCheckToggle: some View {
        Toggle("", isOn: $updateManager.automaticallyChecksForUpdates)
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityLabel(SettingsCopy.autoCheckUpdatesAccessibilityLabel)
            .help(SettingsCopy.autoCheckUpdatesTooltip)
    }
}

// MARK: - Settings Card Surface

private struct CCXSettingsCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let fallbackTint = colorScheme == .dark
            ? Color.white.opacity(0.065)
            : Color.white.opacity(0.82)
        let borderColor = colorScheme == .dark
            ? Color.white.opacity(0.14)
            : Color.black.opacity(0.085)
        let shadowColor = colorScheme == .dark ? Color.black.opacity(0.24) : Color.black.opacity(0.035)
        let shadowRadius: CGFloat = colorScheme == .dark ? 8 : 6

        content
            .ccxGlassSurface(
                cornerRadius: cornerRadius,
                fallbackTint: fallbackTint,
                borderColor: borderColor
            )
            .shadow(color: shadowColor, radius: shadowRadius, x: 0, y: 2)
    }
}

private extension View {
    func ccxSettingsCard(cornerRadius: CGFloat = 12) -> some View {
        modifier(CCXSettingsCardModifier(cornerRadius: cornerRadius))
    }
}
