import AppKit
import CCXCore

/// Keycap-description pair displayed inside `ShortcutCheatSheetView`.
public struct ShortcutCheatSheetEntry: Equatable, Sendable {
    public let keys: String
    public let description: String

    public init(keys: String, description: String) {
        self.keys = keys
        self.description = description
    }
}

/// Modal Liquid Glass HUD listing contextual keyboard shortcuts when the user presses `?`.
@MainActor
public final class ShortcutCheatSheetView: NSView {
    public let titleText: String
    public let entries: [ShortcutCheatSheetEntry]

    internal private(set) var surfaceViewForTesting: NSView?
    internal private(set) var keyPillViews: [NSView] = []
    internal private(set) var descriptionLabels: [NSTextField] = []
    internal var onAnnouncementForTesting: ((String, NSAccessibilityPriorityLevel) -> Void)?
    private var hasAnnouncedVisible = false

    public static var snipOverlayEntries: [ShortcutCheatSheetEntry] {
        [
            ShortcutCheatSheetEntry(keys: "1–8", description: CCXL10n.text("Annotation tools", zh: "切换标注工具")),
            ShortcutCheatSheetEntry(keys: "V", description: CCXL10n.text("Select / move item", zh: "选择 / 移动标注")),
            ShortcutCheatSheetEntry(keys: "[ / ]", description: CCXL10n.text("Adjust stroke size", zh: "调整粗细 / 强度")),
            ShortcutCheatSheetEntry(keys: "⌘Z / ⇧⌘Z", description: CCXL10n.text("Undo / redo", zh: "撤销 / 重做")),
            ShortcutCheatSheetEntry(keys: "⌘D", description: CCXL10n.text("Duplicate selected item", zh: "复制选中标注")),
            ShortcutCheatSheetEntry(keys: "⌘A", description: CCXL10n.text("Select full screen", zh: "全选整个屏幕")),
            ShortcutCheatSheetEntry(keys: "R (Hover)", description: CCXL10n.text("Repeat last region", zh: "复用上次选区")),
            ShortcutCheatSheetEntry(keys: "Space + Drag", description: CCXL10n.text("Reposition selection", zh: "拖动调整选区位置")),
            ShortcutCheatSheetEntry(keys: "⌥ + Arrows", description: CCXL10n.text("Resize selection", zh: "微调选区尺寸")),
            ShortcutCheatSheetEntry(keys: "Shift + Drag", description: CCXL10n.text("Lock 1:1 / snap", zh: "锁定比例 / 对齐")),
            ShortcutCheatSheetEntry(keys: "C / ⇧", description: CCXL10n.text("Copy color / cycle format", zh: "拷贝色值 / 切换格式")),
            ShortcutCheatSheetEntry(keys: "T / L / R / D", description: CCXL10n.text("OCR / Scroll / Record / Delay", zh: "识字 / 长截屏 / 录屏 / 延迟")),
            ShortcutCheatSheetEntry(keys: "⌘C", description: CCXL10n.text("Copy selection", zh: "拷贝选区图片")),
            ShortcutCheatSheetEntry(keys: "⌘S / ⇧⌘S", description: CCXL10n.text("Save / Quick Save", zh: "保存 / 快速保存")),
            ShortcutCheatSheetEntry(keys: "↩ / Esc", description: CCXL10n.text("Pin / cancel", zh: "贴图 / 取消")),
        ]
    }

