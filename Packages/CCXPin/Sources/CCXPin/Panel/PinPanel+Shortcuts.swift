import AppKit
import CCXAnnotate
import CCXCore

extension PinPanel {
    // MARK: - Gestures & Keyboard Shortcuts

    static let scrollVerticalDominanceRatio: CGFloat = 0.5
    static let postMagnifyScrollCooldown: TimeInterval = 0.08
    private static let magnifySessionStaleTimeout: TimeInterval = 1.5

    func handleMagnify(with event: NSEvent) {
        handleMagnify(
            phase: event.phase,
            magnification: event.magnification,
            timestamp: event.timestamp,
            screenLocation: NSEvent.mouseLocation
        )
    }

    func handleMagnify(
        phase: NSEvent.Phase,
        magnification: CGFloat,
        timestamp: TimeInterval,
        screenLocation: CGPoint
    ) {
        guard !didClose, !state.isThumbnail, !state.isClickThrough else {
            resetMagnifySession()
            return
        }
        guard magnification.isFinite else { return }

        let signature = PinMagnifyGestureRouter.EventSignature(
            timestamp: timestamp,
            phaseRawValue: phase.rawValue,
            magnification: magnification
        )
        if timestamp > 0, lastMagnifySignature == signature {
            return
        }
        if timestamp > 0 {
            lastMagnifySignature = signature
        }

        let now = gestureUptimeProvider()
        if isMagnifySessionActive,
           lastMagnifyActivityUptime > 0,
           now - lastMagnifyActivityUptime > Self.magnifySessionStaleTimeout {
            resetMagnifySession()
        }

        if phase.contains(.ended) || phase.contains(.cancelled) {
            if magnification != 0 {
                let anchor = PinLayout.clampedPoint(activeMagnifyAnchor ?? screenLocation, to: frame)
                let factor = min(max(1 + magnification, 0.2), 5.0)
                adjustInteractiveZoom(by: factor, anchor: anchor)
            }
            let wasActive = isMagnifySessionActive || magnification != 0
            resetMagnifySession()
            if wasActive {
                lastMagnifyEndUptime = now
            }
            return
        }

        if phase == .mayBegin && magnification == 0 {
            return
        }

        if phase.contains(.began) {
            isMagnifySessionActive = true
            activeMagnifyAnchor = PinLayout.clampedPoint(screenLocation, to: frame)
            lastMagnifyActivityUptime = now
        } else if !phase.isEmpty {
            if !isMagnifySessionActive {
                isMagnifySessionActive = true
                activeMagnifyAnchor = PinLayout.clampedPoint(screenLocation, to: frame)
            }
            lastMagnifyActivityUptime = now
        }

        guard magnification != 0 else { return }
        let factor = min(max(1 + magnification, 0.2), 5.0)
        let anchor = PinLayout.clampedPoint(activeMagnifyAnchor ?? screenLocation, to: frame)
        adjustInteractiveZoom(by: factor, anchor: anchor)
        if isMagnifySessionActive {
            activeMagnifyAnchor = PinLayout.clampedPoint(anchor, to: frame)
        }
    }

    func resetMagnifySession() {
        isMagnifySessionActive = false
        activeMagnifyAnchor = nil
        lastMagnifyActivityUptime = 0
    }

    func shouldSuppressScrollDuringMagnify() -> Bool {
        let now = gestureUptimeProvider()
        if isMagnifySessionActive {
            if lastMagnifyActivityUptime > 0,
               now - lastMagnifyActivityUptime > Self.magnifySessionStaleTimeout {
                resetMagnifySession()
                return false
            }
            return true
        }
        guard lastMagnifyEndUptime > 0 else { return false }
        let elapsed = now - lastMagnifyEndUptime
        return elapsed >= 0 && elapsed < Self.postMagnifyScrollCooldown
    }

