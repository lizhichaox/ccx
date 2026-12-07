import ApplicationServices
import CCXCore
import CoreGraphics
import Foundation
import os

/// Serial, coalescing, throttled `AXUIElementCopyElementAtPosition` worker.
///
/// Pending work and cancellation state are lock-protected so 120Hz `enqueue` calls overwrite in O(1)
/// without piling closures on `queue`, and `cancelPending()` invalidates in-flight IPC immediately.
final class AXQueryWorker: Sendable {
    struct WindowTarget: Sendable, Equatable {
        let windowID: CGWindowID
        let pid: pid_t
        let containerFrame: CGRect
    }

    struct Request: Sendable {
        let point: CGPoint
        let primaryScreenHeight: CGFloat
        let targetWindow: WindowTarget?
        let overlayFallback: WindowTarget?
    }

    struct QueryResult: Sendable {
        let rect: CGRect?
        let isOverlay: Bool
        let timedOut: Bool
    }

    private struct PendingWork {
        let request: Request
        let generation: UInt64
        let completion: @MainActor @Sendable (CGRect?, CGPoint, Bool) -> Void
    }

    private struct State: Sendable {
        var pending: PendingWork?
        var isDraining = false
        var scheduledWorkItem: UncheckedSendableBox<DispatchWorkItem>?
        var scheduledToken: UInt64 = 0
        var scheduledWakeUptime: TimeInterval = 0
        var lastQueryEndTime: TimeInterval = 0
        var cancelGeneration: UInt64 = 0
        var lastTargetWindowID: CGWindowID?
        var lastOverlayWindowID: CGWindowID?
        var consecutiveTimeoutsByPID: [pid_t: Int] = [:]
        var cooldownUntilByPID: [pid_t: TimeInterval] = [:]
        var consecutiveSlowQueriesByPID: [pid_t: Int] = [:]
        var lastSlowQueryDurationByPID: [pid_t: TimeInterval] = [:]
    }

    /// Minimum interval between AX queries (~30 Hz).
    static let minimumInterval: TimeInterval = 1.0 / 30.0
    /// AX messaging timeout; slow apps (Chromium/Electron) fall back to Tier 1 window bounds.
    static let messagingTimeout: Float = 0.04
    /// Hard wall-clock budget for one live Tier 2 AX query across all ancestor hops.
    static let perQueryBudget: TimeInterval = 0.06
    /// Non-timeout query duration at or above which adaptive per-PID pacing kicks in (65% of budget).
    static let slowQueryLatencyThreshold: TimeInterval = perQueryBudget * 0.65
    /// Upper bound on adaptive inter-query spacing for consistently slow PIDs.
    static let maxSlowPacingInterval: TimeInterval = 0.28
    private static let maxTrackedPIDs = 64

    struct UptimeClock: Sendable {
        let now: @Sendable () -> TimeInterval

        static let system = UptimeClock { ProcessInfo.processInfo.systemUptime }
    }

    private let queue = DispatchQueue(label: "com.lizhichaox.ccx.ax-detector", qos: .userInteractive)
    private let excludedPID: pid_t
    private let minimumInterval: TimeInterval
    private let slowQueryThreshold: TimeInterval
    private let clock: UptimeClock
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let customQueryHandler: (@Sendable (Request, @Sendable () -> Bool) -> QueryResult)?

    init(
        excludedPID: pid_t,
        minimumInterval: TimeInterval = AXQueryWorker.minimumInterval,
        slowQueryThreshold: TimeInterval = AXQueryWorker.slowQueryLatencyThreshold,
        clock: UptimeClock = .system,
        queryHandler: (@Sendable (Request, @Sendable () -> Bool) -> QueryResult)? = nil
    ) {
        self.excludedPID = excludedPID
        self.minimumInterval = minimumInterval
        self.slowQueryThreshold = slowQueryThreshold
        self.clock = clock
        self.customQueryHandler = queryHandler
    }

    deinit {
        let oldItem = state.withLock { s -> UncheckedSendableBox<DispatchWorkItem>? in
            s.cancelGeneration &+= 1
            s.pending = nil
            let existing = s.scheduledWorkItem
            s.scheduledWorkItem = nil
            return existing
        }
        oldItem?.value.cancel()
    }