    public static var pinWindowEntries: [ShortcutCheatSheetEntry] {
        [
            ShortcutCheatSheetEntry(keys: "Scroll / ⌘0", description: CCXL10n.text("Zoom / reset 100%", zh: "缩放 / 重置大小")),
            ShortcutCheatSheetEntry(keys: "⌥ + Scroll", description: CCXL10n.text("Adjust opacity", zh: "调节不透明度")),
            ShortcutCheatSheetEntry(keys: "E / 1–8", description: CCXL10n.text("Edit / annotate", zh: "开启或切换标注")),
            ShortcutCheatSheetEntry(keys: "R / H / V", description: CCXL10n.text("Rotate 90° / Flip", zh: "旋转 90° / 翻转")),
            ShortcutCheatSheetEntry(keys: "T", description: CCXL10n.text("Copy text (OCR)", zh: "识别文字 (OCR)")),
            ShortcutCheatSheetEntry(keys: "⇧⌘T", description: CCXL10n.text("Reopen closed pin", zh: "恢复刚关闭的贴图")),
            ShortcutCheatSheetEntry(keys: "⌘C / ⌘S", description: CCXL10n.text("Copy / save PNG", zh: "拷贝 / 保存图片")),
            ShortcutCheatSheetEntry(keys: "Double-Click", description: CCXL10n.text("Annotate / restore", zh: "开启标注 / 还原缩略图")),
            ShortcutCheatSheetEntry(keys: "Esc / ⌘W", description: CCXL10n.text("Close pin", zh: "关闭贴图")),
        ]
    }

    public static var pinAnnotationEntries: [ShortcutCheatSheetEntry] {
        [
            ShortcutCheatSheetEntry(keys: "1–8", description: CCXL10n.text("Annotation tools", zh: "切换标注工具")),
            ShortcutCheatSheetEntry(keys: "V", description: CCXL10n.text("Select / move item", zh: "选择 / 移动标注")),
            ShortcutCheatSheetEntry(keys: "[ / ] / Scroll", description: CCXL10n.text("Adjust stroke size", zh: "调整粗细 / 强度")),
            ShortcutCheatSheetEntry(keys: "⌘Z / ⇧⌘Z", description: CCXL10n.text("Undo / redo", zh: "撤销 / 重做")),
            ShortcutCheatSheetEntry(keys: "⌘D / ⌫", description: CCXL10n.text("Duplicate / delete item", zh: "复制 / 删除标注")),
            ShortcutCheatSheetEntry(keys: "T", description: CCXL10n.text("Copy text (OCR)", zh: "识别文字 (OCR)")),
            ShortcutCheatSheetEntry(keys: "⌘C / ⌘S", description: CCXL10n.text("Copy / save PNG", zh: "拷贝 / 保存图片")),
            ShortcutCheatSheetEntry(keys: "↩ / E / Space", description: CCXL10n.text("Done editing", zh: "完成并收起工具栏")),
            ShortcutCheatSheetEntry(keys: "Esc", description: CCXL10n.text("Step back / discard edits", zh: "逐步退回 / 取消编辑")),
            ShortcutCheatSheetEntry(keys: "⌘W", description: CCXL10n.text("Commit & close pin", zh: "提交标注并关闭贴图")),
        ]
    }

    public static var pinTextEntries: [ShortcutCheatSheetEntry] {
        [
            ShortcutCheatSheetEntry(keys: "Scroll / ⌘0", description: CCXL10n.text("Zoom / reset 100%", zh: "缩放 / 重置大小")),
            ShortcutCheatSheetEntry(keys: "⌥ + Scroll", description: CCXL10n.text("Adjust opacity", zh: "调节不透明度")),
            ShortcutCheatSheetEntry(keys: "E / T", description: CCXL10n.text("Toggle text selection", zh: "切换选择文本")),
            ShortcutCheatSheetEntry(keys: "R / H / V", description: CCXL10n.text("Rotate 90° / Flip", zh: "旋转 90° / 翻转")),
            ShortcutCheatSheetEntry(keys: "⇧⌘T", description: CCXL10n.text("Reopen closed pin", zh: "恢复刚关闭的贴图")),
            ShortcutCheatSheetEntry(keys: "⌘C / ⌘S", description: CCXL10n.text("Copy / save PNG", zh: "拷贝 / 保存图片")),
            ShortcutCheatSheetEntry(keys: "Double-Click", description: CCXL10n.text("Toggle thumbnail", zh: "切换缩略图模式")),
            ShortcutCheatSheetEntry(keys: "Esc / ⌘W", description: CCXL10n.text("Exit select / close pin", zh: "退出选字 / 关闭贴图")),
        ]
    }