    func handleScrollWheel(with event: NSEvent) {
        let isOpacityModifier = event.modifierFlags.contains(.option) || event.modifierFlags.contains(.control)
        if !isOpacityModifier && shouldSuppressScrollDuringMagnify() {
            return
        }
        if let controller = annotationController,
           controller.isToolbarVisible,
           !isOpacityModifier,
           controller.handleScrollThickness(event, on: self) {
            return
        }
        guard event.momentumPhase.isEmpty else { return }
        let delta = event.scrollingDeltaY
        let deltaX = event.scrollingDeltaX
        guard delta.isFinite,
              deltaX.isFinite,
              abs(delta) >= abs(deltaX) * Self.scrollVerticalDominanceRatio,
              delta != 0
        else { return }
        let upDelta = event.isDirectionInvertedFromDevice ? -delta : delta
        let clampedDelta = min(max(upDelta, -120), 120)
        if isOpacityModifier {
            let step = event.hasPreciseScrollingDeltas ? clampedDelta * 0.005 : (clampedDelta > 0 ? 0.05 : -0.05)
            adjustInteractiveOpacity(by: step)
        } else if !state.isThumbnail {
            let factor = event.hasPreciseScrollingDeltas ? exp(clampedDelta * 0.01) : (clampedDelta > 0 ? 1.1 : 1 / 1.1)
            let anchor = PinLayout.clampedPoint(NSEvent.mouseLocation, to: frame)
            adjustInteractiveZoom(by: factor, anchor: anchor)
        }
    }

