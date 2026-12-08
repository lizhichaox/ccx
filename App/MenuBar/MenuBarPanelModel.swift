import AppKit
import CCXCore
import CCXPin
import CCXRecord
import Foundation

/// Live localized copy and formatting helpers rendered by the menu bar popover.
/// Referenced directly by both popover views and `CCXTests` width-budget tests.
enum MenuBarPopoverCopy {
    static let popoverWidth: CGFloat = 316
    static let popoverInnerWidth: CGFloat = 288

    static var snipTitle: String { CCXL10n.text("Snip", zh: "截屏") }
    static var snipConflictBadge: String { CCXL10n.text("Conflict", zh: "冲突") }
    static var pinTitle: String { CCXL10n.text("Pin", zh: "贴图") }
    static var recordTitle: String { CCXL10n.text("Record", zh: "录屏") }
    static var recordBadge: String { CCXL10n.text("Video · GIF", zh: "视频 · GIF") }

    static var recentSnipsHeader: String { CCXL10n.text("RECENT SNIPS", zh: "最近截屏") }
    static var recentClearButton: String { CCXL10n.text("Clear", zh: "清空") }

    static var floatingPinsHeader: String { CCXL10n.text("FLOATING PINS", zh: "悬浮贴图") }
    static var showAllPins: String { CCXL10n.text("Show All", zh: "显示全部") }
    static var hideAllPins: String { CCXL10n.text("Hide All", zh: "隐藏全部") }
    static var closeAllPins: String { CCXL10n.text("Close All", zh: "关闭全部") }
    static var unlockClickThrough: String { CCXL10n.text("Unlock Click-Through", zh: "解除穿透") }
    static var reopenClosedPin: String { CCXL10n.text("Reopen Closed Pin", zh: "恢复刚关闭的贴图") }

    static var cancelCountdown: String { CCXL10n.text("Cancel Countdown", zh: "取消倒计时") }
    static var pauseRecording: String { CCXL10n.text("Pause", zh: "暂停") }
    static var resumeRecording: String { CCXL10n.text("Resume", zh: "继续") }
    static var stopRecording: String { CCXL10n.text("Stop", zh: "停止") }

    static var delayedSnipTitle: String { CCXL10n.text("Delayed Snip", zh: "延迟截屏") }
    static var snipNowButton: String { CCXL10n.text("Snip Now", zh: "立即截屏") }
    static var cancelDelayedSnip: String { CCXL10n.text("Cancel", zh: "取消") }
    static var delayedSnipAccessoryTooltip: String {
        CCXL10n.text("Delayed Snip (3s / 5s / 10s)", zh: "延迟截屏 (3 / 5 / 10 秒)")
    }

    static var readyDockTitle: String { CCXL10n.text("Ready", zh: "就绪") }
    static var guideDockTitle: String { CCXL10n.text("Guide", zh: "指南") }
    static var settingsDockTitle: String { CCXL10n.text("Settings", zh: "设置") }
    static var quitDockTitle: String { CCXL10n.text("Quit", zh: "退出") }

    static var updateButton: String { CCXL10n.text("Update", zh: "更新") }
    static var restartButton: String { CCXL10n.text("Restart", zh: "立即更新") }
    static var retryButton: String { CCXL10n.text("Retry", zh: "重试") }
    static var updateFailedTitle: String { CCXL10n.text("Update Failed", zh: "更新失败") }

    static func floatingPinsStatusBadge(pinCount: Int, arePinsHidden: Bool) -> String {
        if pinCount == 0 {
            return CCXL10n.text("Recently Closed", zh: "可恢复")
        }
        if arePinsHidden {
            return CCXL10n.text("\(pinCount) hidden", zh: "\(pinCount) 个已隐藏")
        }
        return CCXL10n.text("\(pinCount) active", zh: "\(pinCount) 个显示")
    }

    static func recordingBannerTitle(for status: RecordingMenuBarStatus) -> String {
        if status.isCountingDown {
            return CCXL10n.text("Starting · \(status.format.label)", zh: "即将录制 · \(status.format.label)")
        }
        if status.isPaused {
            return CCXL10n.text("Paused · \(status.format.label)", zh: "已暂停 · \(status.format.label)")
        }
        return CCXL10n.text("Recording · \(status.format.label)", zh: "录制中 · \(status.format.label)")
    }

    static func updateAvailableTitle(version: String) -> String {
        CCXL10n.text("Update v\(version)", zh: "发现更新 v\(version)")
    }

    static func updateReadyTitle(version: String) -> String {
        CCXL10n.text("v\(version) Ready", zh: "v\(version) 已就绪")
    }

    static func downloadingTitle(percent: Int) -> String {
        CCXL10n.text("Downloading \(percent)%", zh: "下载中 \(percent)%")
    }
}

/// Live state backing the menu bar Control-Center-style popover.
@MainActor
final class MenuBarPanelModel: ObservableObject {
    @Published private(set) var pinCount = 0
    @Published private(set) var arePinsHidden = false
    @Published private(set) var hasClickThroughPins = false
    @Published private(set) var canReopenClosedPin = false
    @Published private(set) var permissions: CCXPermissionStatus = PermissionManager.currentStatus()
    @Published private(set) var recentSnips: [SnipHistoryEntry] = []
    @Published private(set) var recordingStatus: RecordingMenuBarStatus?
    @Published private(set) var delayedSnipRemainingSeconds: Int?
    @Published private(set) var delayedSnipDuration: DelayedSnipDuration = .threeSeconds

