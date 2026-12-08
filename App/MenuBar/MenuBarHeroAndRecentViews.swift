import CCXCore
import CCXRecord
import SwiftUI

struct ActiveRecordingBanner: View {
    let status: RecordingMenuBarStatus
    let onTogglePause: () -> Void
    let onStop: () -> Void
    let onDiscard: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette: CCXBadgePalette = (status.isCountingDown || status.isPaused) ? .orange : .red
        let tint = palette.accentColor
        let labelTint = palette.labelColor(for: colorScheme)
        let titleText = MenuBarPopoverCopy.recordingBannerTitle(for: status)
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(labelTint)
                    .frame(width: 8, height: 8)
                Text(titleText)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Text(status.formattedElapsed)
                    .font(.system(size: 12.5, weight: .bold).monospacedDigit())
                    .foregroundStyle(labelTint)
            }

            if status.isCountingDown {
                PinControlPill(
                    title: MenuBarPopoverCopy.cancelCountdown,
                    symbol: "xmark",
                    tint: CCXBadgePalette.red.labelColor(for: colorScheme),
                    isDestructive: true,
                    action: onDiscard
                )
            } else {
                HStack(spacing: 6) {
                    PinControlPill(
                        title: status.isPaused ? MenuBarPopoverCopy.resumeRecording : MenuBarPopoverCopy.pauseRecording,
                        symbol: status.isPaused ? "play.fill" : "pause.fill",
                        tint: (status.isPaused ? CCXBadgePalette.teal : CCXBadgePalette.orange).labelColor(for: colorScheme),
                        isActive: status.isPaused,
                        action: onTogglePause
                    )
                    PinControlPill(
                        title: MenuBarPopoverCopy.stopRecording,
                        symbol: "stop.fill",
                        tint: CCXBadgePalette.red.labelColor(for: colorScheme),
                        isActive: true,
                        action: onStop
                    )
                    Button(action: onDiscard) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(CCXL10n.text("Cancel Recording", zh: "取消录制"))
                    .accessibilityLabel(CCXL10n.text("Cancel Recording", zh: "取消录制"))
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(tint.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(tint.opacity(0.30), lineWidth: 1)
        )
    }
}

struct DelayedSnipBanner: View {
    let remainingSeconds: Int
    let onSnipNow: () -> Void
    let onCancel: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette: CCXBadgePalette = .orange
        let tint = palette.accentColor
        let labelTint = palette.labelColor(for: colorScheme)
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(labelTint)
                    .frame(width: 8, height: 8)
                Text(MenuBarPopoverCopy.delayedSnipTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Text("\(remainingSeconds)s")
                    .font(.system(size: 12.5, weight: .bold).monospacedDigit())
                    .foregroundStyle(labelTint)
            }

            HStack(spacing: 6) {
                PinControlPill(
                    title: MenuBarPopoverCopy.snipNowButton,
                    symbol: "viewfinder",
                    tint: CCXBadgePalette.blue.labelColor(for: colorScheme),
                    isActive: true,
                    action: onSnipNow
                )
                PinControlPill(
                    title: MenuBarPopoverCopy.cancelDelayedSnip,
                    symbol: "xmark",
                    tint: CCXBadgePalette.red.labelColor(for: colorScheme),
                    isDestructive: true,
                    action: onCancel
                )
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(tint.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(tint.opacity(0.30), lineWidth: 1)
        )
    }
}

// MARK: - Hero Quick Actions

struct QuickActionTile: View {
    let title: String
    let badge: String
    var isBadgeDimmed = false
    let symbol: String
    let palette: CCXBadgePalette
    var tooltip: String? = nil
    var accessorySymbol: String? = nil
    var accessoryTooltip: String = ""
    var accessoryPalette: CCXBadgePalette = .orange
    var accessoryMenuTitle: String? = nil
    var accessoryMenuItems: [(title: String, action: () -> Void)] = []
    var onAccessory: (() -> Void)? = nil
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false
    @State private var isAccessoryHovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                CCXIconBadge(
                    symbol: symbol,
                    palette: palette,
                    size: 28,
                    cornerRadius: 8,
                    symbolSize: 14,
                    isHighlighted: isHovering
                )

