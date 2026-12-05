import AppKit
import CCXCore

/// Manages global Carbon hotkey bindings, recording pauses, conflict reporting, and silent retries.
@MainActor
final class AppHotKeyCoordinator {
    var onAction: ((CCXHotKeyAction) -> Void)?
    var onStateChanged: (() -> Void)?
    var onNotice: ((String, String) -> Void)?

    private let hotKeyManager: GlobalHotKeyManager
    private var hotKeyBindings: [CCXHotKeyAction: HotKeyCombo]
    private var isRecordingShortcut = false

    var currentSnipCombo: HotKeyCombo {
        hotKeyBindings[.snip] ?? .defaultSnip
    }

    var isSnipRegistered: Bool {
        hotKeyManager.isRegistered(.snip)
    }

    init(hotKeyManager: GlobalHotKeyManager = GlobalHotKeyManager()) {
        self.hotKeyManager = hotKeyManager
        var bindings: [CCXHotKeyAction: HotKeyCombo] = [:]
        for action in CCXHotKeyAction.allCases {
            if let combo = HotKeyPreferences.loadBinding(for: action) {
                bindings[action] = combo
            }
        }
        self.hotKeyBindings = bindings
        self.hotKeyManager.onAction = { [weak self] action in
            self?.onAction?(action)
        }
    }

    @discardableResult
    func registerInitialBindings() -> Bool {
        var snipHotKeyRegistered = false
        for action in CCXHotKeyAction.allCases {
            guard let combo = hotKeyBindings[action] else { continue }
            let ok = hotKeyManager.register(action, combo: combo)
            if action == .snip {
                snipHotKeyRegistered = ok
            }
        }
        return snipHotKeyRegistered
    }

    func unregisterAll() {
        hotKeyManager.unregisterAll()
    }

    func retryUnregisteredSilentlyIfNeeded() {
        guard !isRecordingShortcut else { return }
        var changed = false
        for (action, combo) in hotKeyBindings where !hotKeyManager.isRegistered(action) {
            if hotKeyManager.register(action, combo: combo) {
                changed = true
            }
        }
        if changed {
            onStateChanged?()
        }
    }

    func retryRegistration(for action: CCXHotKeyAction) -> Bool {
        guard let combo = hotKeyBindings[action] else { return false }
        let registered = hotKeyManager.register(action, combo: combo)
        onStateChanged?()
        if registered {
            onNotice?(
                CCXL10n.text(
                    "\(combo.displayString) Restored",
                    zh: "已恢复快捷键 \(combo.displayString)"
                ),
                "checkmark.circle.fill"
            )
        } else {
            onNotice?(
                CCXL10n.text(
                    "\(combo.displayString) Still In Use",
                    zh: "\(combo.displayString) 仍被其他应用占用"
                ),
                "exclamationmark.triangle"
            )
        }
        return registered
    }

    func beginShortcutRecording() {
        isRecordingShortcut = true
        hotKeyManager.unregisterAll()
    }

    func endShortcutRecording() {
        isRecordingShortcut = false
        ensureCurrentHotKeysRegistered()
    }

    func ensureCurrentHotKeysRegistered() {
        for (action, combo) in hotKeyBindings {
            if hotKeyManager.isRegistered(action), hotKeyManager.currentCombo(for: action) == combo {
                continue
            }
            _ = hotKeyManager.register(action, combo: combo)
        }
        onStateChanged?()
    }

    func changeHotKey(to candidate: HotKeyCombo?, for action: CCXHotKeyAction) -> HotKeyConflict? {
        guard let candidate else {
            guard action != .snip else { return nil }
            hotKeyManager.unregister(action)
            hotKeyBindings.removeValue(forKey: action)
            HotKeyPreferences.saveBinding(nil, for: action)
            if !isRecordingShortcut {
                onStateChanged?()
            }
            return nil
        }

        let normalized = candidate.normalized
        // Check against saved bindings directly because active hotkeys are temporarily unregistered during recording.
        if let conflictingAction = hotKeyBindings.first(where: { $0.key != action && $0.value == normalized })?.key {
            return .internalConflict(normalized, action: conflictingAction)
        }

        switch hotKeyManager.registerChecked(action, combo: normalized) {
        case .registered(let combo):
            hotKeyBindings[action] = combo
            HotKeyPreferences.saveBinding(combo, for: action)
            if !isRecordingShortcut {
                onStateChanged?()
            }
            onNotice?(
                CCXL10n.text("Shortcut Set to \(combo.displayString)", zh: "快捷键已设为 \(combo.displayString)"),
                "keyboard"
            )
            return nil
        case .conflict(let conflict):
            return conflict
        }
    }

    func resetSnipHotKey() -> HotKeyConflict? {
        if let conflictingAction = hotKeyBindings.first(where: { $0.key != .snip && $0.value == .defaultSnip })?.key {
            return .internalConflict(.defaultSnip, action: conflictingAction)
        }
        switch hotKeyManager.registerChecked(.snip, combo: .defaultSnip) {
        case .registered(let combo):
            hotKeyBindings[.snip] = combo
            HotKeyPreferences.saveBinding(combo, for: .snip)
            onStateChanged?()
            onNotice?(
                CCXL10n.text(
                    "Shortcut Reset to \(HotKeyCombo.defaultSnip.displayString)",
                    zh: "快捷键已重置为 \(HotKeyCombo.defaultSnip.displayString)"
                ),
                "arrow.counterclockwise"
            )
            return nil
        case .conflict(let conflict):
            return conflict
        }
    }

    func currentOptionalBindings() -> [CCXHotKeyAction: HotKeyCombo] {
        var result: [CCXHotKeyAction: HotKeyCombo] = [:]
        for action in CCXHotKeyAction.optionalActions {
            if let combo = hotKeyBindings[action] {
                result[action] = combo
            }
        }
        return result
    }

    func currentUnregisteredOptionalActions() -> Set<CCXHotKeyAction> {
        var result: Set<CCXHotKeyAction> = []
        for action in CCXHotKeyAction.optionalActions {
            if hotKeyBindings[action] != nil, !hotKeyManager.isRegistered(action) {
                result.insert(action)
            }
        }
        return result
    }
}
