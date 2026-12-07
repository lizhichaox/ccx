import ApplicationServices
import CCXCore
import CoreGraphics
import Foundation

/// Shared Accessibility IPC helpers for reading bounded node attributes, windows, children, and card chains.
enum AXElementReader {
    struct NodeAttributes {
        let pid: pid_t
        let role: String?
        let subrole: String?
        let identifier: String?
        let roleDescription: String?
        let frame: CGRect?
        let parent: AXUIElement?
        let timedOut: Bool
    }

    struct LightElementAttributes {
        let pid: pid_t
        let role: String?
        let frame: CGRect?
        let parent: AXUIElement?
        let timedOut: Bool
    }

    private static let maxCoordinateMagnitude: CGFloat = SmartElementDetector.maxCoordinateMagnitude
    private static let maxStringByteCount = 256
    private static let defaultMaxElementArrayCount = 350

    private static let nodeAttributeKeys = UncheckedSendableBox<CFArray>([
        "AXRole" as CFString,
        "AXSubrole" as CFString,
        "AXIdentifier" as CFString,
        "AXRoleDescription" as CFString,
        "AXPosition" as CFString,
        "AXSize" as CFString,
    ] as CFArray)

    private static let nodeAttributeKeysWithParent = UncheckedSendableBox<CFArray>([
        "AXRole" as CFString,
        "AXSubrole" as CFString,
        "AXIdentifier" as CFString,
        "AXRoleDescription" as CFString,
        "AXPosition" as CFString,
        "AXSize" as CFString,
        "AXParent" as CFString,
    ] as CFArray)

    private static let lightAttributeKeysWithParent = UncheckedSendableBox<CFArray>([
        "AXRole" as CFString,
        "AXPosition" as CFString,
        "AXSize" as CFString,
        "AXParent" as CFString,
    ] as CFArray)

    private static let leafRolesToSkipChildren: Set<String> = [
        "AXStaticText",
        "AXImage",
        "AXScrollBar",
        "AXValueIndicator",
        "AXCheckBox",
        "AXMenuButton",
        "AXProgressIndicator",
        "AXSlider",
        "AXTextField",
        "AXPopUpButton",
        "AXRadioButton",
        "AXDisclosureTriangle",
    ]

    private static let visibleFirstContainerRoles: Set<String> = [
        "AXScrollArea",
        "AXList",
        "AXTable",
        "AXOutline",
        "AXCollection",
    ]

    private static func shouldFallbackFromMultiCopy(_ status: AXError) -> Bool {
        status == .notImplemented || status == .illegalArgument
    }

    /// Runs sequential single-attribute fallback readers while enforcing cancellation and the
    /// shared wall-clock `deadline` between every IPC so slow fallbacks cannot multiply budget.
    @discardableResult
    internal static func runFallbackReaders(
        deadline: TimeInterval?,
        uptimeProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        isCancelled: () -> Bool = { false },
        timedOut: inout Bool,
        readers: [(_ timedOut: inout Bool) -> Void]
    ) -> Int {
        var executed = 0
        for reader in readers {
            guard !timedOut, !isCancelled() else { break }
            if let deadline, uptimeProvider() >= deadline {
                timedOut = true
                break
            }
            reader(&timedOut)
            executed += 1
        }
        return executed
    }

    private static func hasExceededDeadline(
        _ deadline: TimeInterval?,
        uptimeProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        timedOut: inout Bool
    ) -> Bool {
        guard let deadline, uptimeProvider() >= deadline else { return false }
        timedOut = true
        return true
    }

    static func convertQuartzFrame(
        position: CGPoint,
        size: CGSize,
        primaryScreenHeight: CGFloat
    ) -> CGRect? {
        guard position.x.isFinite, position.y.isFinite,
              size.width.isFinite, size.height.isFinite,
              primaryScreenHeight.isFinite,
              size.width > 0, size.height > 0,
              abs(position.x) <= maxCoordinateMagnitude,
              abs(position.y) <= maxCoordinateMagnitude,
              size.width <= maxCoordinateMagnitude,
              size.height <= maxCoordinateMagnitude
        else { return nil }
        let quartzRect = CGRect(origin: position, size: size)
        guard !quartzRect.isNull, !quartzRect.isInfinite else { return nil }
        return CoordinateConverter.quartzToAppKit(quartzRect, primaryScreenHeight: primaryScreenHeight)
    }