    func enqueue(_ request: Request, completion: @escaping @MainActor @Sendable (CGRect?, CGPoint, Bool) -> Void) {
        guard request.point.x.isFinite,
              request.point.y.isFinite,
              abs(request.point.x) <= SmartElementDetector.maxCoordinateMagnitude,
              abs(request.point.y) <= SmartElementDetector.maxCoordinateMagnitude
        else { return }
        let scheduled: (item: UncheckedSendableBox<DispatchWorkItem>, delay: TimeInterval, oldItem: UncheckedSendableBox<DispatchWorkItem>?)? = state.withLock { state in
            let nextTargetID = request.targetWindow?.windowID
            let nextOverlayID = request.overlayFallback?.windowID
            if state.lastTargetWindowID != nextTargetID || state.lastOverlayWindowID != nextOverlayID {
                // Target switched: invalidate any in-flight IPC from the previous window/overlay.
                // Per-PID timeout tracking is intentionally preserved across sibling windows of the same hung PID.
                state.cancelGeneration &+= 1
                state.lastTargetWindowID = nextTargetID
                state.lastOverlayWindowID = nextOverlayID
            }
            state.pending = PendingWork(
                request: request,
                generation: state.cancelGeneration,
                completion: completion
            )
            guard !state.isDraining else { return nil }
            let now = clock.now()
            let delay = computeDelayLocked(state, for: request, now: now)
            let desiredWake = now + delay
            if let existing = state.scheduledWorkItem {
                // Reschedule promptly when switching from a cooled-down hung PID to a responsive PID.
                guard desiredWake + 0.005 < state.scheduledWakeUptime else { return nil }
                state.scheduledToken &+= 1
                let token = state.scheduledToken
                let item = UncheckedSendableBox(DispatchWorkItem { [weak self] in self?.drain(token: token) })
                state.scheduledWorkItem = item
                state.scheduledWakeUptime = desiredWake
                return (item, delay, existing)
            }
            state.scheduledToken &+= 1
            let token = state.scheduledToken
            let item = UncheckedSendableBox(DispatchWorkItem { [weak self] in self?.drain(token: token) })
            state.scheduledWorkItem = item
            state.scheduledWakeUptime = desiredWake
            return (item, delay, nil)
        }

        if let scheduled {
            scheduled.oldItem?.value.cancel()
            dispatchDrain(scheduled.item.value, after: scheduled.delay)
        }
    }

    func cancelPending() {
        let oldItem: UncheckedSendableBox<DispatchWorkItem>? = state.withLock { state in
            state.cancelGeneration &+= 1
            state.pending = nil
            state.lastTargetWindowID = nil
            state.lastOverlayWindowID = nil
            state.scheduledToken &+= 1
            let existing = state.scheduledWorkItem
            state.scheduledWorkItem = nil
            state.scheduledWakeUptime = 0
            return existing
        }
        oldItem?.value.cancel()
    }

    private static func primaryPID(for request: Request) -> pid_t? {
        request.overlayFallback?.pid ?? request.targetWindow?.pid
    }

    private func effectiveIntervalLocked(_ state: State, for pid: pid_t?) -> TimeInterval {
        let pidTimeouts = pid.flatMap { state.consecutiveTimeoutsByPID[$0] } ?? 0
        let timeoutMultiplier = pidTimeouts > 0
            ? min(Double(1 << min(pidTimeouts, 2)), 4.0)
            : 1.0
        var effectiveInterval = min(0.15, minimumInterval * timeoutMultiplier)

        if let pid, let slowCount = state.consecutiveSlowQueriesByPID[pid], slowCount >= 2 {
            let lastSlowDuration = state.lastSlowQueryDurationByPID[pid] ?? slowQueryThreshold
            let slowMultiplier = min(Double(slowCount) * 1.5, 6.0)
            let slowPacedInterval = min(
                Self.maxSlowPacingInterval,
                max(minimumInterval, lastSlowDuration) * slowMultiplier
            )
            effectiveInterval = max(effectiveInterval, slowPacedInterval)
        }
        return effectiveInterval
    }

    private func computeDelayLocked(_ state: State, for request: Request?, now: TimeInterval) -> TimeInterval {
        let pid = request.flatMap(Self.primaryPID(for:))
        let effectiveInterval = effectiveIntervalLocked(state, for: pid)
        let elapsed = now - state.lastQueryEndTime
        var delay = max(0, effectiveInterval - elapsed)
        if let pid, let cooldownUntil = state.cooldownUntilByPID[pid], cooldownUntil > now {
            delay = max(delay, cooldownUntil - now)
        }
        return delay
    }

