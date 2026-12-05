import CoreGraphics
import Foundation

extension SmartElementDetector {
    nonisolated private static let cardCapableRoles: Set<String> = [
        "AXGroup",
        "AXCell",
        "AXRow",
        "AXHostingView",
        "AXButton",
        "AXLayoutItem",
    ]

    nonisolated private static let explicitNotificationLeafSubroles: Set<String> = [
        "AXNotificationCenterBanner",
        "AXNotificationCenterAlert",
    ]

    nonisolated private static let explicitNotificationStackSubroles: Set<String> = [
        "AXNotificationCenterStack",
        "AXNotificationCenterAlertStack",
        "AXNotificationCenterBannerStack",
    ]

    nonisolated private static let explicitNotificationSubroles: Set<String> =
        explicitNotificationLeafSubroles.union(explicitNotificationStackSubroles)

    nonisolated static func isCardSized(
        _ rect: CGRect,
        in windowFrame: CGRect,
        allowExtraLarge: Bool = false
    ) -> Bool {
        guard isValidBoundedFrame(rect),
              isValidBoundedFrame(windowFrame),
              rect.size.width >= minimumCardWidth,
              rect.size.height >= minimumCardHeight
        else { return false }

        let maxWidth: CGFloat
        if windowFrame.width >= 600 {
            maxWidth = allowExtraLarge
                ? min(windowFrame.width * 0.75, 760)
                : min(windowFrame.width * 0.65, 560)
        } else {
            maxWidth = windowFrame.width + 4
        }
        guard rect.width <= maxWidth else { return false }

        let maxHeight = windowFrame.height < 650
            ? windowFrame.height + 4
            : min(windowFrame.height * 0.80, 650)
        guard rect.height <= maxHeight else { return false }

        let clipped = rect.standardized.intersection(windowFrame.insetBy(dx: -12, dy: -12))
        return !clipped.isNull && clipped.width >= minimumCardWidth && clipped.height >= minimumCardHeight
    }

    nonisolated static func extractOverlayCards(
        from root: AXNodeSnapshot,
        ownerPID: pid_t,
        windowFrame: CGRect
    ) -> [CGRect] {
        let (rawRects, _) = extractRawOverlayCards(
            from: root,
            ownerPID: ownerPID,
            windowFrame: windowFrame,
            clipRect: windowFrame
        )
        return deduplicateAndPruneCards(rawRects, in: windowFrame)
    }

    private nonisolated static func extractRawOverlayCards(
        from node: AXNodeSnapshot,
        ownerPID: pid_t,
        windowFrame: CGRect,
        clipRect: CGRect
    ) -> (rects: [CGRect], hasExplicitMarker: Bool) {
        let effectiveClip: CGRect
        if node.role == "AXScrollArea", !node.frame.isEmpty {
            let narrowed = clipRect.intersection(node.frame)
            if !narrowed.isNull, narrowed.width >= minimumCardWidth, narrowed.height >= minimumCardHeight {
                effectiveClip = narrowed
            } else {
                effectiveClip = clipRect
            }
        } else {
            effectiveClip = clipRect
        }

        func clippedCard(_ rect: CGRect) -> [CGRect] {
            let clipped = rect.standardized.intersection(effectiveClip)
            guard !clipped.isNull,
                  clipped.width >= minimumCardWidth,
                  clipped.height >= minimumCardHeight
            else { return [] }
            return [clipped]
        }

        let childMeta = node.children.map { (pid: $0.pid, frame: $0.frame) }
        if isExplicitWidgetCard(
            pid: node.pid,
            subrole: node.subrole,
            identifier: node.identifier,
            roleDescription: node.roleDescription,
            frame: node.frame,
            childrenFramesAndPIDs: childMeta,
            ownerPID: ownerPID,
            windowFrame: windowFrame
        ) {
            return (clippedCard(node.frame), true)
        }

        if isExplicitNotificationCard(
            subrole: node.subrole,
            identifier: node.identifier,
            frame: node.frame,
            windowFrame: windowFrame
        ) {
            // Only expand children for notification stacks; leaf banners/alerts remain atomic.
            if isExplicitNotificationStack(subrole: node.subrole) {
                let expanded = collectExplicitNotificationCards(
                    in: node.children,
                    ownerPID: ownerPID,
                    windowFrame: windowFrame,
                    clipRect: effectiveClip
                )
                let distinct = deduplicateWithinTolerance(expanded, tolerance: 4)
                if distinct.count >= 2 {
                    return (distinct, true)
                }
            }
            return (clippedCard(node.frame), true)
        }

        var childCards: [CGRect] = []
        var anyExplicit = false
        for child in node.children {
            let result = extractRawOverlayCards(
                from: child,
                ownerPID: ownerPID,
                windowFrame: windowFrame,
                clipRect: effectiveClip
            )
            childCards.append(contentsOf: result.rects)
            if result.hasExplicitMarker { anyExplicit = true }
        }

        if !childCards.isEmpty {
            if !anyExplicit,
               isCardSized(node.frame, in: windowFrame),
               let role = node.role,
               cardCapableRoles.contains(role),
               shouldCollapsePaddedCard(parentFrame: node.frame, childCards: childCards) {
                return (clippedCard(node.frame), false)
            }
            return (childCards, anyExplicit)
        }

        if isCardSized(node.frame, in: windowFrame),
           let role = node.role,
           cardCapableRoles.contains(role) {
            return (clippedCard(node.frame), false)
        }

        return ([], false)
    }

