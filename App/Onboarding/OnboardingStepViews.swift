import CCXCore
import SwiftUI

/// Live localized copy rendered by the Onboarding / Setup Guide views.
/// Referenced directly by both the SwiftUI views and `CCXTests` layout width tests.
enum OnboardingCopy {
    static var welcomeTagline: String {
        CCXL10n.text(
            "Local captures & OCR · No accounts, no telemetry",
            zh: "本地截屏与 OCR · 无需账号，零遥测"
        )
    }

    static var smartSnipTitle: String { CCXL10n.text("Smart Snip", zh: "智能截屏") }
    static var smartSnipDetail: String { CCXL10n.text("Detect, draw & OCR", zh: "识别、标注与 OCR") }
    static var floatingPinsTitle: String { CCXL10n.text("Floating Pins", zh: "悬浮贴图") }
    static var floatingPinsDetail: String { CCXL10n.text("Always on top", zh: "始终置顶显示") }
    static var screenRecordTitle: String { CCXL10n.text("Screen Record", zh: "屏幕录制") }
    static var screenRecordDetail: String { CCXL10n.text("MP4, MOV & GIF", zh: "MP4、MOV 与 GIF") }

    static var permissionsHeader: String { CCXL10n.text("Permissions", zh: "权限设置") }
    static var screenRecordingTitle: String { CCXL10n.text("Screen Recording", zh: "屏幕录制") }
    static var screenRecordingDetail: String { CCXL10n.text("Capture displays & pixels", zh: "用于截屏、取色与录屏") }
    static var accessibilityTitle: String { CCXL10n.text("Accessibility", zh: "辅助功能") }
    static var accessibilityDetail: String { CCXL10n.text("Detect UI elements", zh: "自动识别窗口与界面元素") }
    static var allowButton: String { CCXL10n.text("Allow", zh: "授权") }
    static var grantedBadge: String { CCXL10n.text("Granted", zh: "已授权") }
    static var verifyButton: String { CCXL10n.text("Verify", zh: "验证") }
    static var checkingButton: String { CCXL10n.text("Checking…", zh: "验证中…") }
    static var relaunchButton: String { CCXL10n.text("Relaunch", zh: "重启") }

    static var readyHeader: String { CCXL10n.text("All Set", zh: "准备就绪") }
    static var pasteAsPinTitle: String { CCXL10n.text("Paste as Pin", zh: "粘贴为贴图") }
    static var pasteAsPinPill: String { CCXL10n.text("Menu Bar · Pin", zh: "菜单栏 · 贴图") }
    static var annotateOCRScrollTitle: String { CCXL10n.text("Annotate, OCR & Scroll", zh: "标注、OCR 与长截屏") }
    static let annotateOCRScrollPill = "1–8 · T · L"

    static var backButton: String { CCXL10n.text("Back", zh: "上一步") }
    static var getStartedButton: String { CCXL10n.text("Get Started", zh: "开始使用") }
    static var continueButton: String { CCXL10n.text("Continue", zh: "下一步") }
    static var doneButton: String { CCXL10n.text("Done", zh: "完成") }
    static var trySnipButton: String { CCXL10n.text("Try Snip", zh: "立即截屏") }

    static func hintText(showReset: Bool) -> String {
        showReset
            ? PermissionManager.ScreenRecordingCopy.guideHintStale
            : PermissionManager.ScreenRecordingCopy.guideHintDefault
    }
}

// MARK: - Root Guide Pager

