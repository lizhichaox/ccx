import AppKit
import CCXCore
import Foundation
import os

/// Observable, periodically refreshed snapshot of CCX's TCC permissions,
/// shared by the onboarding and settings windows.
@MainActor
final class PermissionStatusModel: ObservableObject {
    private static let pendingScreenRecordingRelaunchKey = "CCXPendingScreenRecordingRelaunchCheck"

    private struct LifecycleState: Sendable {
        var pollTask: Task<Void, Never>?
        var activeObserver: UncheckedSendableBox<NSObjectProtocol>?
        var verifyScreenRecordingTask: Task<Void, Never>?
        var resetScreenRecordingTask: Task<Void, Never>?
        var allowScreenRecordingTask: Task<Void, Never>?
        var allowAccessibilityTask: Task<Void, Never>?
    }

    @Published private(set) var status: CCXPermissionStatus
    @Published private(set) var isCheckingScreenRecording = false
    @Published private(set) var isResettingScreenRecording = false
    @Published private(set) var mayHaveStaleScreenRecordingGrant = false

    private let statusProvider: @MainActor () -> CCXPermissionStatus
    private let verifyScreenRecordingLiveHandler: @MainActor () async -> Bool
    private let resetTCCPermissionHandler: @MainActor (CCXTCCService) async -> Bool
    private let requestScreenRecordingHandler: @MainActor () -> Void
    private let requestAccessibilityHandler: @MainActor (Bool) -> Void
    private let openScreenRecordingSettingsHandler: @MainActor () -> Void
    private let openAccessibilitySettingsHandler: @MainActor () -> Void
    private let openMicrophoneSettingsHandler: @MainActor () -> Void
    private let pollInterval: Duration
    private let settingsOpenDelay: Duration

    private var pollingConsumers: Set<ObjectIdentifier> = []
    private var isPollingEnabled: Bool { !pollingConsumers.isEmpty }
    private var verifyTaskGeneration: UInt64 = 0
    private var resetTaskGeneration: UInt64 = 0
    private var allowScreenRecordingTaskGeneration: UInt64 = 0
    private var allowAccessibilityTaskGeneration: UInt64 = 0

    private let lifecycleState = OSAllocatedUnfairLock(initialState: LifecycleState())
    private let teardownBag = TeardownBag()

    var activePollingConsumerCount: Int { pollingConsumers.count }

    var hasActivePollTask: Bool {
        lifecycleState.withLock { $0.pollTask != nil }
    }

    var hasActiveObserver: Bool {
        lifecycleState.withLock { $0.activeObserver != nil }
    }

    var hasActiveActionTasks: Bool {
        lifecycleState.withLock { state in
            state.verifyScreenRecordingTask != nil
                || state.resetScreenRecordingTask != nil
                || state.allowScreenRecordingTask != nil
                || state.allowAccessibilityTask != nil
        }
    }