                VStack(spacing: 2) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(badge)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(isBadgeDimmed ? Color.secondary.opacity(0.75) : palette.labelColor(for: colorScheme))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .center)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.accentColor.opacity(isHovering ? 0.14 : 0.065))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        palette.accentColor.opacity(isHovering ? 0.50 : 0.20),
                        lineWidth: 1
                    )
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovering)
        }
        .buttonStyle(.plain)
        .help(tooltip ?? title)
        .accessibilityLabel("\(title), \(badge)")
        .accessibilityHint(tooltip ?? title)
        .modifier(
            OptionalAccessibilityActionsModifier(
                name: accessoryTooltip,
                action: onAccessory,
                menuTitle: accessoryMenuTitle,
                menuItems: accessoryMenuItems
            )
        )
        .overlay(alignment: .topTrailing) {
            if let onAccessory, let accessorySymbol, isHovering {
                Button(action: onAccessory) {
                    accessoryCircleView(symbol: accessorySymbol)
                }
                .buttonStyle(.plain)
                .help(accessoryTooltip)
                .accessibilityLabel(accessoryTooltip)
                .padding(4)
                .onHover { isAccessoryHovering = $0 }
            }
        }
        .contextMenu {
            if !accessoryMenuItems.isEmpty {
                accessoryMenuContent
            } else if let onAccessory {
                Button(accessoryTooltip, action: onAccessory)
            }
        }
        .onHover { hovering in
            isHovering = hovering
            if !hovering {
                isAccessoryHovering = false
            }
        }
    }

    @ViewBuilder
    private var accessoryMenuContent: some View {
        if let accessoryMenuTitle, !accessoryMenuTitle.isEmpty {
            Section(accessoryMenuTitle) {
                ForEach(Array(accessoryMenuItems.enumerated()), id: \.offset) { _, item in
                    Button(item.title, action: item.action)
                }
            }
        } else {
            ForEach(Array(accessoryMenuItems.enumerated()), id: \.offset) { _, item in
                Button(item.title, action: item.action)
            }
        }
    }

    private func accessoryCircleView(symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(isAccessoryHovering ? Color.white : accessoryPalette.labelColor(for: colorScheme))
            .frame(width: 20, height: 20)
            .background {
                if isAccessoryHovering {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [accessoryPalette.topColor, accessoryPalette.bottomColor],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .shadow(
                            color: accessoryPalette.accentColor.opacity(0.35),
                            radius: 2.5,
                            y: 1
                        )
                } else {
                    Circle()
                        .fill(accessoryPalette.accentColor.opacity(0.16))
                }
            }
            .overlay(
                Circle()
                    .strokeBorder(
                        isAccessoryHovering
                            ? Color.white.opacity(0.28)
                            : accessoryPalette.accentColor.opacity(0.36),
                        lineWidth: 0.75
                    )
            )
            .contentShape(Circle())
    }
}

private struct OptionalAccessibilityActionsModifier: ViewModifier {
    let name: String
    let action: (() -> Void)?
    let menuTitle: String?
    let menuItems: [(title: String, action: () -> Void)]

    @ViewBuilder
    func body(content: Content) -> some View {
        if !menuItems.isEmpty {
            content.accessibilityActions {
                ForEach(Array(menuItems.enumerated()), id: \.offset) { _, item in
                    Button(actionLabel(for: item.title), action: item.action)
                }
            }
        } else if let action, !name.isEmpty {
            content.accessibilityAction(named: Text(name), action)
        } else {
            content
        }
    }

    private func actionLabel(for title: String) -> String {
        guard let menuTitle, !menuTitle.isEmpty else { return title }
        return "\(menuTitle): \(title)"
    }
}

// MARK: - Recent Snips

private struct ScrollEdgeFlags: Equatable, Sendable {
    let canScrollLeft: Bool
    let canScrollRight: Bool

    static let initialOverflow = ScrollEdgeFlags(canScrollLeft: false, canScrollRight: true)
}

@MainActor
private final class ScrollMetricsBox {
    var contentOffsetX: CGFloat = 0
    var visibleWidth: CGFloat = 288
    var contentWidth: CGFloat = 0
}

private struct ScrollEdgeState: Equatable, Sendable {
    let canScrollLeft: Bool
    let canScrollRight: Bool
    let contentOffsetX: CGFloat
    let visibleWidth: CGFloat
    let contentWidth: CGFloat

    static let edgeEpsilon: CGFloat = 1.5
    static let initialOverflow = ScrollEdgeState(
        canScrollLeft: false,
        canScrollRight: true,
        contentOffsetX: 0,
        visibleWidth: 288,
        contentWidth: 0
    )