    /// Returns `true` when `parentFrame` is a genuine padded single card wrapping internal sub-parts
    /// (such as a Calendar 2-column widget or Batteries row stack), and `false` when `parentFrame`
    /// is a layout/section container wrapping multiple distinct standalone cards separated by gaps.
    private nonisolated static func shouldCollapsePaddedCard(
        parentFrame: CGRect,
        childCards: [CGRect]
    ) -> Bool {
        guard !childCards.isEmpty else { return false }
        let childUnion = childCards.dropFirst().reduce(childCards[0]) { $0.union($1) }

        // A true padded card insets its inner content on all four sides.
        guard childUnion.minX - parentFrame.minX >= 6,
              parentFrame.maxX - childUnion.maxX >= 6,
              childUnion.minY - parentFrame.minY >= 6,
              parentFrame.maxY - childUnion.maxY >= 6
        else { return false }

        if childCards.count >= 2 {
            // Multiple vertically separated standalone cards (e.g. notifications/widgets in a padded section).
            let tallCardChildren = childCards.filter { $0.width >= 150 && $0.height >= 68 }
            if tallCardChildren.count >= 2, hasDisjointVerticalGap(tallCardChildren, minGap: 6) {
                return false
            }
            // Side-by-side small widgets (each ~160-172pt square) inside a padded section wrapper.
            let smallWidgetChildren = childCards.filter { $0.width >= 160 && $0.height >= 150 }
            if smallWidgetChildren.count >= 2, hasDisjointHorizontalGap(smallWidgetChildren, minGap: 8) {
                return false
            }
        }
        return true
    }

    private nonisolated static func hasDisjointVerticalGap(_ rects: [CGRect], minGap: CGFloat) -> Bool {
        let sorted = rects.sorted { $0.minY < $1.minY }
        for index in 0..<(sorted.count - 1) {
            if sorted[index + 1].minY - sorted[index].maxY >= minGap {
                return true
            }
        }
        return false
    }

    private nonisolated static func hasDisjointHorizontalGap(_ rects: [CGRect], minGap: CGFloat) -> Bool {
        let sorted = rects.sorted { $0.minX < $1.minX }
        for index in 0..<(sorted.count - 1) {
            if sorted[index + 1].minX - sorted[index].maxX >= minGap {
                return true
            }
        }
        return false
    }