struct OnboardingView: View {
    @ObservedObject var model: PermissionStatusModel
    @ObservedObject var flow: OnboardingFlowState
    let onDone: () -> Void
    let onTrySnip: () -> Void
    let onRelaunch: () -> Void
    let onPermissionReset: @MainActor (Bool) -> Void

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(
                colors: [
                    CCXBadgePalette.blue.topColor.opacity(0.14),
                    CCXBadgePalette.indigo.topColor.opacity(0.06),
                    Color.clear,
                ],
                startPoint: .top,
                endPoint: .center
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                GeometryReader { proxy in
                    let pageWidth = max(proxy.size.width, 1)
                    HStack(spacing: 0) {
                        WelcomeStepView()
                            .padding(.horizontal, 20)
                            .padding(.top, 28)
                            .padding(.bottom, 12)
                            .frame(width: pageWidth, height: proxy.size.height)
                            .disabled(flow.step != .welcome)
                            .accessibilityHidden(flow.step != .welcome)

                        PermissionsStepView(
                            model: model,
                            flow: flow,
                            onRelaunch: onRelaunch,
                            onPermissionReset: onPermissionReset
                        )
                            .padding(.horizontal, 20)
                            .padding(.top, 28)
                            .padding(.bottom, 12)
                            .frame(width: pageWidth, height: proxy.size.height)
                            .disabled(flow.step != .permissions)
                            .accessibilityHidden(flow.step != .permissions)

                        ReadyStepView(flow: flow)
                            .padding(.horizontal, 20)
                            .padding(.top, 28)
                            .padding(.bottom, 12)
                            .frame(width: pageWidth, height: proxy.size.height)
                            .disabled(flow.step != .ready)
                            .accessibilityHidden(flow.step != .ready)
                    }
                    .offset(x: -CGFloat(flow.step.rawValue) * pageWidth + flow.swipeOffset)
                }
                .clipped()

                Divider().opacity(0.6)

                OnboardingFooterBar(
                    model: model,
                    flow: flow,
                    onDone: onDone,
                    onTrySnip: onTrySnip,
                    onRelaunch: onRelaunch
                )
                .padding(.horizontal, 18)
                .frame(height: 48)
            }
            .id(flow.languageRevision)
        }
        .frame(width: OnboardingWindowController.windowSize.width, height: OnboardingWindowController.windowSize.height)
    }
}

// MARK: - Step 1: Overview

private struct WelcomeStepView: View {
    var body: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 0)

            VStack(spacing: 6) {
                CCXBrandIcon(size: 48)

                Text("Control · Command · X")
                    .font(.system(size: 16, weight: .bold))

                Text(OnboardingCopy.welcomeTagline)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .center, spacing: 8) {
                FeatureBentoCard(
                    symbol: "viewfinder",
                    palette: .blue,
                    title: OnboardingCopy.smartSnipTitle,
                    detail: OnboardingCopy.smartSnipDetail
                )
                FeatureBentoCard(
                    symbol: "pin.fill",
                    palette: .indigo,
                    title: OnboardingCopy.floatingPinsTitle,
                    detail: OnboardingCopy.floatingPinsDetail
                )
                FeatureBentoCard(
                    symbol: "record.circle.fill",
                    palette: .red,
                    title: OnboardingCopy.screenRecordTitle,
                    detail: OnboardingCopy.screenRecordDetail
                )
            }
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
    }
}

private struct FeatureBentoCard: View {
    let symbol: String
    let palette: CCXBadgePalette
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .center, spacing: 5) {
            CCXIconBadge(
                symbol: symbol,
                palette: palette,
                size: 28,
                cornerRadius: 8,
                symbolSize: 14
            )

            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .multilineTextAlignment(.center)
                .lineLimit(1)

            Text(detail)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .center)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.accentColor.opacity(0.055))
        )
        .ccxGlassSurface(cornerRadius: 12, borderColor: palette.accentColor.opacity(0.20))
    }
}

// MARK: - Step 2: Permissions

private struct PermissionsStepView: View {
    @ObservedObject var model: PermissionStatusModel
    @ObservedObject var flow: OnboardingFlowState
    let onRelaunch: () -> Void
    let onPermissionReset: @MainActor (Bool) -> Void