    var edgeFlags: ScrollEdgeFlags {
        ScrollEdgeFlags(canScrollLeft: canScrollLeft, canScrollRight: canScrollRight)
    }

    static func from(_ geometry: ScrollGeometry) -> ScrollEdgeState {
        let visibleWidth = geometry.visibleRect.width
        let contentWidth = geometry.contentSize.width
        guard visibleWidth > 0, contentWidth > 0 else {
            return .initialOverflow
        }
        let maxOffset = max(0, contentWidth - visibleWidth)
        let rawOffset = geometry.contentOffset.x + geometry.contentInsets.leading
        let clampedOffset = min(max(rawOffset, 0), maxOffset)
        let roundedOffset = (clampedOffset * 2).rounded() / 2
        return ScrollEdgeState(
            canScrollLeft: clampedOffset > edgeEpsilon,
            canScrollRight: maxOffset - clampedOffset > edgeEpsilon,
            contentOffsetX: roundedOffset,
            visibleWidth: visibleWidth,
            contentWidth: contentWidth
        )
    }
}

struct RecentSnipsSection: View {
    let entries: [SnipHistoryEntry]
    let pinnedHistoryIDs: Set<UUID>
    let onPinHistory: (SnipHistoryEntry) -> Void
    let onCopyHistory: (SnipHistoryEntry) -> Void
    let onSaveHistory: (SnipHistoryEntry) -> Void
    let onOCRHistory: (SnipHistoryEntry) -> Void
    let onClearHistory: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .center, spacing: 6) {
            Divider().opacity(0.45)

            ZStack {
                HStack(spacing: 5) {
                    Text(MenuBarPopoverCopy.recentSnipsHeader)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(0.74))
                        .tracking(0.6)

                    Text("\(entries.count)")
                        .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(CCXBadgePalette.blue.labelColor(for: colorScheme))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(CCXBadgePalette.blue.accentColor.opacity(0.14), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(CCXBadgePalette.blue.accentColor.opacity(0.24), lineWidth: 0.75)
                        )
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(CCXL10n.text(
                    "Recent snips, \(entries.count)",
                    zh: "最近截屏，共 \(entries.count) 张"
                ))

                HStack {
                    Spacer()
                    RecentClearButton(action: onClearHistory)
                }
            }
            .frame(maxWidth: .infinity)

            if entries.count <= 4 {
                HStack(spacing: 6) {
                    ForEach(entries) { entry in
                        RecentSnipThumbnail(
                            entry: entry,
                            isPinned: pinnedHistoryIDs.contains(entry.id),
                            onPin: { onPinHistory(entry) },
                            onCopy: { onCopyHistory(entry) },
                            onSave: { onSaveHistory(entry) },
                            onOCR: { onOCRHistory(entry) }
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .frame(height: 42)
            } else {
                ScrollableRecentSnipsStrip(
                    entries: entries,
                    pinnedHistoryIDs: pinnedHistoryIDs,
                    onPinHistory: onPinHistory,
                    onCopyHistory: onCopyHistory,
                    onSaveHistory: onSaveHistory,
                    onOCRHistory: onOCRHistory
                )
            }
        }
    }
}

private struct ScrollableRecentSnipsStrip: View {
    private static let thumbnailWidth: CGFloat = 60.5
    private static let thumbnailSpacing: CGFloat = 6
    private static let horizontalInset: CGFloat = 2
    private static let stripHeight: CGFloat = 42
    private static let fallbackVisibleWidth: CGFloat = 288
    private static let leadingFadeWidth: CGFloat = 14
    private static let trailingFadeWidth: CGFloat = 18
    private static let stepThumbnails: CGFloat = 3

    let entries: [SnipHistoryEntry]
    let pinnedHistoryIDs: Set<UUID>
    let onPinHistory: (SnipHistoryEntry) -> Void
    let onCopyHistory: (SnipHistoryEntry) -> Void
    let onSaveHistory: (SnipHistoryEntry) -> Void
    let onOCRHistory: (SnipHistoryEntry) -> Void

    @State private var scrollPosition = ScrollPosition(x: 0)
    @State private var scrollEdgeFlags = ScrollEdgeFlags.initialOverflow
    @State private var scrollMetrics = ScrollMetricsBox()
    @State private var isStripHovering = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Self.thumbnailSpacing) {
                ForEach(entries) { entry in
                    RecentSnipThumbnail(
                        entry: entry,
                        isPinned: pinnedHistoryIDs.contains(entry.id),
                        onPin: { onPinHistory(entry) },
                        onCopy: { onCopyHistory(entry) },
                        onSave: { onSaveHistory(entry) },
                        onOCR: { onOCRHistory(entry) }
                    )
                }
            }
            .padding(.horizontal, Self.horizontalInset)
            .frame(height: Self.stripHeight)
        }
        .defaultScrollAnchor(.leading)
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(for: ScrollEdgeState.self) { geometry in
            ScrollEdgeState.from(geometry)
        } action: { _, nextState in
            scrollMetrics.contentOffsetX = nextState.contentOffsetX
            scrollMetrics.visibleWidth = nextState.visibleWidth
            scrollMetrics.contentWidth = nextState.contentWidth
            let nextFlags = nextState.edgeFlags
            if scrollEdgeFlags != nextFlags {
                scrollEdgeFlags = nextFlags
            }
        }
        .frame(height: Self.stripHeight)
        .mask {
            GeometryReader { proxy in
                let width = max(proxy.size.width, 1)
                let leftStop = min(Self.leadingFadeWidth / width, 0.25)
                let rightStop = max(1 - Self.trailingFadeWidth / width, 0.75)
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(scrollEdgeFlags.canScrollLeft ? 0 : 1), location: 0),
                        .init(color: .black, location: leftStop),
                        .init(color: .black, location: rightStop),
                        .init(color: .black.opacity(scrollEdgeFlags.canScrollRight ? 0 : 1), location: 1),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .animation(.easeInOut(duration: 0.16), value: scrollEdgeFlags.canScrollLeft)
                .animation(.easeInOut(duration: 0.16), value: scrollEdgeFlags.canScrollRight)
            }
        }
        .overlay(alignment: .leading) {
            Group {
                if isStripHovering && scrollEdgeFlags.canScrollLeft {
                    ScrollStepButton(
                        symbol: "chevron.left",
                        label: CCXL10n.text("Scroll newer snips", zh: "查看较新截屏"),
                        action: { stepScroll(direction: -1) }
                    )
                    .padding(.leading, 2)
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: isStripHovering && scrollEdgeFlags.canScrollLeft)
        }
        .overlay(alignment: .trailing) {
            Group {
                if isStripHovering && scrollEdgeFlags.canScrollRight {
                    ScrollStepButton(
                        symbol: "chevron.right",
                        label: CCXL10n.text("Scroll older snips", zh: "查看较早截屏"),
                        action: { stepScroll(direction: 1) }
                    )
                    .padding(.trailing, 2)
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: isStripHovering && scrollEdgeFlags.canScrollRight)
        }
        .onAppear {
            scrollPosition.scrollTo(x: 0)
        }
        .onHover { isStripHovering = $0 }
        .onChange(of: entries.first?.id) { _, _ in
            scrollPosition.scrollTo(x: 0)
        }
    }

    private func stepScroll(direction: CGFloat) {
        let visibleWidth = scrollMetrics.visibleWidth > 0
            ? scrollMetrics.visibleWidth
            : Self.fallbackVisibleWidth
        let estimatedContentWidth = CGFloat(entries.count) * Self.thumbnailWidth
            + CGFloat(max(0, entries.count - 1)) * Self.thumbnailSpacing
            + Self.horizontalInset * 2
        let contentWidth = scrollMetrics.contentWidth > 0
            ? scrollMetrics.contentWidth
            : estimatedContentWidth
        let maxOffset = max(0, contentWidth - visibleWidth)
        guard maxOffset > 0 else { return }

        let stepWidth = Self.stepThumbnails * (Self.thumbnailWidth + Self.thumbnailSpacing)
        var targetX = scrollMetrics.contentOffsetX + direction * stepWidth
        if direction > 0, maxOffset - targetX < 20 {
            targetX = maxOffset
        } else if direction < 0, targetX < 20 {
            targetX = 0
        }
        let clampedTargetX = min(max(targetX, 0), maxOffset)
        withAnimation(.snappy(duration: 0.24)) {
            scrollPosition.scrollTo(x: clampedTargetX)
        }
    }
}