    func handleKeyDown(with event: NSEvent) -> Bool {
        if cheatSheetPanel != nil {
            dismissCheatSheet()
            return true
        }
        let isEditingAnnotationText = annotationController?.isEditingText == true
        if !isEditingAnnotationText && Self.isQuestionMarkKeyEvent(event) {
            toggleCheatSheet()
            return true
        }
        if let controller = annotationController, controller.isToolbarVisible {
            return controller.handleKeyDown(event, on: self)
        }
        if event.keyCode == 53, isTextSelectionActive {
            setTextSelectionActive(false)
            return true
        }
        if event.keyCode == 53 { // Escape
            close()
            return true
        }
        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])

        let nudgeStep: CGFloat = flags.contains(.shift) ? 10 : 1
        switch event.keyCode {
        case 123: nudgeFrame(dx: -nudgeStep, dy: 0); return true
        case 124: nudgeFrame(dx: nudgeStep, dy: 0); return true
        case 125: nudgeFrame(dx: 0, dy: -nudgeStep); return true
        case 126: nudgeFrame(dx: 0, dy: nudgeStep); return true
        default: break
        }

        let char = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if !flags.contains(.command) && !flags.contains(.control) && !flags.contains(.option) {
            if !flags.contains(.shift), !state.isThumbnail {
                if canShowAnnotationToolbar {
                    if char == "e" || char == " " || event.keyCode == 49 {
                        showAnnotationToolbar()
                        return true
                    }
                    if char == "t" {
                        recognizeTextFromMenu(nil)
                        return true
                    }
                    if let tool = AnnotationTool.forNumberKey(char) {
                        showAnnotationToolbar(initialTool: tool)
                        return true
                    }
                } else if canSelectText, char == "e" || char == "t" {
                    setTextSelectionActive(!isTextSelectionActive)
                    return true
                }
            }
            switch char {
            case "r":
                if !state.isThumbnail {
                    if flags.contains(.shift) { rotateCounterClockwise() } else { rotateClockwise() }
                }
                return true
            case "h":
                if !state.isThumbnail { toggleFlipHorizontal() }
                return true
            case "v":
                if !state.isThumbnail { toggleFlipVertical() }
                return true
            case "0", ")":
                if flags.contains(.shift) {
                    resetAllTransforms()
                } else if !state.isThumbnail {
                    setZoom(1)
                }
                return true
            case "=", "+":
                if !state.isThumbnail { adjustInteractiveZoom(by: 1.1, anchor: frameCenter) }
                return true
            case "-":
                if !state.isThumbnail { adjustInteractiveZoom(by: 1 / 1.1, anchor: frameCenter) }
                return true
            default:
                break
            }
        }
        return false
    }

    func handleFlagsChanged(with event: NSEvent) -> Bool {
        guard cheatSheetPanel == nil,
              let controller = annotationController,
              controller.isToolbarVisible
        else { return false }
        return controller.handleFlagsChanged(event, on: self)
    }

    private func nudgeFrame(dx: CGFloat, dy: CGFloat) {
        guard dx.isFinite, dy.isFinite else { return }
        let candidate = frame.offsetBy(dx: dx, dy: dy)
        let clamped = PinLayout.clampedOriginToScreens(
            candidate,
            screens: NSScreen.screens.map(\.visibleFrame),
            keepFullyVisible: state.isThumbnail
        )
        setFrameOrigin(clamped.origin)
    }

    func handleCancelOperation(_ sender: Any?) {
        if cheatSheetPanel != nil {
            dismissCheatSheet()
            return
        }
        if let controller = annotationController, controller.isToolbarVisible {
            controller.handleEscape(on: self)
            return
        }
        if isTextSelectionActive {
            setTextSelectionActive(false)
            return
        }
        close()
    }

    func handlePerformKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, cheatSheetPanel != nil {
            dismissCheatSheet()
            return true
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let key = event.charactersIgnoringModifiers?.lowercased()

        if let controller = annotationController, controller.isToolbarVisible, controller.isEditingText {
            // Accessory app has no main Edit menu, so forward standard editing shortcuts explicitly.
            if flags == .command {
                if event.keyCode == 36 || event.keyCode == 76 {
                    controller.commitInlineTextIfEditing(on: self)
                    return true
                }
                if let key {
                    switch key {
                    case "w":
                        controller.cancelInlineTextIfEditing(on: self)
                        return true
                    case "a":
                        NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: self)
                        return true
                    case "c":
                        NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
                        return true
                    case "v":
                        NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
                        return true
                    case "x":
                        NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self)
                        return true
                    case "z":
                        NSApp.sendAction(Selector(("undo:")), to: nil, from: self)
                        return true
                    default:
                        break
                    }
                }
            }
            if flags == [.command, .shift], key == "z" {
                NSApp.sendAction(Selector(("redo:")), to: nil, from: self)
                return true
            }
            return false
        }

        if isTextSelectionActive {
            if flags == .command, key == "a" {
                pinView.textSelectionViewForTesting?.selectAll(nil)
                return true
            }
            if flags == .command, key == "c",
               let textView = pinView.textSelectionViewForTesting,
               textView.selectedRange().length > 0 {
                copySelectedRange(from: textView)
                return true
            }
        }

        if let controller = annotationController, controller.isToolbarVisible {
            if flags == .command, key == "z" {
                controller.performUndo(on: self)
                return true
            }
            if flags == [.command, .shift], key == "z" {
                controller.performRedo(on: self)
                return true
            }
            if flags == .command, key == "d" {
                return controller.duplicateSelectedAnnotation(on: self)
            }
        }
        if flags == [.command, .shift], key == "s" {
            quickSavePin(nil)
            return true
        }
        if flags == [.command, .shift], key == "t", canReopenClosedPinProvider?() == true {
            onReopenClosedPin?()
            return true
        }
        if flags == [.command, .shift], key == "0" || key == ")" {
            resetAllTransforms()
            return true
        }
        if flags == .command, let key {
            switch key {
            case "c": copyPin(nil); return true
            case "d": duplicatePin(nil); return true
            case "s": savePin(nil); return true
            case "w":
                if isToolbarVisible {
                    closeToolbar(commit: true)
                }
                close()
                return true
            case "0":
                if !state.isThumbnail { setZoom(1) }
                return true
            case "=", "+":
                if !state.isThumbnail { adjustInteractiveZoom(by: 1.1, anchor: frameCenter) }
                return true
            case "-":
                if !state.isThumbnail { adjustInteractiveZoom(by: 1 / 1.1, anchor: frameCenter) }
                return true
            default: break
            }
        }
        return false
    }

    // MARK: - Shortcut Cheat Sheet

    static func isQuestionMarkKeyEvent(_ event: NSEvent) -> Bool {
        let disallowed = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.command, .control, .option])
        guard disallowed.isEmpty else { return false }
        if event.characters == "?" { return true }
        return event.modifierFlags.contains(.shift) && event.charactersIgnoringModifiers == "/"
    }

    public func toggleCheatSheet() {
        if cheatSheetPanel != nil {
            dismissCheatSheet()
        } else {
            presentCheatSheet()
        }
    }

    public func dismissCheatSheet() {
        guard let panel = cheatSheetPanel else { return }
        cheatSheetPanel = nil
        removeChildWindow(panel)
        panel.close()
    }

    internal func repositionCheatSheetIfVisible(visibleScreens: [CGRect]? = nil) {
        guard let child = cheatSheetPanel else { return }
        let origin = Self.cheatSheetOrigin(
            forPanelFrame: frame,
            cheatSheetSize: child.frame.size,
            visibleScreens: visibleScreens
        )
        if child.frame.origin != origin {
            child.setFrameOrigin(origin)
        }
    }

    internal static func cheatSheetOrigin(
        forPanelFrame panelFrame: CGRect,
        cheatSheetSize size: CGSize,
        visibleScreens: [CGRect]? = nil
    ) -> CGPoint {
        let screens = (visibleScreens ?? NSScreen.screens.map(\.visibleFrame))
            .filter { PinLayout.isFiniteRect($0) && $0.width > 0 && $0.height > 0 }
        let visibleBounds = PinLayout.bestScreenFrame(
            for: panelFrame,
            in: screens.map { (frame: $0, visibleFrame: $0) }
        ) ?? NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        var origin = CGPoint(
            x: panelFrame.midX - size.width / 2,
            y: panelFrame.midY - size.height / 2
        )
        let minX = visibleBounds.minX + 8
        let maxX = max(minX, visibleBounds.maxX - size.width - 8)
        let minY = visibleBounds.minY + 8
        let maxY = max(minY, visibleBounds.maxY - size.height - 8)
        origin.x = min(max(origin.x, minX), maxX)
        origin.y = min(max(origin.y, minY), maxY)
        return origin
    }

    internal var contextualCheatSheetEntries: [ShortcutCheatSheetEntry] {
        if isToolbarVisible {
            return ShortcutCheatSheetView.pinAnnotationEntries
        }
        switch content {
        case .text:
            return ShortcutCheatSheetView.pinTextEntries
        case .color:
            return ShortcutCheatSheetView.pinColorEntries
        case .image:
            return ShortcutCheatSheetView.pinWindowEntries
        }
    }

    private func presentCheatSheet() {
        guard cheatSheetPanel == nil, !didClose else { return }
        let hudView = ShortcutCheatSheetView(entries: contextualCheatSheetEntries)
        hudView.translatesAutoresizingMaskIntoConstraints = false

        let wrapper = NSView()
        wrapper.wantsLayer = true
        wrapper.addSubview(hudView)
        NSLayoutConstraint.activate([
            hudView.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            hudView.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            hudView.topAnchor.constraint(equalTo: wrapper.topAnchor),
            hudView.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
        ])
        wrapper.layoutSubtreeIfNeeded()
        let size = wrapper.fittingSize
        let origin = Self.cheatSheetOrigin(forPanelFrame: frame, cheatSheetSize: size)

        let child = NSPanel(
            contentRect: CGRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        child.isFloatingPanel = true
        child.hidesOnDeactivate = false
        child.level = .popUpMenu
        child.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        child.isOpaque = false
        child.backgroundColor = .clear
        child.hasShadow = true
        child.sharingType = .none
        child.ignoresMouseEvents = true
        child.isReleasedWhenClosed = false
        child.contentView = wrapper
        child.setContentSize(size)
        addChildWindow(child, ordered: .above)
        child.orderFrontRegardless()
        cheatSheetPanel = child
    }

    // MARK: - Interactive Zoom / Opacity & Testing Hooks

    func adjustInteractiveZoom(by factor: CGFloat, anchor: CGPoint) {
        guard !state.isThumbnail, factor.isFinite, factor > 0 else { return }
        let direct = pinView.usesDirectDrawing
        let scale = effectiveBackingScaleFactor
        let currentEffective = PinLayout.effectiveZoom(
            for: baseSize,
            state: state,
            usesDirectDrawing: direct,
            backingScaleFactor: scale
        )
        let maxState = PinState(
            zoom: PinState.zoomRange.upperBound,
            rotationDegrees: state.rotationDegrees
        )
        let maxEffective = PinLayout.effectiveZoom(
            for: baseSize,
            state: maxState,
            usesDirectDrawing: direct,
            backingScaleFactor: scale
        )
        var nextState = state
        let desired = min(max(currentEffective * factor, PinState.zoomRange.lowerBound), maxEffective)
        nextState.setZoom(desired)
        if abs(nextState.zoom - state.zoom) > 0.0001 {
            updateState(nextState, anchor: anchor)
        } else {
            let pct = Int((PinLayout.effectiveZoom(
                for: baseSize,
                state: state,
                usesDirectDrawing: direct,
                backingScaleFactor: scale
            ) * 100).rounded())
            pinView.showHUD("\(pct)%")
        }
    }

    func adjustInteractiveOpacity(by step: CGFloat) {
        guard step.isFinite else { return }
        var nextState = state
        nextState.adjustOpacity(by: step)
        if abs(nextState.opacity - state.opacity) > 0.0001 {
            updateState(nextState)
        } else if !state.isThumbnail {
            let pct = Int((state.opacity * 100).rounded())
            pinView.showHUD(CCXL10n.text("Opacity \(pct)%", zh: "不透明度 \(pct)%"))
        }
    }

    internal var toolbarPanelForTesting: NSPanel? { annotationController?.toolbarPanelForTesting }
    internal var toolbarViewForTesting: AnnotationActionToolbar? { annotationController?.toolbarViewForTesting }
    internal var annotationDocumentForTesting: AnnotationDocument? { annotationController?.document }
    internal var inlineEditorForTesting: NSTextField? { annotationController?.inlineEditorForTesting }
    internal var annotationBakeCountForTesting: Int { annotationController?.bakeCountForTesting ?? 0 }
    internal var hasAnnotationControllerForTesting: Bool { annotationController != nil }
    internal var activeAnnotationToolForTesting: AnnotationTool? { annotationController?.activeTool }
    internal var currentAnnotationCursorForTesting: NSCursor? { annotationController?.lastCursorForTesting }
    internal var mosaicCacheForTesting: MosaicImageCache? { annotationController?.mosaicCacheForTesting }
    internal var hasUncompressedAnnotationBaseImageForTesting: Bool {
        annotationController?.hasUncompressedBaseImageForTesting ?? false
    }
    internal var compressedAnnotationBaseImageBytesForTesting: Int {
        annotationController?.compressedBaseImageBytesForTesting ?? 0
    }
    internal var isCheatSheetVisibleForTesting: Bool { cheatSheetPanel != nil }
    internal var cheatSheetPanelForTesting: NSPanel? { cheatSheetPanel }
    internal var cheatSheetViewForTesting: ShortcutCheatSheetView? {
        cheatSheetPanel?.contentView?.subviews.compactMap { $0 as? ShortcutCheatSheetView }.first
    }
    internal var textSelectionViewForTesting: NSTextView? { pinView.textSelectionViewForTesting }
    internal var textSelectionScrollViewForTesting: NSScrollView? { pinView.textSelectionScrollView }
    internal var hoverToolbarButtonForTesting: NSButton? { pinView.hoverToolbarButton }
    internal var hoverCloseButtonForTesting: NSButton? { pinView.hoverCloseButton }
    internal var imageLayerForTesting: CALayer { pinView.imageLayer }
    internal var contentOpacityForTesting: CGFloat { pinView.contentOpacity }
    internal var borderLayerForTesting: CALayer { pinView.borderLayerForTesting }
    internal var annotationOverlayViewForTesting: NSView { pinView.annotationOverlayViewForTesting }
    internal var clickThroughBadgeForTesting: NSView { pinView.clickThroughBadgeForTesting }
    internal var hudViewForTesting: NSView { pinView.hudViewForTesting }
    internal var hasHoverToolbarButtonForTesting: Bool { pinView.hoverToolbarControl != nil }
    internal var hasHoverCloseButtonForTesting: Bool { pinView.hoverCloseControl != nil }
    internal var hasClickThroughBadgeForTesting: Bool { pinView.clickThroughBadge != nil }
    internal var hasHUDViewForTesting: Bool { pinView.hudView != nil }
    internal var accessibilityUpdateCountForTesting: Int { pinView.accessibilityUpdateCountForTesting }
    internal var auxiliaryLayoutCountForTesting: Int { pinView.auxiliaryLayoutCountForTesting }
    internal var hasTransparentCornersForTesting: Bool { pinView.hasTransparentCornersForTesting }
    internal var lastHUDTextForTesting: String? { pinView.lastHUDText }
}