    private nonisolated static func collectExplicitNotificationCards(
        in nodes: [AXNodeSnapshot],
        ownerPID: pid_t,
        windowFrame: CGRect,
        clipRect: CGRect
    ) -> [CGRect] {
        var result: [CGRect] = []
        for node in nodes {
            if isExplicitNotificationCard(
                subrole: node.subrole,
                identifier: node.identifier,
                frame: node.frame,
                windowFrame: windowFrame
            ) {
                if isExplicitNotificationStack(subrole: node.subrole) {
                    let nested = collectExplicitNotificationCards(
                        in: node.children,
                        ownerPID: ownerPID,
                        windowFrame: windowFrame,
                        clipRect: clipRect
                    )
                    let distinctNested = deduplicateWithinTolerance(nested, tolerance: 4)
                    if distinctNested.count >= 2 {
                        result.append(contentsOf: distinctNested)
                        continue
                    }
                }
                let clipped = node.frame.standardized.intersection(clipRect)
                if !clipped.isNull, clipped.width >= minimumCardWidth, clipped.height >= minimumCardHeight {
                    result.append(clipped)
                }
            } else {
                result.append(contentsOf: collectExplicitNotificationCards(
                    in: node.children,
                    ownerPID: ownerPID,
                    windowFrame: windowFrame,
                    clipRect: clipRect
                ))
            }
        }
        return result
    }

    nonisolated static func selectCardFromAncestorChain(
        _ chain: [AXAncestorInfo],
        ownerPID: pid_t,
        windowFrame: CGRect
    ) -> CGRect? {
        // 1a. Prefer explicit leaf notification/widget subroles first (avoiding inner identifier false matches
        //     and parent stacks when a concrete banner/alert/widget subrole is present).
        for item in chain {
            if isExplicitNotificationLeafSubrole(item.subrole),
               isCardSized(item.frame, in: windowFrame) {
                return item.frame
            }
            if isExplicitWidgetSubrole(item.subrole),
               isCardSized(item.frame, in: windowFrame, allowExtraLarge: true) {
                return item.frame
            }
        }

        // 1b. Fall back to explicit notification stacks, card identifiers, or widget role descriptions.
        for item in chain {
            if isExplicitNotificationCard(
                subrole: item.subrole,
                identifier: item.identifier,
                frame: item.frame,
                windowFrame: windowFrame
            ) {
                return item.frame
            }
            if isExplicitWidgetMetadata(
                subrole: item.subrole,
                identifier: item.identifier,
                roleDescription: item.roleDescription,
                frame: item.frame,
                windowFrame: windowFrame
            ) {
                return item.frame
            }
        }

        // 2. If the chain crosses from a remote WidgetKit XPC PID back to Notification Center's PID,
        //    prefer the outermost card-sized remote root or its enclosing card-sized host wrapper.
        if let lastRemoteIndex = chain.lastIndex(where: { $0.pid != ownerPID }) {
            let remoteRoot = chain[lastRemoteIndex]
            if isCardSized(remoteRoot.frame, in: windowFrame, allowExtraLarge: true) {
                return remoteRoot.frame
            }
            let hostUpperBound = min(chain.count, lastRemoteIndex + 4)
            for hostIndex in (lastRemoteIndex + 1)..<hostUpperBound {
                let host = chain[hostIndex]
                guard host.pid == ownerPID else { break }
                if isCardSized(host.frame, in: windowFrame, allowExtraLarge: true) {
                    return host.frame
                }
                if !host.frame.isEmpty { break }
            }
            if let innerRemote = chain[...lastRemoteIndex].last(where: {
                $0.pid != ownerPID && isCardSized($0.frame, in: windowFrame, allowExtraLarge: true)
            }) {
                return innerRemote.frame
            }
        }

        // 3. Structural fallback: start from the innermost card-sized ancestor and only promote to
        //    an enclosing padded card wrapper (never to flush rows/stacks or tall multi-card sections).
        var best: CGRect?
        for item in chain {
            guard isCardSized(item.frame, in: windowFrame),
                  let role = item.role,
                  cardCapableRoles.contains(role)
            else { continue }

            guard let current = best else {
                best = item.frame
                continue
            }

            if framesNearlyMatch(current, item.frame, tolerance: 8) {
                if item.frame.width <= 368 && item.frame.width * item.frame.height >= current.width * current.height {
                    best = item.frame
                }
                continue
            }

            guard item.frame.insetBy(dx: -2, dy: -2).contains(current) else { continue }

            // Require genuine padding on both vertical edges and at least one horizontal edge
            // so flush 2-column rows and flush vertical notification stacks are not collapsed.
            let paddedVertically = (current.minY - item.frame.minY >= 6) && (item.frame.maxY - current.maxY >= 6)
            let paddedHorizontally = (current.minX - item.frame.minX >= 6) || (item.frame.maxX - current.maxX >= 6)
            guard paddedVertically && paddedHorizontally else { continue }

            // If `current` is already a standalone card (full-width notification/widget or small square widget),
            // do not promote it into a wider or substantially taller section container.
            let alreadyStandaloneCard =
                (current.width >= 300 && current.height >= 68) ||
                (current.width >= 160 && current.height >= 150)
            if alreadyStandaloneCard {
                let heightGrowth = item.frame.height - current.height
                if item.frame.width > 368 || heightGrowth > 60 || item.frame.height >= current.height * 1.5 {
                    continue
                }
            }

            best = item.frame
        }
        return best
    }