    private func dispatchDrain(_ item: DispatchWorkItem, after delay: TimeInterval) {
        if delay <= 0 {
            queue.async(execute: item)
        } else {
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func drain(token: UInt64) {
        let popped: PendingWork? = state.withLock { state in
            guard token == state.scheduledToken else { return nil }
            state.scheduledWorkItem = nil
            state.scheduledWakeUptime = 0
            guard let work = state.pending else { return nil }
            state.pending = nil
            if work.generation != state.cancelGeneration {
                return nil
            }
            state.isDraining = true
            return work
        }
        guard let work = popped else { return }

        let workGen = work.generation
        let isCancelled: @Sendable () -> Bool = { [state] in
            state.withLock { $0.cancelGeneration != workGen }
        }

        let queryStart = clock.now()
        let result: QueryResult
        if let customQueryHandler {
            result = customQueryHandler(work.request, isCancelled)
        } else {
            result = performQuery(work.request, isCancelled: isCancelled)
        }

        let (shouldDeliver, nextSchedule): (Bool, (item: UncheckedSendableBox<DispatchWorkItem>, delay: TimeInterval)?) = state.withLock { state in
            state.isDraining = false
            // Stamp end-time after IPC completes so slow apps get real cooldown instead of 100% saturation.
            let now = clock.now()
            let queryDuration = max(0, now - queryStart)
            state.lastQueryEndTime = now
            let stillValid = state.cancelGeneration == workGen
            if let pid = Self.primaryPID(for: work.request) {
                if result.timedOut {
                    let count = min((state.consecutiveTimeoutsByPID[pid] ?? 0) + 1, 4)
                    state.consecutiveTimeoutsByPID[pid] = count
                    if count >= 3 {
                        state.cooldownUntilByPID[pid] = now + min(0.5, 0.15 * Double(count - 1))
                    }
                    if state.consecutiveTimeoutsByPID.count > Self.maxTrackedPIDs {
                        state.consecutiveTimeoutsByPID.removeAll()
                        state.cooldownUntilByPID.removeAll()
                        state.consecutiveTimeoutsByPID[pid] = count
                    }
                } else {
                    if stillValid {
                        state.consecutiveTimeoutsByPID.removeValue(forKey: pid)
                        state.cooldownUntilByPID.removeValue(forKey: pid)
                    }
                    if queryDuration >= slowQueryThreshold {
                        let slowCount = min((state.consecutiveSlowQueriesByPID[pid] ?? 0) + 1, 4)
                        state.consecutiveSlowQueriesByPID[pid] = slowCount
                        state.lastSlowQueryDurationByPID[pid] = queryDuration
                        if state.consecutiveSlowQueriesByPID.count > Self.maxTrackedPIDs {
                            state.consecutiveSlowQueriesByPID.removeAll()
                            state.lastSlowQueryDurationByPID.removeAll()
                            state.consecutiveSlowQueriesByPID[pid] = slowCount
                            state.lastSlowQueryDurationByPID[pid] = queryDuration
                        }
                    } else if stillValid {
                        state.consecutiveSlowQueriesByPID.removeValue(forKey: pid)
                        state.lastSlowQueryDurationByPID.removeValue(forKey: pid)
                    }
                }
            }

            let hasNewerPending = state.pending != nil

            let scheduled: (item: UncheckedSendableBox<DispatchWorkItem>, delay: TimeInterval)?
            if hasNewerPending, state.scheduledWorkItem == nil {
                let delay = computeDelayLocked(state, for: state.pending?.request, now: now)
                state.scheduledToken &+= 1
                let nextToken = state.scheduledToken
                let item = UncheckedSendableBox(DispatchWorkItem { [weak self] in self?.drain(token: nextToken) })
                state.scheduledWorkItem = item
                state.scheduledWakeUptime = now + delay
                scheduled = (item, delay)
            } else {
                scheduled = nil
            }

            // Drop cancelled results and suppress stale `nil` when a newer query is already queued.
            let deliver = stillValid && !(result.rect == nil && hasNewerPending)
            return (deliver, scheduled)
        }

        if shouldDeliver {
            let point = work.request.point
            let completion = work.completion
            let stateLock = self.state
            let rect = result.rect
            let isOverlay = result.isOverlay
            DispatchQueue.main.async {
                let validOnMain = stateLock.withLock { $0.cancelGeneration == workGen }
                guard validOnMain else { return }
                MainActor.assumeIsolated { completion(rect, point, isOverlay) }
            }
        }

        if let nextSchedule {
            dispatchDrain(nextSchedule.item.value, after: nextSchedule.delay)
        }
    }

    private func performQuery(_ request: Request, isCancelled: () -> Bool) -> QueryResult {
        var sawTimeout = false
        let deadline = ProcessInfo.processInfo.systemUptime + Self.perQueryBudget

        if let overlay = request.overlayFallback, overlay.pid != excludedPID {
            guard !isCancelled() else { return QueryResult(rect: nil, isOverlay: false, timedOut: false) }
            let appElement = AXUIElementCreateApplication(overlay.pid)
            AXUIElementSetMessagingTimeout(appElement, Self.messagingTimeout)
            if let cardRect = AXElementReader.probeCardAtPosition(
                appElement: appElement,
                ownerPID: overlay.pid,
                globalPoint: request.point,
                primaryScreenHeight: request.primaryScreenHeight,
                windowFrame: overlay.containerFrame,
                timeout: Self.messagingTimeout,
                deadline: deadline,
                isCancelled: isCancelled,
                timedOut: &sawTimeout
            ) {
                return QueryResult(rect: cardRect, isOverlay: true, timedOut: sawTimeout)
            }
        }

        if let target = request.targetWindow, target.pid != excludedPID {
            guard !isCancelled(), ProcessInfo.processInfo.systemUptime < deadline else {
                return QueryResult(rect: nil, isOverlay: false, timedOut: sawTimeout)
            }
            let rect = queryRefinedElement(
                at: request.point,
                target: target,
                primaryScreenHeight: request.primaryScreenHeight,
                deadline: deadline,
                isCancelled: isCancelled,
                timedOut: &sawTimeout
            )
            return QueryResult(rect: rect, isOverlay: false, timedOut: sawTimeout)
        }

        return QueryResult(rect: nil, isOverlay: false, timedOut: sawTimeout)
    }

    private func queryRefinedElement(
        at point: CGPoint,
        target: WindowTarget,
        primaryScreenHeight: CGFloat,
        deadline: TimeInterval,
        isCancelled: () -> Bool,
        timedOut: inout Bool
    ) -> CGRect? {
        let quartzPoint = CoordinateConverter.appKitToQuartz(point, primaryScreenHeight: primaryScreenHeight)
        guard quartzPoint.x.isFinite, quartzPoint.y.isFinite,
              abs(quartzPoint.x) <= SmartElementDetector.maxCoordinateMagnitude,
              abs(quartzPoint.y) <= SmartElementDetector.maxCoordinateMagnitude
        else { return nil }
        // Query the underlying app directly so CCX's own full-screen overlay panel does not shadow it.
        let appElement = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(appElement, Self.messagingTimeout)

        var element: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(appElement, Float(quartzPoint.x), Float(quartzPoint.y), &element)
        if status == .cannotComplete {
            timedOut = true
            return nil
        }
        guard status == .success, let element else { return nil }

        var chain: [AXAncestorInfo] = []
        chain.reserveCapacity(6)
        var current: AXUIElement? = element
        var sawScrollArea = false

        for hop in 0..<6 {
            guard let node = current, !isCancelled() else { break }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                timedOut = true
                break
            }
            let attrs = AXElementReader.readLightAttributesWithParent(
                node,
                primaryScreenHeight: primaryScreenHeight,
                timeout: Self.messagingTimeout,
                deadline: deadline,
                isCancelled: isCancelled
            )
            if attrs.timedOut {
                timedOut = true
                break
            }
            if attrs.role == "AXApplication" { break }
            chain.append(AXAncestorInfo(
                pid: attrs.pid,
                role: attrs.role,
                subrole: nil,
                identifier: nil,
                roleDescription: nil,
                frame: attrs.frame ?? .zero
            ))
            if attrs.role == "AXWindow" { break }
            if attrs.role == "AXScrollArea" {
                sawScrollArea = true
                if hop >= 2 { break }
            }
            guard let next = attrs.parent, !CFEqual(next, node) else { break }
            current = next
            if hop >= 3 && sawScrollArea { break }
        }

        guard !isCancelled() else { return nil }
        return SmartElementDetector.selectRefinedElementRect(
            from: chain,
            at: point,
            containerFrame: target.containerFrame
        )
    }

    internal func timeoutCountForTesting(pid: pid_t) -> Int {
        state.withLock { $0.consecutiveTimeoutsByPID[pid] ?? 0 }
    }

    internal func slowQueryCountForTesting(pid: pid_t) -> Int {
        state.withLock { $0.consecutiveSlowQueriesByPID[pid] ?? 0 }
    }

    internal func effectiveIntervalForTesting(pid: pid_t) -> TimeInterval {
        state.withLock { effectiveIntervalLocked($0, for: pid) }
    }
}
