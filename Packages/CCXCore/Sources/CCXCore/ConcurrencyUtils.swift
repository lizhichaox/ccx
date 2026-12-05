import Foundation
import os

/// Thread-safe, idempotent cleanup container backed by `OSAllocatedUnfairLock`.
///
/// Replaces ad-hoc nonisolated teardown fields on `@MainActor` classes while remaining 100%
/// compatible with the macOS 15.0 deployment target. Registered actions execute at most once in
/// LIFO order when `drain()` is called explicitly or automatically in `deinit`.
public final class TeardownBag: Sendable {
    private let actions = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])

    public init() {}

    deinit {
        drain()
    }

    /// Registers a cleanup closure to run once on `drain()` or `deinit`.
    public func register(_ action: @escaping @Sendable () -> Void) {
        actions.withLock { $0.append(action) }
    }

    /// Registers a `@MainActor` cleanup closure. Runs synchronously when drained on the main
    /// thread and dispatches onto `DispatchQueue.main` when drained from a background thread.
    public func registerMainActor(_ action: @escaping @MainActor @Sendable () -> Void) {
        register {
            if Thread.isMainThread {
                MainActor.assumeIsolated(action)
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated(action)
                }
            }
        }
    }

    /// Atomically removes and runs all registered cleanup closures in LIFO order outside the lock.
    /// Idempotent and safe to invoke from any thread.
    public func drain() {
        let pending = actions.withLock { list -> [@Sendable () -> Void] in
            let current = list
            list.removeAll(keepingCapacity: false)
            return current
        }
        for action in pending.reversed() {
            action()
        }
    }
}

/// Minimal `@unchecked Sendable` transport wrapper for non-`Sendable` Apple framework objects
/// (such as `SCWindow`, `SCContentFilter`, `EventHotKeyRef`, or `DispatchWorkItem`) that cross
/// concurrency domains under explicit ownership or synchronization discipline.
public struct UncheckedSendableBox<Value>: @unchecked Sendable {
    public let value: Value

    public init(_ value: Value) {
        self.value = value
    }
}

private struct TimeoutRaceState<T: Sendable>: Sendable {
    var isResolved = false
    var continuation: CheckedContinuation<T?, Never>?
    var timerTask: Task<Void, Never>?
    var workTask: Task<Void, Never>?
}

/// Races `operation` against a hard wall-clock `timeout` and caller task cancellation.
///
/// Unlike structured task groups, this helper returns `nil` immediately when `timeout` elapses or
/// the caller is cancelled — cancelling the child operation cooperatively without blocking on an
/// uncooperative system call.
public func withTimeoutRace<T: Sendable>(
    timeout: Duration,
    operation: @escaping @Sendable () async -> T?
) async -> T? {
    if Task.isCancelled || timeout <= .zero {
        return nil
    }

    let state = OSAllocatedUnfairLock(initialState: TimeoutRaceState<T>())

    @Sendable func resolve(_ value: T?, cancelWork: Bool) {
        let pending = state.withLock { s -> (
            continuation: CheckedContinuation<T?, Never>?,
            timerTask: Task<Void, Never>?,
            workTask: Task<Void, Never>?
        ) in
            guard !s.isResolved else { return (nil, nil, nil) }
            s.isResolved = true
            let cont = s.continuation
            let timer = s.timerTask
            let work = s.workTask
            s.continuation = nil
            s.timerTask = nil
            s.workTask = nil
            return (cont, timer, work)
        }
        pending.timerTask?.cancel()
        if cancelWork {
            pending.workTask?.cancel()
        }
        pending.continuation?.resume(returning: value)
    }

    return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
            let alreadyResolved = state.withLock { s -> Bool in
                guard !s.isResolved else { return true }
                s.continuation = continuation
                return false
            }
            if alreadyResolved {
                continuation.resume(returning: nil)
                return
            }

            let timerTask = Task {
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                resolve(nil, cancelWork: true)
            }

            let workTask = Task {
                let result = await operation()
                resolve(result, cancelWork: false)
            }

            let tasksToCancel = state.withLock { s -> (Task<Void, Never>?, Task<Void, Never>?) in
                if s.isResolved {
                    return (timerTask, workTask)
                }
                s.timerTask = timerTask
                s.workTask = workTask
                return (nil, nil)
            }
            tasksToCancel.0?.cancel()
            tasksToCancel.1?.cancel()
        }
    } onCancel: {
        resolve(nil, cancelWork: true)
    }
}