    public static var pinColorEntries: [ShortcutCheatSheetEntry] {
        [
            ShortcutCheatSheetEntry(keys: "Scroll / ⌘0", description: CCXL10n.text("Zoom / reset 100%", zh: "缩放 / 重置大小")),
            ShortcutCheatSheetEntry(keys: "⌥ + Scroll", description: CCXL10n.text("Adjust opacity", zh: "调节不透明度")),
            ShortcutCheatSheetEntry(keys: "R / H / V", description: CCXL10n.text("Rotate 90° / Flip", zh: "旋转 90° / 翻转")),
            ShortcutCheatSheetEntry(keys: "⇧⌘T", description: CCXL10n.text("Reopen closed pin", zh: "恢复刚关闭的贴图")),
            ShortcutCheatSheetEntry(keys: "⌘C / ⌘S", description: CCXL10n.text("Copy HEX / save PNG", zh: "拷贝色值 / 保存图片")),
            ShortcutCheatSheetEntry(keys: "Double-Click", description: CCXL10n.text("Toggle thumbnail", zh: "切换缩略图模式")),
            ShortcutCheatSheetEntry(keys: "Esc / ⌘W", description: CCXL10n.text("Close pin", zh: "关闭贴图")),
        ]
    }

    public init(title: String = CCXL10n.text("Keyboard Shortcuts", zh: "快捷键一览"), entries: [ShortcutCheatSheetEntry]) {
        self.titleText = title
        self.entries = entries
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
        setUpHierarchy()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override public func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override public func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let currentWindow = window, currentWindow !== newWindow {
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.willCloseNotification,
                object: currentWindow
            )
        }
        if newWindow == nil {
            announceDismissedIfNeeded()
        }
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let currentWindow = window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(hostWindowWillClose(_:)),
                name: NSWindow.willCloseNotification,
                object: currentWindow
            )
            if !isHiddenOrHasHiddenAncestor {
                announceShownIfNeeded()
            }
        } else {
            announceDismissedIfNeeded()
        }
    }

    override public func viewDidHide() {
        super.viewDidHide()
        announceDismissedIfNeeded()
    }

    override public func viewDidUnhide() {
        super.viewDidUnhide()
        if window != nil, !isHiddenOrHasHiddenAncestor {
            announceShownIfNeeded()
        }
    }

    @objc private func hostWindowWillClose(_ notification: Notification) {
        announceDismissedIfNeeded()
    }

    private func announceShownIfNeeded() {
        guard !hasAnnouncedVisible else { return }
        hasAnnouncedVisible = true
        let message = CCXL10n.text(
            "\(titleText) shown. Press question mark or Escape to close.",
            zh: "已显示\(titleText)，按 ? 或 Esc 关闭。"
        )
        postAccessibilityAnnouncement(message, priority: .medium)
    }

    private func announceDismissedIfNeeded() {
        guard hasAnnouncedVisible else { return }
        hasAnnouncedVisible = false
        let message = CCXL10n.text(
            "\(titleText) closed.",
            zh: "已关闭\(titleText)。"
        )
        postAccessibilityAnnouncement(message, priority: .medium)
    }

    private func postAccessibilityAnnouncement(_ message: String, priority: NSAccessibilityPriorityLevel) {
        onAnnouncementForTesting?(message, priority)
        let target: Any = (NSApp as Any?) ?? (window as Any?) ?? self
        NSAccessibility.post(
            element: target,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: priority.rawValue,
            ]
        )
    }

    private func setUpHierarchy() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false

        let contentHost = NSView()
        contentHost.autoresizingMask = [.width, .height]
        contentHost.addSubview(stack)

        let surface = CCXLiquidGlassSurface.makeBackgroundView(
            cornerRadius: 14,
            fallbackMaterial: .hudWindow,
            blendingMode: .withinWindow,
            fallbackBorderColor: NSColor.white.withAlphaComponent(0.18),
            fallbackBorderWidth: 0.75,
            tintColor: NSColor(white: 0.08, alpha: 0.72),
            contentView: contentHost
        )
        surface.appearance = NSAppearance(named: .darkAqua)
        surface.layer?.borderWidth = 0.75
        surface.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        surface.translatesAutoresizingMaskIntoConstraints = false
        surfaceViewForTesting = surface
        addSubview(surface)
        let contentContainer = contentHost

        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 12
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: titleText)
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .white
        headerRow.addArrangedSubview(titleLabel)

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerRow.addArrangedSubview(headerSpacer)

        let dismissBadge = NSTextField(labelWithString: CCXL10n.text("? / Esc to close", zh: "按 ? / Esc 关闭"))
        dismissBadge.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        dismissBadge.textColor = NSColor.white.withAlphaComponent(0.65)
        headerRow.addArrangedSubview(dismissBadge)

        stack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let separator = NSBox()
        separator.boxType = .separator
        separator.alphaValue = 0.35
        separator.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(separator)
        separator.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        var pills: [NSView] = []
        var descriptions: [NSTextField] = []
        pills.reserveCapacity(entries.count)
        descriptions.reserveCapacity(entries.count)

        for entry in entries {
            let (row, keyPill, descLabel) = Self.makeEntryRow(entry)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            pills.append(keyPill)
            descriptions.append(descLabel)
        }
        keyPillViews = pills
        descriptionLabels = descriptions

        // Equalize every left-hand keycap pill width so all descriptions align on one vertical column.
        if let firstPill = pills.first {
            NSLayoutConstraint.activate(
                pills.dropFirst().map { $0.widthAnchor.constraint(equalTo: firstPill.widthAnchor) }
            )
        }

        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor),
            surface.topAnchor.constraint(equalTo: topAnchor),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor),

            stack.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: contentContainer.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor, constant: -14),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 310),
        ])
    }

    private static func makeEntryRow(_ entry: ShortcutCheatSheetEntry) -> (row: NSView, keyPill: NSView, descLabel: NSTextField) {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false

        let keyPill = NSView()
        keyPill.wantsLayer = true
        keyPill.layer?.cornerRadius = 5
        keyPill.layer?.cornerCurve = .continuous
        keyPill.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        keyPill.layer?.borderWidth = 0.5
        keyPill.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        keyPill.translatesAutoresizingMaskIntoConstraints = false
        keyPill.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        keyPill.setContentCompressionResistancePriority(.required, for: .horizontal)

        let keyLabel = NSTextField(labelWithString: entry.keys)
        keyLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        keyLabel.textColor = .white
        keyLabel.alignment = .center
        keyLabel.translatesAutoresizingMaskIntoConstraints = false
        keyLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        keyPill.addSubview(keyLabel)

        NSLayoutConstraint.activate([
            keyLabel.leadingAnchor.constraint(equalTo: keyPill.leadingAnchor, constant: 6),
            keyLabel.trailingAnchor.constraint(equalTo: keyPill.trailingAnchor, constant: -6),
            keyLabel.topAnchor.constraint(equalTo: keyPill.topAnchor, constant: 2),
            keyLabel.bottomAnchor.constraint(equalTo: keyPill.bottomAnchor, constant: -2),
            keyPill.widthAnchor.constraint(greaterThanOrEqualToConstant: 84),
        ])

        let descLabel = NSTextField(labelWithString: entry.description)
        descLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        descLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        descLabel.lineBreakMode = .byTruncatingTail
        descLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        descLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addArrangedSubview(keyPill)
        row.addArrangedSubview(descLabel)
        return (row, keyPill, descLabel)
    }
}