private struct ScrollStepButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(isHovering ? Color.primary : Color.primary.opacity(0.8))
                .frame(width: 20, height: 20)
                .background(.regularMaterial, in: Circle())
                .overlay(
                    Circle()
                        .fill(Color.primary.opacity(isHovering ? 0.12 : 0.03))
                )
                .overlay(
                    Circle()
                        .strokeBorder(
                            Color.primary.opacity(isHovering ? 0.28 : 0.16),
                            lineWidth: 0.75
                        )
                )
                .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .onHover { isHovering = $0 }
    }
}

private struct RecentClearButton: View {
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(MenuBarPopoverCopy.recentClearButton)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(isHovering ? Color.white : CCXBadgePalette.red.labelColor(for: colorScheme))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(isHovering ? CCXBadgePalette.red.accentColor : CCXBadgePalette.red.accentColor.opacity(0.09))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            isHovering ? Color.clear : CCXBadgePalette.red.accentColor.opacity(0.22),
                            lineWidth: 0.75
                        )
                )
                .shadow(
                    color: isHovering ? CCXBadgePalette.red.accentColor.opacity(0.28) : .clear,
                    radius: 2,
                    y: 1
                )
        }
        .buttonStyle(.plain)
        .help(CCXL10n.text("Clear recent snips", zh: "清空最近截屏"))
        .onHover { isHovering = $0 }
    }
}