    var body: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 0)

            Text(OnboardingCopy.permissionsHeader)
                .font(.system(size: 16, weight: .bold))

            VStack(spacing: 0) {
                PermissionRow(
                    symbol: "rectangle.dashed.badge.record",
                    palette: .blue,
                    title: OnboardingCopy.screenRecordingTitle,
                    detail: OnboardingCopy.screenRecordingDetail,
                    granted: model.status.screenRecording,
                    prominentAction: !flow.requestedScreenRecording && !model.mayHaveStaleScreenRecordingGrant,
                    isDisabled: model.isCheckingScreenRecording || model.isResettingScreenRecording
                ) {
                    flow.requestedScreenRecording = true
                    model.allowScreenRecording()
                }

                Divider().padding(.leading, 46)

                PermissionRow(
                    symbol: "accessibility",
                    palette: .indigo,
                    title: OnboardingCopy.accessibilityTitle,
                    detail: OnboardingCopy.accessibilityDetail,
                    granted: model.status.accessibility,
                    prominentAction: false,
                    isDisabled: model.isResettingScreenRecording
                ) {
                    model.allowAccessibility()
                }
            }
            .ccxGlassSurface(cornerRadius: 12, borderColor: Color.primary.opacity(0.08))

            if !model.status.screenRecording {
                ScreenRecordingHintStrip(
                    showRelaunch: flow.requestedScreenRecording,
                    showReset: model.mayHaveStaleScreenRecordingGrant,
                    isVerifying: model.isCheckingScreenRecording,
                    isResetting: model.isResettingScreenRecording,
                    onReset: {
                        flow.requestedScreenRecording = true
                        model.resetAndReopenScreenRecording(onComplete: onPermissionReset)
                    },
                    onVerify: { model.verifyScreenRecordingLive() },
                    onRelaunch: onRelaunch
                )
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct PermissionRow: View {
    let symbol: String
    let palette: CCXBadgePalette
    let title: String
    let detail: String
    let granted: Bool
    let prominentAction: Bool
    let isDisabled: Bool
    let onAllow: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            CCXIconBadge(
                symbol: symbol,
                palette: granted ? .green : palette,
                size: 28,
                cornerRadius: 7.5,
                symbolSize: 14
            )

            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if granted {
                PermissionGrantedPill()
            } else if prominentAction {
                Button(OnboardingCopy.allowButton, action: onAllow)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isDisabled)
                    .accessibilityLabel(CCXL10n.text("Allow \(title)", zh: "授权\(title)"))
                    .fixedSize()
            } else {
                Button(OnboardingCopy.allowButton, action: onAllow)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isDisabled)
                    .accessibilityLabel(CCXL10n.text("Allow \(title)", zh: "授权\(title)"))
                    .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }
}

private struct PermissionGrantedPill: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let green = CCXBadgePalette.green.labelColor(for: colorScheme)
        Label(OnboardingCopy.grantedBadge, systemImage: "checkmark.circle.fill")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(green)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(CCXBadgePalette.green.accentColor.opacity(0.14), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(CCXBadgePalette.green.accentColor.opacity(0.24), lineWidth: 0.75)
            )
            .fixedSize()
    }
}

private struct ScreenRecordingHintStrip: View {
    let showRelaunch: Bool
    let showReset: Bool
    let isVerifying: Bool
    let isResetting: Bool
    let onReset: () -> Void
    let onVerify: () -> Void
    let onRelaunch: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(OnboardingCopy.hintText(showReset: showReset))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            if showReset {
                Button(
                    isResetting
                        ? PermissionManager.ScreenRecordingCopy.resettingButtonTitle
                        : PermissionManager.ScreenRecordingCopy.resetButtonTitle,
                    action: onReset
                )
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isVerifying || isResetting)
                    .help(PermissionManager.ScreenRecordingCopy.resetTooltip)
                    .fixedSize()
            }

            Button(
                isVerifying ? OnboardingCopy.checkingButton : OnboardingCopy.verifyButton,
                action: onVerify
            )
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isVerifying || isResetting)
                .fixedSize()

            if showRelaunch {
                if showReset {
                    Button(OnboardingCopy.relaunchButton, action: onRelaunch)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isResetting)
                        .fixedSize()
                } else {
                    Button(OnboardingCopy.relaunchButton, action: onRelaunch)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isResetting)
                        .fixedSize()
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(CCXBadgePalette.orange.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(CCXBadgePalette.orange.accentColor.opacity(0.24), lineWidth: 0.75)
        )
    }
}

// MARK: - Step 3: Shortcuts & Gestures

private struct ReadyStepView: View {
    @ObservedObject var flow: OnboardingFlowState

    var body: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(CCXBadgePalette.green.accentColor)