    nonisolated static func mergingOverlayCards(
        regularWindows: [DetectedWindow],
        overlays: [OverlayWindowEntry],
        cardsByWindowID: [CGWindowID: [CGRect]],
        confirmedEmptyWindowIDs: Set<CGWindowID> = []
    ) -> (windows: [DetectedWindow], fallbackOverlays: [OverlayWindowEntry]) {
        var overlaysByIndex: [Int: [OverlayWindowEntry]] = [:]
        for entry in overlays {
            let clampedIndex = min(max(entry.zOrderIndex, 0), regularWindows.count)
            overlaysByIndex[clampedIndex, default: []].append(entry)
        }

        var merged: [DetectedWindow] = []
        var fallback: [OverlayWindowEntry] = []

        for index in 0...regularWindows.count {
            if let bucket = overlaysByIndex[index] {
                for entry in bucket {
                    if let cards = cardsByWindowID[entry.window.windowID], !cards.isEmpty {
                        for cardFrame in cards {
                            merged.append(DetectedWindow(
                                windowID: entry.window.windowID,
                                ownerPID: entry.window.ownerPID,
                                ownerName: entry.window.ownerName,
                                layer: entry.window.layer,
                                frame: cardFrame,
                                allowsTier2Refinement: false,
                                containerWindowFrame: entry.window.frame
                            ))
                        }
                    } else if confirmedEmptyWindowIDs.contains(entry.window.windowID) {
                        continue
                    } else if entry.window.frame.width >= minimumCardWidth,
                              entry.window.frame.height >= minimumCardHeight,
                              entry.window.frame.width <= 560,
                              entry.window.frame.height <= 650 {
                        merged.append(DetectedWindow(
                            windowID: entry.window.windowID,
                            ownerPID: entry.window.ownerPID,
                            ownerName: entry.window.ownerName,
                            layer: entry.window.layer,
                            frame: entry.window.frame,
                            allowsTier2Refinement: false
                        ))
                    } else {
                        fallback.append(entry)
                    }
                }
            }
            if index < regularWindows.count {
                merged.append(regularWindows[index])
            }
        }

        return (merged, fallback)
    }