    @Published private(set) var snipShortcut = HotKeyCombo.defaultSnip.displayString
    @Published private(set) var isSnipHotKeyRegistered = true
    @Published private(set) var pinBadge = CCXL10n.text("Empty", zh: "空")
    @Published private(set) var isPinBadgeDimmed = true
    @Published private(set) var hasClipboardContent = false
    @Published private(set) var pinnedHistoryIDs: Set<UUID> = []
    @Published private(set) var languageRevision: UInt64 = 0

    func bumpLanguageRevision() {
        languageRevision &+= 1
    }

    func updateRecordingStatusOnly(_ recordingStatus: RecordingMenuBarStatus?) {
        if self.recordingStatus != recordingStatus {
            self.recordingStatus = recordingStatus
        }
    }

    func updateDelayedSnipStatusOnly(_ remainingSeconds: Int?) {
        if delayedSnipRemainingSeconds != remainingSeconds {
            delayedSnipRemainingSeconds = remainingSeconds
        }
    }

    func syncRecentSnipsOnly(clipboardStore: ClipboardStore) {
        let nextRecent = clipboardStore.history
        let matches = recentSnips.elementsEqual(nextRecent) { lhs, rhs in
            lhs.id == rhs.id
                && lhs.timestamp == rhs.timestamp
                && lhs.pixelWidth == rhs.pixelWidth
                && lhs.pixelHeight == rhs.pixelHeight
                && lhs.hasInMemoryFullImage == rhs.hasInMemoryFullImage
        }
        if !matches {
            recentSnips = nextRecent
        }
    }

    func sync(
        pinManager: PinManager,
        clipboardStore: ClipboardStore,
        recordingStatus: RecordingMenuBarStatus? = nil,
        snipShortcut: String = HotKeyCombo.defaultSnip.displayString,
        isSnipHotKeyRegistered: Bool = true,
        delayedSnipRemainingSeconds: Int? = nil,
        delayedSnipDuration: DelayedSnipDuration = .threeSeconds
    ) {
        let nextPinCount = pinManager.pinCount
        if pinCount != nextPinCount { pinCount = nextPinCount }

        let nextHidden = pinManager.arePinsHidden
        if arePinsHidden != nextHidden { arePinsHidden = nextHidden }

        let nextClickThrough = pinManager.hasClickThroughPins
        if hasClickThroughPins != nextClickThrough { hasClickThroughPins = nextClickThrough }

        let nextCanReopen = pinManager.canReopenClosedPin
        if canReopenClosedPin != nextCanReopen { canReopenClosedPin = nextCanReopen }

        let nextPermissions = PermissionManager.currentStatus()
        if permissions != nextPermissions { permissions = nextPermissions }

        if self.snipShortcut != snipShortcut {
            self.snipShortcut = snipShortcut
        }

        if self.isSnipHotKeyRegistered != isSnipHotKeyRegistered {
            self.isSnipHotKeyRegistered = isSnipHotKeyRegistered
        }

        syncRecentSnipsOnly(clipboardStore: clipboardStore)
        updateRecordingStatusOnly(recordingStatus)
        updateDelayedSnipStatusOnly(delayedSnipRemainingSeconds)
        if self.delayedSnipDuration != delayedSnipDuration {
            self.delayedSnipDuration = delayedSnipDuration
        }

        let nextHasClipboard = clipboardStore.hasPasteboardContent
        if hasClipboardContent != nextHasClipboard { hasClipboardContent = nextHasClipboard }

        let nextPinnedIDs = Set(
            recentSnips.compactMap { entry in
                pinManager.isPinned(entry.pinIdentity) ? entry.id : nil
            }
        )
        if pinnedHistoryIDs != nextPinnedIDs { pinnedHistoryIDs = nextPinnedIDs }

        let nextBadge: String
        let nextDimmed: Bool
        switch pinManager.pinTileStatus() {
        case .empty:
            nextBadge = CCXL10n.text("Empty", zh: "空")
            nextDimmed = true
        case .allPinned:
            nextBadge = CCXL10n.text("All Pinned", zh: "已全部贴图")
            nextDimmed = true
        case let .ready(count, primaryLabel):
            nextBadge = count > 1
                ? CCXL10n.text("\(count) Ready", zh: "\(count) 张待贴")
                : primaryLabel
            nextDimmed = false
        }
        if pinBadge != nextBadge { pinBadge = nextBadge }
        if isPinBadgeDimmed != nextDimmed { isPinBadgeDimmed = nextDimmed }
    }
}

/// Action callbacks invoked from the popover UI (navigation/capture actions close
/// the panel; in-place actions such as Clear keep it open).
struct MenuBarPopoverActions {
    let onSnip: () -> Void
    let onDelayedSnip: (DelayedSnipDuration) -> Void
    let onSnipNowFromCountdown: () -> Void
    let onCancelDelayedSnip: () -> Void
    let onRecord: () -> Void
    let onOpenRecordingsFolder: () -> Void
    let onStopRecording: () -> Void
    let onTogglePauseRecording: () -> Void
    let onDiscardRecording: () -> Void
    let onPastePin: () -> Void
    let onClearClipboard: () -> Void
    let onPinHistory: (SnipHistoryEntry) -> Void
    let onCopyHistory: (SnipHistoryEntry) -> Void
    let onSaveHistory: (SnipHistoryEntry) -> Void
    let onOCRHistory: (SnipHistoryEntry) -> Void
    let onClearHistory: () -> Void
    let onToggleAllPins: () -> Void
    let onUnlockClickThrough: () -> Void
    let onCloseAllPins: () -> Void
    let onReopenClosedPin: () -> Void
    let onOpenPermissions: () -> Void
    let onOpenSettings: () -> Void
    let onQuit: () -> Void
}
