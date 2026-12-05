import AppKit
import CCXCore
import os

// MARK: - Event Monitors & NSWindowDelegate

extension MenuBarController: NSWindowDelegate {
    static func drainEventMonitors(from stateLock: OSAllocatedUnfairLock<EventMonitorState>) {
        let (monitors, observers) = stateLock.withLock { state -> (
            [UncheckedSendableBox<Any>],
            [UncheckedSendableBox<NSObjectProtocol>]
        ) in
            let monitors = [
                state.globalMouseMonitor,
                state.localMouseMonitor,
                state.localKeyMonitor,
            ].compactMap { $0 }
            let observers = [
                state.menuBeginObserver,
                state.menuEndObserver,
            ].compactMap { $0 }
            state.globalMouseMonitor = nil
            state.localMouseMonitor = nil
            state.localKeyMonitor = nil
            state.menuBeginObserver = nil
            state.menuEndObserver = nil
            return (monitors, observers)
        }
        for monitor in monitors {
            NSEvent.removeMonitor(monitor.value)
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer.value)
        }
    }

    func installEventMonitors() {
        removeEventMonitors()

        let menuBeginObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isTrackingContextMenu = true
            }
        }

        let menuEndObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isTrackingContextMenu = false
            }
        }

        let globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isTrackingContextMenu, let panel = self.panel, panel.isVisible else { return }
                let mouse = NSEvent.mouseLocation
                if let buttonFrame = self.statusItem.button?.window?.frame, buttonFrame.contains(mouse) {
                    return
                }
                self.hidePanel()
            }
        }

        let localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            let eventWindowNumber = event.windowNumber
            MainActor.assumeIsolated {
                guard let self, !self.isTrackingContextMenu, let panel = self.panel, panel.isVisible else { return }
                if eventWindowNumber != panel.windowNumber,
                   eventWindowNumber != self.statusItem.button?.window?.windowNumber {
                    self.hidePanel()
                }
            }
            return event
        }

        let localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function])
            let chars = event.charactersIgnoringModifiers?.lowercased()
            let consumed = MainActor.assumeIsolated {
                guard let self, !self.isTrackingContextMenu, let panel = self.panel, panel.isVisible else { return false }

                if keyCode == 53 {
                    self.hidePanel()
                    return true
                }

                if modifiers == [.command, .shift], chars == "t", self.pinManager.canReopenClosedPin {
                    self.hidePanel()
                    self.delegate?.menuBarRequestedReopenClosedPin()
                    return true
                }

                if modifiers == .command, let chars {
                    if chars == "w" {
                        self.hidePanel()
                        return true
                    }
                    if chars == "," {
                        self.invokePopoverAction {
                            self.delegate?.menuBarRequestedSettings()
                        }
                        return true
                    }
                    if chars == "v", self.recordingStatus == nil {
                        self.delegate?.menuBarRequestedPinFromClipboard()
                        return true
                    }
                    if chars == "q" {
                        self.hidePanel()
                        NSApp.terminate(nil)
                        return true
                    }
                }
                return false
            }
            return consumed ? nil : event
        }

        let boxedMenuBegin = UncheckedSendableBox(menuBeginObserver)
        let boxedMenuEnd = UncheckedSendableBox(menuEndObserver)
        let boxedGlobalMouse = globalMouseMonitor.map(UncheckedSendableBox.init)
        let boxedLocalMouse = localMouseMonitor.map(UncheckedSendableBox.init)
        let boxedLocalKey = localKeyMonitor.map(UncheckedSendableBox.init)

        eventMonitorState.withLock { state in
            state.menuBeginObserver = boxedMenuBegin
            state.menuEndObserver = boxedMenuEnd
            state.globalMouseMonitor = boxedGlobalMouse
            state.localMouseMonitor = boxedLocalMouse
            state.localKeyMonitor = boxedLocalKey
        }
    }

    func removeEventMonitors() {
        isTrackingContextMenu = false
        Self.drainEventMonitors(from: eventMonitorState)
    }

    func windowDidResignKey(_ notification: Notification) {
        if isTrackingContextMenu {
            return
        }
        if let type = NSApp.currentEvent?.type,
           type == .leftMouseDown || type == .rightMouseDown,
           statusButtonScreenFrame?.contains(NSEvent.mouseLocation) == true {
            return
        }
        hidePanel()
    }

    func windowWillClose(_ notification: Notification) {
        removeEventMonitors()
        statusItem.button?.highlight(false)
        onPanelVisibilityChanged?(false)
    }
}