                Text(OnboardingCopy.readyHeader)
                    .font(.system(size: 16, weight: .bold))
            }

            VStack(spacing: 0) {
                GuideActionRow(
                    symbol: "viewfinder",
                    palette: .blue,
                    title: OnboardingCopy.smartSnipTitle,
                    trailing: { KeycapComboView(combo: flow.snipCombo) }
                )
                Divider().padding(.leading, 40)
                GuideActionRow(
                    symbol: "pin.fill",
                    palette: .indigo,
                    title: OnboardingCopy.pasteAsPinTitle,
                    trailing: { InteractionPillView(text: OnboardingCopy.pasteAsPinPill) }
                )
                Divider().padding(.leading, 40)
                GuideActionRow(
                    symbol: "text.viewfinder",
                    palette: .teal,
                    title: OnboardingCopy.annotateOCRScrollTitle,
                    trailing: { InteractionPillView(text: OnboardingCopy.annotateOCRScrollPill) }
                )
            }
            .ccxGlassSurface(cornerRadius: 12, borderColor: Color.primary.opacity(0.08))

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct GuideActionRow<Trailing: View>: View {
    let symbol: String
    let palette: CCXBadgePalette
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 10) {
            CCXIconBadge(
                symbol: symbol,
                palette: palette,
                size: 24,
                cornerRadius: 6.5,
                symbolSize: 12.5
            )

            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)

            Spacer(minLength: 10)

            trailing()
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8.5)
    }
}

private struct InteractionPillView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .frame(minHeight: 22)
            .background(
                Capsule()
                    .fill(Color.primary.opacity(0.06))
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
    }
}

// MARK: - Footer Bar

private struct OnboardingFooterBar: View {
    @ObservedObject var model: PermissionStatusModel
    @ObservedObject var flow: OnboardingFlowState
    let onDone: () -> Void
    let onTrySnip: () -> Void
    let onRelaunch: () -> Void

    var body: some View {
        ZStack {
            HStack(spacing: 10) {
                if flow.step != .welcome {
                    Button(OnboardingCopy.backButton) {
                        withAnimation(OnboardingFlowState.springAnimation) {
                            flow.goPrevious()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .fixedSize()
                }

                Spacer()

                HStack(spacing: 8) {
                    switch flow.step {
                    case .welcome:
                        Button(OnboardingCopy.getStartedButton) {
                            withAnimation(OnboardingFlowState.springAnimation) {
                                flow.step = .permissions
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .fixedSize()

                    case .permissions:
                        if model.status.screenRecording {
                            Button(OnboardingCopy.continueButton) {
                                withAnimation(OnboardingFlowState.springAnimation) {
                                    flow.step = .ready
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .fixedSize()
                        } else {
                            Button(OnboardingCopy.continueButton) {
                                withAnimation(OnboardingFlowState.springAnimation) {
                                    flow.step = .ready
                                }
                            }
                            .buttonStyle(.bordered)
                            .fixedSize()
                        }

                    case .ready:
                        Button(OnboardingCopy.doneButton, action: onDone)
                            .buttonStyle(.bordered)
                            .fixedSize()

                        Button(OnboardingCopy.trySnipButton, action: onTrySnip)
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .fixedSize()
                    }
                }
            }

            HStack(spacing: 5) {
                ForEach(OnboardingStep.allCases, id: \.self) { step in
                    let stepTitle: String = switch step {
                    case .welcome: CCXL10n.text("Overview", zh: "功能概览")
                    case .permissions: CCXL10n.text("Permissions", zh: "权限设置")
                    case .ready: CCXL10n.text("Shortcuts", zh: "快捷操作")
                    }
                    Button {
                        withAnimation(OnboardingFlowState.springAnimation) {
                            flow.step = step
                        }
                    } label: {
                        Capsule()
                            .fill(flow.step == step ? CCXBadgePalette.blue.accentColor : Color.primary.opacity(0.2))
                            .frame(width: flow.step == step ? 20 : 7, height: 7)
                            .padding(.vertical, 6)
                            .padding(.horizontal, 2)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(stepTitle)
                    .accessibilityLabel(CCXL10n.text(
                        "Step \(step.rawValue + 1): \(stepTitle)",
                        zh: "第 \(step.rawValue + 1) 步：\(stepTitle)"
                    ))
                    .accessibilityAddTraits(flow.step == step ? .isSelected : [])
                }
            }
        }
    }
}
