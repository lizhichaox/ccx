import ApplicationServices
import CoreGraphics
import Foundation

/// Pre-captures individual cards from composite system overlays (such as Notification Center)
/// under a strict wall-clock and node-visit budget before presenting snip overlays.
enum AXOverlayCardExtractor {
    private static let totalBudgetSeconds: TimeInterval = 0.14
    private static let perCallTimeout: Float = 0.04
    private static let maxDepth = 18
    private static let maxVisitedNodes = 350

    static func extractCards(
        for overlays: [OverlayWindowEntry],
        primaryScreenHeight: CGFloat,
        isRightToLeft: Bool,
        isCancelled: () -> Bool
    ) -> [CGWindowID: OverlayExtractionResult] {
        guard !overlays.isEmpty else { return [:] }
        let start = ProcessInfo.processInfo.systemUptime
        let globalDeadline = start + totalBudgetSeconds
        var results: [CGWindowID: OverlayExtractionResult] = [:]
        var cachedWindowsByPID: [pid_t: (app: AXUIElement, windows: [AXUIElement], timedOut: Bool)] = [:]

        for (index, entry) in overlays.enumerated() {
            guard !isCancelled(), ProcessInfo.processInfo.systemUptime < globalDeadline else { break }

            // Allocate a fair share of the remaining budget so one empty overlay cannot starve siblings.
            let remainingCount = overlays.count - index
            let remainingBudget = globalDeadline - ProcessInfo.processInfo.systemUptime
            let overlayDeadline = min(
                globalDeadline,
                ProcessInfo.processInfo.systemUptime + max(remainingBudget / Double(remainingCount), 0.05)
            )

            let pid = entry.window.ownerPID
            let appEntry: (app: AXUIElement, windows: [AXUIElement], timedOut: Bool)
            if let cached = cachedWindowsByPID[pid] {
                appEntry = cached
            } else {
                let appElement = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appElement, perCallTimeout)
                var readTimedOut = false
                let axWindows = AXElementReader.readWindows(
                    of: appElement,
                    deadline: overlayDeadline,
                    isCancelled: isCancelled,
                    timedOut: &readTimedOut
                )
                appEntry = (appElement, axWindows, readTimedOut)
                cachedWindowsByPID[pid] = appEntry
            }

            let extracted = extractCards(
                for: entry.window,
                appElement: appEntry.app,
                axWindows: appEntry.windows,
                initialTimedOut: appEntry.timedOut,
                primaryScreenHeight: primaryScreenHeight,
                isRightToLeft: isRightToLeft,
                deadline: overlayDeadline,
                isCancelled: isCancelled
            )
            results[entry.window.windowID] = extracted
        }
        return results
    }

    private static func extractCards(
        for window: DetectedWindow,
        appElement: AXUIElement,
        axWindows: [AXUIElement],
        initialTimedOut: Bool,
        primaryScreenHeight: CGFloat,
        isRightToLeft: Bool,
        deadline: TimeInterval,
        isCancelled: () -> Bool
    ) -> OverlayExtractionResult {
        var discovered: [CGRect] = []
        var visitedNodes = 0
        var sawTimeout = initialTimedOut

        for axWindow in axWindows {
            guard !isCancelled(),
                  ProcessInfo.processInfo.systemUptime < deadline,
                  visitedNodes < maxVisitedNodes
            else { break }

            // Pre-check window frame before recursing so off-screen/other-display windows cost only 1 IPC.
            visitedNodes += 1
            let rootAttrs = AXElementReader.readNodeAttributes(
                axWindow,
                primaryScreenHeight: primaryScreenHeight,
                timeout: perCallTimeout,
                deadline: deadline,
                isCancelled: isCancelled
            )
            if rootAttrs.timedOut {
                sawTimeout = true
                continue
            }
            if let rootFrame = rootAttrs.frame,
               !rootFrame.isEmpty,
               !rootFrame.intersects(window.frame.insetBy(dx: -12, dy: -12)) {
                continue
            }

            let rootSnapshot = buildSnapshotChildren(
                for: axWindow,
                attrs: rootAttrs,
                ownerPID: window.ownerPID,
                windowFrame: window.frame,
                clipRect: window.frame,
                fallbackFrame: window.frame,
                parentFrame: window.frame,
                parentHasSingleChild: true,
                primaryScreenHeight: primaryScreenHeight,
                depth: 0,
                visitedNodes: &visitedNodes,
                sawTimeout: &sawTimeout,
                deadline: deadline,
                isCancelled: isCancelled
            )
            if let rootSnapshot {
                discovered.append(contentsOf: SmartElementDetector.extractOverlayCards(
                    from: rootSnapshot,
                    ownerPID: window.ownerPID,
                    windowFrame: window.frame
                ))
            }
        }

        var cards = SmartElementDetector.deduplicateAndPruneCards(discovered, in: window.frame)

        // Run a targeted probeSweep when the tree walk found nothing OR when the tree walk may have
        // missed remote WidgetKit views (node cap reached or sparse sidebar coverage with budget left).
        let shouldProbe = cards.isEmpty ||
            (visitedNodes >= maxVisitedNodes) ||
            (window.frame.height >= 500 && cards.count <= 2)
        if shouldProbe,
           !isCancelled(),
           ProcessInfo.processInfo.systemUptime < deadline {
            let probed = probeSweep(
                appElement: appElement,
                ownerPID: window.ownerPID,
                windowFrame: window.frame,
                existingCards: cards,
                primaryScreenHeight: primaryScreenHeight,
                isRightToLeft: isRightToLeft,
                deadline: deadline,
                isCancelled: isCancelled,
                sawTimeout: &sawTimeout
            )
            if !probed.isEmpty {
                cards = SmartElementDetector.deduplicateAndPruneCards(cards + probed, in: window.frame)
            }
        }

        let completedWithinBudget = !isCancelled() && !sawTimeout && ProcessInfo.processInfo.systemUptime < deadline
        return OverlayExtractionResult(
            cards: cards,
            confirmedEmpty: cards.isEmpty && completedWithinBudget
        )
    }

    private static func buildSnapshot(
        _ element: AXUIElement,
        ownerPID: pid_t,
        windowFrame: CGRect,
        clipRect: CGRect,
        fallbackFrame: CGRect?,
        parentFrame: CGRect,
        parentHasSingleChild: Bool,
        primaryScreenHeight: CGFloat,
        depth: Int,
        visitedNodes: inout Int,
        sawTimeout: inout Bool,
        deadline: TimeInterval,
        isCancelled: () -> Bool
    ) -> AXNodeSnapshot? {
        guard !isCancelled(),
              depth <= maxDepth,
              visitedNodes < maxVisitedNodes,
              ProcessInfo.processInfo.systemUptime < deadline
        else { return nil }

        visitedNodes += 1
        let attrs = AXElementReader.readNodeAttributes(
            element,
            primaryScreenHeight: primaryScreenHeight,
            timeout: perCallTimeout,
            deadline: deadline,
            isCancelled: isCancelled
        )
        if attrs.timedOut {
            sawTimeout = true
            return nil
        }

        return buildSnapshotChildren(
            for: element,
            attrs: attrs,
            ownerPID: ownerPID,
            windowFrame: windowFrame,
            clipRect: clipRect,
            fallbackFrame: fallbackFrame,
            parentFrame: parentFrame,
            parentHasSingleChild: parentHasSingleChild,
            primaryScreenHeight: primaryScreenHeight,
            depth: depth,
            visitedNodes: &visitedNodes,
            sawTimeout: &sawTimeout,
            deadline: deadline,
            isCancelled: isCancelled
        )
    }

    private static func buildSnapshotChildren(
        for element: AXUIElement,
        attrs: AXElementReader.NodeAttributes,
        ownerPID: pid_t,
        windowFrame: CGRect,
        clipRect: CGRect,
        fallbackFrame: CGRect?,
        parentFrame: CGRect,
        parentHasSingleChild: Bool,
        primaryScreenHeight: CGFloat,
        depth: Int,
        visitedNodes: inout Int,
        sawTimeout: inout Bool,
        deadline: TimeInterval,
        isCancelled: () -> Bool
    ) -> AXNodeSnapshot? {
        let resolvedPID = attrs.pid != 0 ? attrs.pid : ownerPID
        let isRemote = resolvedPID != ownerPID

        // Only inherit parentFrame for a remote view whose frame read failed when the parent is a
        // tight single-child host; otherwise avoid poisoning multi-widget rows/sections.
        let remoteFallback: CGRect? = (isRemote && parentHasSingleChild &&
            SmartElementDetector.isCardSized(parentFrame, in: windowFrame, allowExtraLarge: true))
            ? parentFrame
            : nil
        let resolvedFrame = attrs.frame ?? remoteFallback ?? fallbackFrame ?? .zero

        // Skip off-viewport scrolled subtrees early before recursing into their descendants.
        if depth > 0, !resolvedFrame.isEmpty,
           !resolvedFrame.intersects(clipRect.insetBy(dx: -4, dy: -4)) {
            return nil
        }

        // Never recurse across remote WidgetKit XPC boundaries or inside atomic leaf cards.
        if isRemote || SmartElementDetector.isAtomicOverlayLeaf(
            pid: resolvedPID,
            subrole: attrs.subrole,
            identifier: attrs.identifier,
            roleDescription: attrs.roleDescription,
            frame: resolvedFrame,
            ownerPID: ownerPID,
            windowFrame: windowFrame
        ) {
            return AXNodeSnapshot(
                pid: resolvedPID,
                role: attrs.role,
                subrole: attrs.subrole,
                identifier: attrs.identifier,
                roleDescription: attrs.roleDescription,
                frame: resolvedFrame,
                children: []
            )
        }

        let childClip: CGRect
        if attrs.role == "AXScrollArea", !resolvedFrame.isEmpty {
            let narrowed = clipRect.intersection(resolvedFrame)
            childClip = (!narrowed.isNull && narrowed.width >= SmartElementDetector.minimumCardWidth &&
                         narrowed.height >= SmartElementDetector.minimumCardHeight) ? narrowed : clipRect
        } else {
            childClip = clipRect
        }

        var childSnapshots: [AXNodeSnapshot] = []
        let remainingBudget = max(0, maxVisitedNodes - visitedNodes)
        if depth < maxDepth && remainingBudget > 0 {
            let children = AXElementReader.readChildren(
                of: element,
                role: attrs.role,
                maxCount: remainingBudget,
                deadline: deadline,
                isCancelled: isCancelled,
                timedOut: &sawTimeout
            )
            let isSingleChild = children.count == 1
            childSnapshots.reserveCapacity(min(children.count, remainingBudget))
            for child in children {
                guard !isCancelled(),
                      visitedNodes < maxVisitedNodes,
                      ProcessInfo.processInfo.systemUptime < deadline
                else { break }
                if let childSnapshot = buildSnapshot(
                    child,
                    ownerPID: ownerPID,
                    windowFrame: windowFrame,
                    clipRect: childClip,
                    fallbackFrame: nil,
                    parentFrame: resolvedFrame,
                    parentHasSingleChild: isSingleChild,
                    primaryScreenHeight: primaryScreenHeight,
                    depth: depth + 1,
                    visitedNodes: &visitedNodes,
                    sawTimeout: &sawTimeout,
                    deadline: deadline,
                    isCancelled: isCancelled
                ) {
                    childSnapshots.append(childSnapshot)
                }
            }
        }

        return AXNodeSnapshot(
            pid: resolvedPID,
            role: attrs.role,
            subrole: attrs.subrole,
            identifier: attrs.identifier,
            roleDescription: attrs.roleDescription,
            frame: resolvedFrame,
            children: childSnapshots
        )
    }

    static func probeXColumns(for windowFrame: CGRect, isRightToLeft: Bool) -> [CGFloat] {
        let candidates = isRightToLeft
            ? [windowFrame.minX + 100, windowFrame.minX + 270]
            : [windowFrame.maxX - 100, windowFrame.maxX - 270]
        return candidates.filter { $0 > windowFrame.minX + 8 && $0 < windowFrame.maxX - 8 }
    }

    private static func probeSweep(
        appElement: AXUIElement,
        ownerPID: pid_t,
        windowFrame: CGRect,
        existingCards: [CGRect],
        primaryScreenHeight: CGFloat,
        isRightToLeft: Bool,
        deadline: TimeInterval,
        isCancelled: () -> Bool,
        sawTimeout: inout Bool
    ) -> [CGRect] {
        let probeXs = probeXColumns(for: windowFrame, isRightToLeft: isRightToLeft)
        guard !probeXs.isEmpty else { return [] }

        var discovered = existingCards
        var newlyFound: [CGRect] = []
        var y = windowFrame.maxY - 52
        while y >= windowFrame.minY + 32 {
            for x in probeXs {
                guard !isCancelled(), ProcessInfo.processInfo.systemUptime < deadline else {
                    return SmartElementDetector.deduplicateAndPruneCards(newlyFound, in: windowFrame)
                }
                let point = CGPoint(x: x, y: y)
                if discovered.contains(where: { $0.insetBy(dx: -2, dy: -2).contains(point) }) {
                    continue
                }
                if let card = AXElementReader.probeCardAtPosition(
                    appElement: appElement,
                    ownerPID: ownerPID,
                    globalPoint: point,
                    primaryScreenHeight: primaryScreenHeight,
                    windowFrame: windowFrame,
                    timeout: perCallTimeout,
                    deadline: deadline,
                    isCancelled: isCancelled,
                    timedOut: &sawTimeout
                ) {
                    discovered.append(card)
                    newlyFound.append(card)
                }
            }
            // 36pt step guarantees even minimum-height (40pt) compact notifications cannot fall between rows.
            y -= 36
        }

        return SmartElementDetector.deduplicateAndPruneCards(newlyFound, in: windowFrame)
    }
}