    nonisolated static func deduplicateAndPruneCards(_ rects: [CGRect], in windowFrame: CGRect) -> [CGRect] {
        guard isValidBoundedFrame(windowFrame) else { return [] }
        var clamped: [CGRect] = []
        for rect in rects {
            guard isValidBoundedFrame(rect) else { continue }
            let clipped = rect.standardized.intersection(windowFrame)
            guard !clipped.isNull, clipped.width >= minimumCardWidth, clipped.height >= minimumCardHeight else {
                continue
            }
            if !clamped.contains(where: { framesNearlyMatch($0, clipped, tolerance: 4) }) {
                clamped.append(clipped)
            }
        }

        let pruned = clamped.enumerated().filter { index, candidate in
            let container = candidate.insetBy(dx: -2, dy: -2)
            var containedCount = 0
            for (otherIndex, other) in clamped.enumerated() where otherIndex != index {
                if container.contains(other) && !framesNearlyMatch(candidate, other, tolerance: 4) {
                    containedCount += 1
                    if containedCount >= 2 { return false }
                }
            }
            return true
        }.map(\.element)

        return sortOverlappingSmallerFirst(pruned)
    }

    private nonisolated static func sortOverlappingSmallerFirst(_ rects: [CGRect]) -> [CGRect] {
        let count = rects.count
        guard count > 1 else { return rects }

        var adjacency = Array(repeating: [Int](), count: count)
        var indegree = Array(repeating: 0, count: count)
        var hasEdges = false

        for i in 0..<count {
            for j in (i + 1)..<count {
                let overlap = rects[i].intersection(rects[j])
                guard !overlap.isNull, overlap.width > 1, overlap.height > 1 else { continue }
                let overlapArea = overlap.width * overlap.height
                let areaI = rects[i].width * rects[i].height
                let areaJ = rects[j].width * rects[j].height
                // Only prioritize the smaller rect when it is substantially contained inside the larger
                // rect (>= 85% overlap AND contained within 4pt). Shifted background peek cards in a
                // collapsed stack protrude outside the front card and must preserve front-to-back order.
                if areaJ < areaI - 1,
                   areaJ > 0,
                   overlapArea / areaJ >= 0.85,
                   rects[i].insetBy(dx: -4, dy: -4).contains(rects[j]) {
                    adjacency[j].append(i)
                    indegree[i] += 1
                    hasEdges = true
                } else if areaI < areaJ - 1,
                          areaI > 0,
                          overlapArea / areaI >= 0.85,
                          rects[j].insetBy(dx: -4, dy: -4).contains(rects[i]) {
                    adjacency[i].append(j)
                    indegree[j] += 1
                    hasEdges = true
                }
            }
        }

        guard hasEdges else { return rects }

        var ordered: [CGRect] = []
        ordered.reserveCapacity(count)
        var ready = (0..<count).filter { indegree[$0] == 0 }
        while !ready.isEmpty {
            ready.sort()
            let current = ready.removeFirst()
            ordered.append(rects[current])
            for next in adjacency[current] {
                indegree[next] -= 1
                if indegree[next] == 0 {
                    ready.append(next)
                }
            }
        }
        return ordered.count == count ? ordered : rects
    }

    private nonisolated static func deduplicateWithinTolerance(_ rects: [CGRect], tolerance: CGFloat) -> [CGRect] {
        var unique: [CGRect] = []
        for rect in rects where !unique.contains(where: { framesNearlyMatch($0, rect, tolerance: tolerance) }) {
            unique.append(rect)
        }
        return unique
    }