    /// Detects `AXValue` entries wrapping `kAXErrorCannotComplete` inside a multi-attribute result array.
    static func containsCannotCompleteError(in values: [AnyObject]) -> Bool {
        for value in values where CFGetTypeID(value) == AXValueGetTypeID() {
            // swiftlint:disable:next force_cast
            let axValue = value as! AXValue
            guard AXValueGetType(axValue) == .axError else { continue }
            var err: AXError = .success
            if AXValueGetValue(axValue, .axError, &err), err == .cannotComplete {
                return true
            }
        }
        return false
    }

    internal static func boundedAXString(_ raw: AnyObject?) -> String? {
        guard let str = raw as? String, !str.isEmpty, str.utf8.count <= maxStringByteCount else {
            return nil
        }
        return str
    }

    static func readNodeAttributes(
        _ element: AXUIElement,
        primaryScreenHeight: CGFloat,
        timeout: Float,
        includeParent: Bool = false,
        deadline: TimeInterval? = nil,
        isCancelled: () -> Bool = { false }
    ) -> NodeAttributes {
        AXUIElementSetMessagingTimeout(element, timeout)
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)

        let attributes = includeParent ? nodeAttributeKeysWithParent.value : nodeAttributeKeys.value
        let expectedCount = includeParent ? 7 : 6

        var rawValues: CFArray?
        var role: String?
        var subrole: String?
        var identifier: String?
        var roleDescription: String?
        var position: CGPoint?
        var size: CGSize?
        var parent: AXUIElement?
        var timedOut = false

        let status = AXUIElementCopyMultipleAttributeValues(element, attributes, [], &rawValues)
        if status == .success,
           let array = rawValues as? [AnyObject],
           array.count == expectedCount {
            if containsCannotCompleteError(in: array) {
                timedOut = true
            }
            role = boundedAXString(array[0])
            subrole = boundedAXString(array[1])
            identifier = boundedAXString(array[2])
            roleDescription = boundedAXString(array[3])
            position = extractPoint(from: array[4])
            size = extractSize(from: array[5])
            if includeParent {
                parent = extractElement(from: array[6])
            }
        } else if shouldFallbackFromMultiCopy(status) {
            var fallbackReaders: [(_ timedOut: inout Bool) -> Void] = [
                { role = copyString(element, attribute: "AXRole", timedOut: &$0) },
                { subrole = copyString(element, attribute: "AXSubrole", timedOut: &$0) },
                { identifier = copyString(element, attribute: "AXIdentifier", timedOut: &$0) },
                { roleDescription = copyString(element, attribute: "AXRoleDescription", timedOut: &$0) },
                { position = copyPoint(element, attribute: "AXPosition", timedOut: &$0) },
                { size = copySize(element, attribute: "AXSize", timedOut: &$0) },
            ]
            if includeParent {
                fallbackReaders.append { parent = copyElement(element, attribute: "AXParent", timedOut: &$0) }
            }
            runFallbackReaders(
                deadline: deadline,
                isCancelled: isCancelled,
                timedOut: &timedOut,
                readers: fallbackReaders
            )
        } else if status == .cannotComplete {
            timedOut = true
        }

        let frame: CGRect?
        if let position, let size {
            frame = convertQuartzFrame(position: position, size: size, primaryScreenHeight: primaryScreenHeight)
        } else {
            frame = nil
        }