    init(
        statusProvider: @escaping @MainActor () -> CCXPermissionStatus = { PermissionManager.currentStatus() },
        verifyScreenRecordingLiveHandler: @escaping @MainActor () async -> Bool = { await PermissionManager.verifyScreenRecordingLive() },
        resetTCCPermissionHandler: @escaping @MainActor (CCXTCCService) async -> Bool = { await PermissionManager.resetTCCPermission($0) },
        requestScreenRecordingHandler: @escaping @MainActor () -> Void = { PermissionManager.requestScreenRecording() },
        requestAccessibilityHandler: @escaping @MainActor (Bool) -> Void = { PermissionManager.requestAccessibility(prompt: $0) },
        openScreenRecordingSettingsHandler: @escaping @MainActor () -> Void = { PermissionManager.openScreenRecordingSettings() },
        openAccessibilitySettingsHandler: @escaping @MainActor () -> Void = { PermissionManager.openAccessibilitySettings() },
        openMicrophoneSettingsHandler: @escaping @MainActor () -> Void = { PermissionManager.openMicrophoneSettings() },
        pollInterval: Duration = .milliseconds(1_500),
        settingsOpenDelay: Duration = .milliseconds(150)
    ) {
        self.statusProvider = statusProvider
        self.verifyScreenRecordingLiveHandler = verifyScreenRecordingLiveHandler
        self.resetTCCPermissionHandler = resetTCCPermissionHandler
        self.requestScreenRecordingHandler = requestScreenRecordingHandler
        self.requestAccessibilityHandler = requestAccessibilityHandler
        self.openScreenRecordingSettingsHandler = openScreenRecordingSettingsHandler
        self.openAccessibilitySettingsHandler = openAccessibilitySettingsHandler
        self.openMicrophoneSettingsHandler = openMicrophoneSettingsHandler
        self.pollInterval = pollInterval
        self.settingsOpenDelay = settingsOpenDelay
        self.status = statusProvider()

        let lifecycleState = self.lifecycleState
        teardownBag.register {
            let (tasks, observer) = lifecycleState.withLock { state -> (
                [Task<Void, Never>],
                UncheckedSendableBox<NSObjectProtocol>?
            ) in
                let tasks = [
                    state.pollTask,
                    state.verifyScreenRecordingTask,
                    state.resetScreenRecordingTask,
                    state.allowScreenRecordingTask,
                    state.allowAccessibilityTask,
                ].compactMap { $0 }
                state.pollTask = nil
                state.verifyScreenRecordingTask = nil
                state.resetScreenRecordingTask = nil
                state.allowScreenRecordingTask = nil
                state.allowAccessibilityTask = nil
                let obs = state.activeObserver
                state.activeObserver = nil
                return (tasks, obs)
            }
            for task in tasks {
                task.cancel()
            }
            if let observer {
                NotificationCenter.default.removeObserver(observer.value)
            }
        }
    }

    static func markPendingScreenRecordingRelaunch(userDefaults: UserDefaults = .standard) {
        userDefaults.set(true, forKey: pendingScreenRecordingRelaunchKey)
    }

    static func consumePendingScreenRecordingRelaunch(userDefaults: UserDefaults = .standard) -> Bool {
        guard userDefaults.bool(forKey: pendingScreenRecordingRelaunchKey) else { return false }
        userDefaults.removeObject(forKey: pendingScreenRecordingRelaunchKey)
        return true
    }

    func markSuspectedStaleScreenRecordingGrant() {
        if !status.screenRecording {
            mayHaveStaleScreenRecordingGrant = true
        }
    }

    private var needsPeriodicPolling: Bool {
        !status.screenRecording || !status.accessibility
    }

    func refresh() {
        let latest = statusProvider()
        if latest != status {
            status = latest
        }
        if status.screenRecording && mayHaveStaleScreenRecordingGrant {
            mayHaveStaleScreenRecordingGrant = false
        }
        if isPollingEnabled {
            if needsPeriodicPolling && !hasActivePollTask {
                schedulePollLoop()
            } else if !needsPeriodicPolling {
                cancelPollTask()
            }
        }
    }

    /// Polls periodically only while required permissions are still missing, pausing
    /// once granted and refreshing immediately whenever the user switches back to CCX.
    func startPolling() {
        startPolling(consumerID: ObjectIdentifier(self))
    }

    /// Starts shared polling for `consumer` (reference-counted across open windows).
    func startPolling(for consumer: AnyObject) {
        startPolling(consumerID: ObjectIdentifier(consumer))
    }