private struct RecentSnipThumbnail: View {
    let entry: SnipHistoryEntry
    let isPinned: Bool
    let onPin: () -> Void
    let onCopy: () -> Void
    let onSave: () -> Void
    let onOCR: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        let ageLabel = CCXL10n.relativeAge(from: entry.timestamp)
        Button(action: onPin) {
            Color.clear
                .frame(width: 60.5, height: 38)
                .overlay {
                    Image(decorative: entry.thumbnail, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .allowsHitTesting(false)
                }
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if isPinned {
                        Circle()
                            .fill(CCXBadgePalette.indigo.accentColor)
                            .frame(width: 7, height: 7)
                            .overlay(Circle().strokeBorder(.white, lineWidth: 1))
                            .padding(3)
                            .allowsHitTesting(false)
                    } else if isHovering {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 14, height: 14)
                            .background(CCXBadgePalette.blue.accentColor.opacity(0.92), in: Circle())
                            .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
                            .padding(2.5)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            isPinned
                                ? CCXBadgePalette.indigo.accentColor.opacity(0.82)
                                : (isHovering ? CCXBadgePalette.blue.accentColor.opacity(0.90) : Color.primary.opacity(0.15)),
                            lineWidth: isHovering ? 1.5 : 1
                        )
                        .allowsHitTesting(false)
                )
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovering)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .frame(width: 60.5, height: 38)
        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .help(CCXL10n.text(
            "\(entry.pixelWidth) × \(entry.pixelHeight) · \(ageLabel) · \(isPinned ? "Already pinned" : "Click to pin · Right-click for more")",
            zh: "\(entry.pixelWidth) × \(entry.pixelHeight) · \(ageLabel) · \(isPinned ? "已贴图" : "点击贴图 · 右键更多操作")"
        ))
        .accessibilityLabel(CCXL10n.text(
            "Recent snip \(entry.pixelWidth) by \(entry.pixelHeight), \(ageLabel), \(isPinned ? "already pinned" : "not pinned")",
            zh: "最近截屏 \(entry.pixelWidth) × \(entry.pixelHeight)，\(ageLabel)，\(isPinned ? "已贴图" : "未贴图")"
        ))
        .accessibilityHint(CCXL10n.text(
            "Activate to pin to screen. Open context menu to copy, recognize text, or save PNG.",
            zh: "点击可悬浮贴图，打开右键菜单可拷贝、识别文字或保存为 PNG"
        ))
        .accessibilityAction(named: Text(CCXL10n.text("Copy Image", zh: "拷贝图片")), onCopy)
        .accessibilityAction(named: Text(CCXL10n.text("Recognize Text (OCR)", zh: "识别文字 (OCR)")), onOCR)
        .accessibilityAction(named: Text(CCXL10n.text("Save as PNG…", zh: "保存为 PNG…")), onSave)
        .contextMenu {
            Button(
                isPinned
                    ? CCXL10n.text("Already Pinned", zh: "已贴图")
                    : CCXL10n.text("Pin to Screen", zh: "悬浮贴图"),
                action: onPin
            )
            .disabled(isPinned)

            Button(CCXL10n.text("Copy Image", zh: "拷贝图片"), action: onCopy)
            Button(CCXL10n.text("Recognize Text (OCR)", zh: "识别文字 (OCR)"), action: onOCR)

            Divider()

            Button(CCXL10n.text("Save as PNG…", zh: "保存为 PNG…"), action: onSave)
        }
        .onHover { isHovering = $0 }
    }
}