    nonisolated static func framesNearlyMatch(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 16) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance &&
            abs(lhs.minY - rhs.minY) <= tolerance &&
            abs(lhs.maxX - rhs.maxX) <= tolerance &&
            abs(lhs.maxY - rhs.maxY) <= tolerance
    }

    private nonisolated static func isExplicitWidgetSubrole(_ subrole: String?) -> Bool {
        guard let subrole else { return false }
        return subrole == "AXWidget" || subrole.lowercased().contains("widget")
    }

    private nonisolated static func isExplicitNotificationLeafSubrole(_ subrole: String?) -> Bool {
        guard let subrole else { return false }
        if explicitNotificationLeafSubroles.contains(subrole) { return true }
        let lower = subrole.lowercased()
        return lower.contains("notificationcenter")
            && !lower.contains("stack")
            && !lower.contains("window")
            && !lower.contains("systemdialog")
    }

    nonisolated static func isExplicitNotificationStack(subrole: String?) -> Bool {
        guard let subrole else { return false }
        if explicitNotificationStackSubroles.contains(subrole) { return true }
        let lower = subrole.lowercased()
        return lower.contains("notificationcenter") && lower.contains("stack")
    }

    private nonisolated static func isExplicitWidgetCard(
        pid: pid_t,
        subrole: String?,
        identifier: String?,
        roleDescription: String?,
        frame: CGRect,
        childrenFramesAndPIDs: [(pid: pid_t, frame: CGRect)],
        ownerPID: pid_t,
        windowFrame: CGRect
    ) -> Bool {
        guard isCardSized(frame, in: windowFrame, allowExtraLarge: true) else { return false }
        if pid != ownerPID { return true }
        if childrenFramesAndPIDs.contains(where: { $0.pid != ownerPID && framesNearlyMatch($0.frame, frame, tolerance: 16) }) {
            return true
        }
        return isExplicitWidgetMetadata(
            subrole: subrole,
            identifier: identifier,
            roleDescription: roleDescription,
            frame: frame,
            windowFrame: windowFrame
        )
    }

    private nonisolated static func isExplicitWidgetMetadata(
        subrole: String?,
        identifier: String?,
        roleDescription: String?,
        frame: CGRect,
        windowFrame: CGRect
    ) -> Bool {
        guard isCardSized(frame, in: windowFrame, allowExtraLarge: true) else { return false }
        if isExplicitWidgetSubrole(subrole) { return true }
        if let identifier {
            let lower = identifier.lowercased()
            let excludedWords = [
                "edit", "container", "list", "scroll", "section", "gallery",
                "content", "header", "footer", "title", "subtitle", "body",
                "chart", "icon", "image", "label", "button", "action",
            ]
            if (lower.hasPrefix("widget") || lower.contains("widget-"))
                && !excludedWords.contains(where: { lower.contains($0) }) {
                return true
            }
        }
        if let roleDescription {
            let lower = roleDescription.lowercased()
            if lower == "widget" || lower == "小组件" || lower == "小工具" || lower == "ウィジェット" {
                return true
            }
        }
        return false
    }

    private nonisolated static func isExplicitNotificationCard(
        subrole: String?,
        identifier: String?,
        frame: CGRect,
        windowFrame: CGRect
    ) -> Bool {
        guard isCardSized(frame, in: windowFrame) else { return false }
        if let subrole {
            if explicitNotificationSubroles.contains(subrole) { return true }
            let lower = subrole.lowercased()
            if lower.contains("notificationcenter") && !lower.contains("window") && !lower.contains("systemdialog") {
                return true
            }
        }
        if let identifier {
            let lower = identifier.lowercased()
            let excludedWords = [
                "notification-center", "notificationcenter", "container", "list", "scroll",
                "header", "section", "action", "button", "body", "content", "text",
                "title", "subtitle", "icon", "image", "label", "close", "clear", "dismiss", "reply",
            ]
            if lower.contains("notification") && !excludedWords.contains(where: { lower.contains($0) }) {
                return true
            }
        }
        return false
    }

    /// Returns `true` when `node` is an atomic leaf overlay card whose internal descendants do not
    /// need to be traversed during pre-capture snapshot building.
    nonisolated static func isAtomicOverlayLeaf(
        pid: pid_t,
        subrole: String?,
        identifier: String?,
        roleDescription: String?,
        frame: CGRect,
        ownerPID: pid_t,
        windowFrame: CGRect
    ) -> Bool {
        if isExplicitWidgetMetadata(
            subrole: subrole,
            identifier: identifier,
            roleDescription: roleDescription,
            frame: frame,
            windowFrame: windowFrame
        ) {
            return true
        }
        if isExplicitNotificationCard(
            subrole: subrole,
            identifier: identifier,
            frame: frame,
            windowFrame: windowFrame
        ) && !isExplicitNotificationStack(subrole: subrole) {
            return true
        }
        return pid != ownerPID && isCardSized(frame, in: windowFrame, allowExtraLarge: true)
    }
}