    private func startPolling(consumerID: ObjectIdentifier) {
        pollingConsumers.insert(consumerID)
        refresh()

        if !hasActiveObserver {
            let observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refresh()
                }
            }
            let boxedObserver = UncheckedSendableBox(observer)
            lifecycleState.withLock { $0.activeObserver = boxedObserver }
        }
    }

    private func schedulePollLoop() {
        cancelPollTask()
        let interval = pollInterval
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { break }
                self.refresh()
                if !self.needsPeriodicPolling {
                    self.lifecycleState.withLock { $0.pollTask = nil }
                    break
                }
            }
        }
        lifecycleState.withLock { $0.pollTask = task }
    }

    private func cancelPollTask() {
        let existing = lifecycleState.withLock { state -> Task<Void, Never>? in
            let current = state.pollTask
            state.pollTask = nil
            return current
        }
        existing?.cancel()
    }

    private func cancelAllActionTasks() {
        verifyTaskGeneration &+= 1
        resetTaskGeneration &+= 1
        allowScreenRecordingTaskGeneration &+= 1
        allowAccessibilityTaskGeneration &+= 1

        let tasks = lifecycleState.withLock { state -> [Task<Void, Never>] in
            let list = [
                state.verifyScreenRecordingTask,
                state.resetScreenRecordingTask,
                state.allowScreenRecordingTask,
                state.allowAccessibilityTask,
            ].compactMap { $0 }
            state.verifyScreenRecordingTask = nil
            state.resetScreenRecordingTask = nil
            state.allowScreenRecordingTask = nil
            state.allowAccessibilityTask = nil
            return list
        }
        for task in tasks {
            task.cancel()
        }
        isCheckingScreenRecording = false
        isResettingScreenRecording = false
    }

    func stopPolling() {
        stopPolling(consumerID: ObjectIdentifier(self))
    }

    /// Stops shared polling for `consumer`, cancelling timers and in-flight permission tasks
    /// once no consumers remain.
    func stopPolling(for consumer: AnyObject) {
        stopPolling(consumerID: ObjectIdentifier(consumer))
    }

    func stopPolling(consumerID: ObjectIdentifier) {
        pollingConsumers.remove(consumerID)
        guard pollingConsumers.isEmpty else { return }
        cancelPollTask()
        cancelAllActionTasks()
        let observer = lifecycleState.withLock { state -> UncheckedSendableBox<NSObjectProtocol>? in
            let current = state.activeObserver
            state.activeObserver = nil
            return current
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer.value)
        }
    }

    func requestScreenRecording() {
        requestScreenRecordingHandler()
        refresh()
    }

    func requestAccessibility() {
        requestAccessibilityHandler(true)
        refresh()
    }

    /// Probes ScreenCaptureKit directly and refreshes published permission state.
    func verifyScreenRecordingLive() {
        guard !isCheckingScreenRecording, !isResettingScreenRecording else { return }
        isCheckingScreenRecording = true
        verifyTaskGeneration &+= 1
        let generation = verifyTaskGeneration
        let verifyHandler = verifyScreenRecordingLiveHandler
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.verifyTaskGeneration == generation {
                    self.isCheckingScreenRecording = false
                    self.lifecycleState.withLock { $0.verifyScreenRecordingTask = nil }
                }
            }
            let granted = await verifyHandler()
            guard !Task.isCancelled, let self, self.verifyTaskGeneration == generation else { return }
            self.refresh()
            if !granted {
                self.mayHaveStaleScreenRecordingGrant = true
            }
        }
        let previous = lifecycleState.withLock { state -> Task<Void, Never>? in
            let old = state.verifyScreenRecordingTask
            state.verifyScreenRecordingTask = task
            return old
        }
        previous?.cancel()
    }

    /// Resets CCX's stale Screen Recording TCC record (plus ungranted Accessibility if needed)
    /// and re-opens System Settings so macOS writes a fresh signature entry.
    func resetAndReopenScreenRecording(onComplete: (@MainActor (Bool) -> Void)? = nil) {
        guard !isResettingScreenRecording, !isCheckingScreenRecording else { return }
        isResettingScreenRecording = true
        resetTaskGeneration &+= 1
        let generation = resetTaskGeneration
        let delay = settingsOpenDelay
        let resetHandler = resetTCCPermissionHandler
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.resetTaskGeneration == generation {
                    self.isResettingScreenRecording = false
                    self.lifecycleState.withLock { $0.resetScreenRecordingTask = nil }
                }
            }
            let screenResetOK = await resetHandler(.screenCapture)
            guard !Task.isCancelled else { return }
            let shouldResetAccessibility: Bool? = {
                guard let self, self.resetTaskGeneration == generation else { return nil }
                return !self.status.accessibility
            }()
            guard let shouldResetAccessibility else { return }
            if shouldResetAccessibility {
                _ = await resetHandler(.accessibility)
                guard !Task.isCancelled else { return }
            }
            let shouldSleepForPrompt: Bool = {
                guard let self, self.resetTaskGeneration == generation else { return false }
                self.refresh()
                if screenResetOK {
                    self.mayHaveStaleScreenRecordingGrant = false
                    self.requestScreenRecordingHandler()
                    return true
                }
                return false
            }()
            if shouldSleepForPrompt {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, self.resetTaskGeneration == generation else { return }
            self.openScreenRecordingSettingsHandler()
            onComplete?(screenResetOK)
        }
        let previous = lifecycleState.withLock { state -> Task<Void, Never>? in
            let old = state.resetScreenRecordingTask
            state.resetScreenRecordingTask = task
            return old
        }
        previous?.cancel()
    }

    /// Verifies live ScreenCaptureKit access first, then triggers the native prompt
    /// and opens System Settings only if access is still not granted.
    func allowScreenRecording() {
        guard !isCheckingScreenRecording, !isResettingScreenRecording else { return }
        isCheckingScreenRecording = true
        allowScreenRecordingTaskGeneration &+= 1
        let generation = allowScreenRecordingTaskGeneration
        let delay = settingsOpenDelay
        let verifyHandler = verifyScreenRecordingLiveHandler
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.allowScreenRecordingTaskGeneration == generation {
                    self.isCheckingScreenRecording = false
                    self.lifecycleState.withLock { $0.allowScreenRecordingTask = nil }
                }
            }
            let liveGranted = await verifyHandler()
            guard !Task.isCancelled else { return }
            let needsSettingsOpen: Bool = {
                guard let self, self.allowScreenRecordingTaskGeneration == generation else { return false }
                self.refresh()
                if !liveGranted {
                    self.requestScreenRecordingHandler()
                    return true
                }
                return false
            }()
            guard needsSettingsOpen else { return }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.allowScreenRecordingTaskGeneration == generation else { return }
            self.openScreenRecordingSettingsHandler()
        }
        let previous = lifecycleState.withLock { state -> Task<Void, Never>? in
            let old = state.allowScreenRecordingTask
            state.allowScreenRecordingTask = task
            return old
        }
        previous?.cancel()
    }

    /// Triggers the native Accessibility prompt and opens System Settings
    /// directly when access is still not granted.
    func allowAccessibility() {
        requestAccessibilityHandler(true)
        refresh()
        if !status.accessibility {
            allowAccessibilityTaskGeneration &+= 1
            let generation = allowAccessibilityTaskGeneration
            let delay = settingsOpenDelay
            let task = Task { @MainActor [weak self] in
                defer {
                    if let self, self.allowAccessibilityTaskGeneration == generation {
                        self.lifecycleState.withLock { $0.allowAccessibilityTask = nil }
                    }
                }
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, self.allowAccessibilityTaskGeneration == generation else { return }
                self.openAccessibilitySettingsHandler()
            }
            let previous = lifecycleState.withLock { state -> Task<Void, Never>? in
                let old = state.allowAccessibilityTask
                state.allowAccessibilityTask = task
                return old
            }
            previous?.cancel()
        }
    }

    func openScreenRecordingSettings() {
        openScreenRecordingSettingsHandler()
    }

    func openAccessibilitySettings() {
        openAccessibilitySettingsHandler()
    }

    func openMicrophoneSettings() {
        openMicrophoneSettingsHandler()
    }
}