        return NodeAttributes(
            pid: pid,
            role: role,
            subrole: subrole,
            identifier: identifier,
            roleDescription: roleDescription,
            frame: frame,
            parent: parent,
            timedOut: timedOut
        )
    }

    static func readLightAttributesWithParent(
        _ element: AXUIElement,
        primaryScreenHeight: CGFloat,
        timeout: Float,
        deadline: TimeInterval? = nil,
        isCancelled: () -> Bool = { false }
    ) -> LightElementAttributes {
        AXUIElementSetMessagingTimeout(element, timeout)
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)

        var rawValues: CFArray?
        var role: String?
        var position: CGPoint?
        var size: CGSize?
        var parent: AXUIElement?
        var timedOut = false

        let status = AXUIElementCopyMultipleAttributeValues(element, lightAttributeKeysWithParent.value, [], &rawValues)
        if status == .success,
           let array = rawValues as? [AnyObject],
           array.count == 4 {
            if containsCannotCompleteError(in: array) {
                timedOut = true
            }
            role = boundedAXString(array[0])
            position = extractPoint(from: array[1])
            size = extractSize(from: array[2])
            parent = extractElement(from: array[3])
        } else if shouldFallbackFromMultiCopy(status) {
            runFallbackReaders(
                deadline: deadline,
                isCancelled: isCancelled,
                timedOut: &timedOut,
                readers: [
                    { role = copyString(element, attribute: "AXRole", timedOut: &$0) },
                    { position = copyPoint(element, attribute: "AXPosition", timedOut: &$0) },
                    { size = copySize(element, attribute: "AXSize", timedOut: &$0) },
                    { parent = copyElement(element, attribute: "AXParent", timedOut: &$0) },
                ]
            )
        } else if status == .cannotComplete {
            timedOut = true
        }

        let frame: CGRect?
        if let position, let size {
            frame = convertQuartzFrame(position: position, size: size, primaryScreenHeight: primaryScreenHeight)
        } else {
            frame = nil
        }

        return LightElementAttributes(
            pid: pid,
            role: role,
            frame: frame,
            parent: parent,
            timedOut: timedOut
        )
    }

    static func readWindows(
        of appElement: AXUIElement,
        deadline: TimeInterval? = nil,
        isCancelled: () -> Bool = { false },
        timedOut: inout Bool
    ) -> [AXUIElement] {
        guard !isCancelled(), !hasExceededDeadline(deadline, timedOut: &timedOut) else { return [] }
        if let windows = copyElementArray(appElement, attribute: "AXWindows", timedOut: &timedOut), !windows.isEmpty {
            return windows
        }
        guard !timedOut, !isCancelled(), !hasExceededDeadline(deadline, timedOut: &timedOut) else { return [] }
        var fallback: [AXUIElement] = []
        if let focused = copyElement(appElement, attribute: "AXFocusedWindow", timedOut: &timedOut) {
            fallback.append(focused)
        }
        guard !timedOut, !isCancelled(), !hasExceededDeadline(deadline, timedOut: &timedOut) else { return fallback }
        if let main = copyElement(appElement, attribute: "AXMainWindow", timedOut: &timedOut),
           !fallback.contains(where: { CFEqual($0, main) }) {
            fallback.append(main)
        }
        return fallback
    }

    static func readChildren(
        of element: AXUIElement,
        role: String?,
        maxCount: Int = defaultMaxElementArrayCount,
        deadline: TimeInterval? = nil,
        isCancelled: () -> Bool = { false },
        timedOut: inout Bool
    ) -> [AXUIElement] {
        guard maxCount > 0, !isCancelled(), !hasExceededDeadline(deadline, timedOut: &timedOut) else { return [] }
        if let role, leafRolesToSkipChildren.contains(role) {
            return []
        }
        if let role, visibleFirstContainerRoles.contains(role) {
            if let visible = copyElementArray(element, attribute: "AXVisibleChildren", maxCount: maxCount, timedOut: &timedOut), !visible.isEmpty {
                return visible
            }
            guard !timedOut, !isCancelled(), !hasExceededDeadline(deadline, timedOut: &timedOut) else { return [] }
            if let children = copyElementArray(element, attribute: "AXChildren", maxCount: maxCount, timedOut: &timedOut), !children.isEmpty {
                return children
            }
            guard !timedOut, !isCancelled(), !hasExceededDeadline(deadline, timedOut: &timedOut) else { return [] }
            if role == "AXScrollArea", let contents = copyElementArray(element, attribute: "AXContents", maxCount: maxCount, timedOut: &timedOut) {
                return contents
            }
            return []
        }
        if let children = copyElementArray(element, attribute: "AXChildren", maxCount: maxCount, timedOut: &timedOut), !children.isEmpty {
            return children
        }
        guard !timedOut, !isCancelled(), !hasExceededDeadline(deadline, timedOut: &timedOut) else { return [] }
        if let visible = copyElementArray(element, attribute: "AXVisibleChildren", maxCount: maxCount, timedOut: &timedOut), !visible.isEmpty {
            return visible
        }
        return []
    }

    static func probeCardAtPosition(
        appElement: AXUIElement,
        ownerPID: pid_t,
        globalPoint: CGPoint,
        primaryScreenHeight: CGFloat,
        windowFrame: CGRect,
        timeout: Float,
        deadline: TimeInterval? = nil,
        isCancelled: () -> Bool = { false },
        timedOut: inout Bool
    ) -> CGRect? {
        guard !isCancelled() else { return nil }
        if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { return nil }

        let quartzPoint = CoordinateConverter.appKitToQuartz(globalPoint, primaryScreenHeight: primaryScreenHeight)
        guard quartzPoint.x.isFinite, quartzPoint.y.isFinite,
              abs(quartzPoint.x) <= maxCoordinateMagnitude,
              abs(quartzPoint.y) <= maxCoordinateMagnitude
        else { return nil }
        var hit: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(appElement, Float(quartzPoint.x), Float(quartzPoint.y), &hit)
        if status == .cannotComplete {
            timedOut = true
            return nil
        }
        guard status == .success, let hit else { return nil }

        var chain: [AXAncestorInfo] = []
        chain.reserveCapacity(16)
        var clipRect = windowFrame
        var current: AXUIElement? = hit

        for _ in 0..<22 {
            guard let node = current, !isCancelled() else { break }
            if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { break }

            let attrs = readNodeAttributes(
                node,
                primaryScreenHeight: primaryScreenHeight,
                timeout: timeout,
                includeParent: true,
                deadline: deadline,
                isCancelled: isCancelled
            )
            if attrs.timedOut {
                timedOut = true
                break
            }
            if attrs.role == "AXApplication" { break }
            if attrs.role == "AXScrollArea", let scrollFrame = attrs.frame, !scrollFrame.isEmpty {
                let narrowed = clipRect.intersection(scrollFrame)
                if !narrowed.isNull,
                   narrowed.width >= SmartElementDetector.minimumCardWidth,
                   narrowed.height >= SmartElementDetector.minimumCardHeight,
                   narrowed.insetBy(dx: -1, dy: -1).contains(globalPoint) {
                    clipRect = narrowed
                }
            }
            chain.append(AXAncestorInfo(
                pid: attrs.pid,
                role: attrs.role,
                subrole: attrs.subrole,
                identifier: attrs.identifier,
                roleDescription: attrs.roleDescription,
                frame: attrs.frame ?? .zero
            ))
            guard let next = attrs.parent, !CFEqual(next, node) else { break }
            current = next
        }

        guard !isCancelled(),
              let candidate = SmartElementDetector.selectCardFromAncestorChain(
                  chain,
                  ownerPID: ownerPID,
                  windowFrame: windowFrame
              )
        else { return nil }

        let clipped = candidate.standardized.intersection(clipRect)
        guard !clipped.isNull,
              SmartElementDetector.isPlausibleElementRect(
                  clipped,
                  containing: globalPoint,
                  within: windowFrame,
                  minimumSize: SmartElementDetector.minimumCardHeight
              )
        else { return nil }
        return clipped
    }

    private static func copyElement(_ element: AXUIElement, attribute: String, timedOut: inout Bool) -> AXUIElement? {
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &raw)
        if status == .cannotComplete { timedOut = true }
        guard status == .success, let raw else { return nil }
        return extractElement(from: raw as AnyObject)
    }

    private static func copyElementArray(
        _ element: AXUIElement,
        attribute: String,
        maxCount: Int = defaultMaxElementArrayCount,
        timedOut: inout Bool
    ) -> [AXUIElement]? {
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &raw)
        if status == .cannotComplete { timedOut = true }
        guard status == .success, let array = raw as? [AnyObject] else { return nil }
        let limit = min(array.count, max(0, maxCount))
        var result: [AXUIElement] = []
        result.reserveCapacity(limit)
        for item in array.prefix(limit) {
            if let elem = extractElement(from: item) {
                result.append(elem)
            }
        }
        return result
    }

    private static func copyString(_ element: AXUIElement, attribute: String, timedOut: inout Bool) -> String? {
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &raw)
        if status == .cannotComplete { timedOut = true }
        guard status == .success else { return nil }
        return boundedAXString(raw)
    }

    private static func copyPoint(_ element: AXUIElement, attribute: String, timedOut: inout Bool) -> CGPoint? {
        guard let axValue = copyAXValue(element, attribute: attribute, timedOut: &timedOut) else { return nil }
        return extractPoint(from: axValue)
    }

    private static func copySize(_ element: AXUIElement, attribute: String, timedOut: inout Bool) -> CGSize? {
        guard let axValue = copyAXValue(element, attribute: attribute, timedOut: &timedOut) else { return nil }
        return extractSize(from: axValue)
    }

    private static func copyAXValue(_ element: AXUIElement, attribute: String, timedOut: inout Bool) -> AXValue? {
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &raw)
        if status == .cannotComplete { timedOut = true }
        guard status == .success,
              let raw, CFGetTypeID(raw) == AXValueGetTypeID()
        else { return nil }
        // swiftlint:disable:next force_cast
        return (raw as! AXValue)
    }

    private static func extractElement(from value: AnyObject) -> AXUIElement? {
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast
        return (value as! AXUIElement)
    }

    private static func extractPoint(from value: AnyObject) -> CGPoint? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast
        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == .cgPoint else { return nil }
        var pt = CGPoint.zero
        return AXValueGetValue(axValue, .cgPoint, &pt) ? pt : nil
    }

    private static func extractSize(from value: AnyObject) -> CGSize? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast
        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == .cgSize else { return nil }
        var sz = CGSize.zero
        return AXValueGetValue(axValue, .cgSize, &sz) ? sz : nil
    }
}
