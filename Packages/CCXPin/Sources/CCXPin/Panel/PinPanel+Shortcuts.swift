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

    private func shouldSuppressScrollDuringMagnify() -> Bool {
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
        if let controller = annotationController,
           controller.isToolbarVisible,
           !isOpacityModifier,
           controller.handleScrollThickness(event, on: self) {
            return
        }
        guard event.momentumPhase.isEmpty else { return }
        if !isOpacityModifier && shouldSuppressScrollDuringMagnify() {
            return
        }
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
        let isEditingAnnotationText = annotationController?.isEditingText == true
        if !isEditingAnnotationText && Self.isQuestionMarkKeyEvent(event) {
            toggleCheatSheet()
            return true
        }
        if event.keyCode == 53, cheatSheetPanel != nil {
            dismissCheatSheet()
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

    private func presentCheatSheet() {
        guard cheatSheetPanel == nil, !didClose else { return }
        let hudView = ShortcutCheatSheetView(entries: ShortcutCheatSheetView.pinWindowEntries)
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

    // MARK: - Context Menu

    func makeContextMenu() -> NSMenu {
        let menu = NSMenu(title: CCXL10n.text("Pin", zh: "贴图"))
        menu.autoenablesItems = false
        if canShowAnnotationToolbar {
            let toolbarItem = menuItem(
                isToolbarVisible
                    ? CCXL10n.text("Hide Toolbar", zh: "收起工具栏")
                    : CCXL10n.text("Show Toolbar", zh: "显示工具栏"),
                #selector(toggleAnnotationToolbarFromMenu(_:)),
                key: "e",
                symbol: isToolbarVisible ? "checkmark.circle" : "pencil.tip.crop.circle"
            )
            toolbarItem.keyEquivalentModifierMask = []
            menu.addItem(toolbarItem)
            menu.addItem(.separator())
        }
        let hasTextSelection = isTextSelectionActive && (pinView.textSelectionViewForTesting?.selectedRange().length ?? 0) > 0
        if hasTextSelection {
            menu.addItem(menuItem(
                CCXL10n.text("Copy Selection", zh: "拷贝选中文本"),
                #selector(copySelectedTextFromMenu(_:)),
                key: "c",
                symbol: "doc.on.doc"
            ))
        }
        menu.addItem(menuItem(
            CCXL10n.text("Copy", zh: "拷贝"),
            #selector(copyPin(_:)),
            key: hasTextSelection ? "" : "c",
            symbol: "doc.on.doc"
        ))
        switch content {
        case .image:
            let ocrItem = menuItem(
                CCXL10n.text("Copy Text (OCR)", zh: "识别文字 (OCR)"),
                #selector(recognizeTextFromMenu(_:)),
                key: "t",
                symbol: "text.viewfinder"
            )
            ocrItem.keyEquivalentModifierMask = []
            menu.addItem(ocrItem)
        case .color:
            menu.addItem(menuItem(CCXL10n.text("Copy HEX", zh: "拷贝 HEX"), #selector(copyHexColor(_:)), symbol: "number"))
            menu.addItem(menuItem(CCXL10n.text("Copy RGB", zh: "拷贝 RGB"), #selector(copyRGBColor(_:)), symbol: "paintpalette"))
            menu.addItem(menuItem(CCXL10n.text("Copy HSL", zh: "拷贝 HSL"), #selector(copyHSLColor(_:)), symbol: "dial.medium"))
        case .text:
            let selectItem = menuItem(
                isTextSelectionActive
                    ? CCXL10n.text("Done Selecting", zh: "完成选择")
                    : CCXL10n.text("Select Text", zh: "选择文本"),
                #selector(toggleTextSelectionFromMenu(_:)),
                key: "e",
                symbol: isTextSelectionActive ? "checkmark.circle" : "text.cursor"
            )
            selectItem.keyEquivalentModifierMask = []
            selectItem.isEnabled = !state.isThumbnail && !state.isClickThrough
            menu.addItem(selectItem)
        }
        menu.addItem(menuItem(CCXL10n.text("Save PNG", zh: "保存 PNG"), #selector(savePin(_:)), key: "s", symbol: "square.and.arrow.down"))
        let quickSave = menuItem(CCXL10n.text("Quick Save PNG", zh: "快速保存 PNG"), #selector(quickSavePin(_:)), key: "s", symbol: "arrow.down.circle")
        quickSave.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(quickSave)
        menu.addItem(menuItem(CCXL10n.text("Duplicate", zh: "创建副本"), #selector(duplicatePin(_:)), key: "d", symbol: "plus.square.on.square"))
        menu.addItem(.separator())

        let resetZoomItem = menuItem(CCXL10n.text("Reset Zoom (100%)", zh: "实际大小 (100%)"), #selector(resetZoom(_:)), key: "0", symbol: "1.magnifyingglass")
        resetZoomItem.isEnabled = !state.isThumbnail
        menu.addItem(resetZoomItem)

        let rotateCW = menuItem(CCXL10n.text("Rotate 90°", zh: "顺时针旋转 90°"), #selector(rotate90(_:)), key: "r", symbol: "rotate.right")
        rotateCW.keyEquivalentModifierMask = []
        rotateCW.isEnabled = !state.isThumbnail
        menu.addItem(rotateCW)

        let rotateCCW = menuItem(CCXL10n.text("Rotate 90° CCW", zh: "逆时针旋转 90°"), #selector(rotate270(_:)), key: "r", symbol: "rotate.left")
        rotateCCW.keyEquivalentModifierMask = [.shift]
        rotateCCW.isEnabled = !state.isThumbnail
        menu.addItem(rotateCCW)

        let flipH = menuItem(
            CCXL10n.text("Flip Horizontal", zh: "水平翻转"),
            #selector(flipHorizontalFromMenu(_:)),
            key: "h",
            symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right"
        )
        flipH.keyEquivalentModifierMask = []
        flipH.state = state.isFlippedHorizontally ? .on : .off
        flipH.isEnabled = !state.isThumbnail
        menu.addItem(flipH)

        let flipV = menuItem(
            CCXL10n.text("Flip Vertical", zh: "垂直翻转"),
            #selector(flipVerticalFromMenu(_:)),
            key: "v",
            symbol: "arrow.up.and.down.righttriangle.up.righttriangle.down"
        )
        flipV.keyEquivalentModifierMask = []
        flipV.state = state.isFlippedVertically ? .on : .off
        flipV.isEnabled = !state.isThumbnail
        menu.addItem(flipV)

        let resetAll = menuItem(CCXL10n.text("Reset All Transforms", zh: "重置全部变换"), #selector(resetAllFromMenu(_:)), key: "0", symbol: "arrow.counterclockwise")
        resetAll.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(resetAll)

        let opacityTitle = CCXL10n.text("Opacity", zh: "不透明度")
        let opacityItem = NSMenuItem(title: opacityTitle, action: nil, keyEquivalent: "")
        opacityItem.image = NSImage(systemSymbolName: "circle.lefthalf.filled", accessibilityDescription: nil)
        let opacityMenu = NSMenu(title: opacityTitle)
        for percent in [100, 80, 60, 40, 20] {
            let item = menuItem("\(percent)%", #selector(setOpacityFromMenu(_:)), tag: percent)
            item.state = abs(state.opacity * 100 - CGFloat(percent)) < 1 ? .on : .off
            opacityMenu.addItem(item)
        }
        opacityItem.submenu = opacityMenu
        menu.addItem(opacityItem)
        menu.addItem(.separator())

        let clickThrough = menuItem(CCXL10n.text("Toggle Click-Through", zh: "鼠标穿透"), #selector(toggleClickThroughFromMenu(_:)), symbol: "cursorarrow.click")
        clickThrough.state = state.isClickThrough ? .on : .off
        menu.addItem(clickThrough)
        let thumbnail = menuItem(CCXL10n.text("Toggle Thumbnail", zh: "缩略图模式"), #selector(toggleThumbnailFromMenu(_:)), symbol: "rectangle.compress.vertical")
        thumbnail.state = state.isThumbnail ? .on : .off
        menu.addItem(thumbnail)
        let showBorder = menuItem(CCXL10n.text("Show Border", zh: "显示边框"), #selector(toggleBorderFromMenu(_:)), symbol: "square")
        showBorder.state = state.showsBorder ? .on : .off
        menu.addItem(showBorder)
        let showShadow = menuItem(CCXL10n.text("Show Shadow", zh: "显示阴影"), #selector(toggleShadowFromMenu(_:)), symbol: "shadow")
        showShadow.state = state.showsShadow ? .on : .off
        menu.addItem(showShadow)
        menu.addItem(.separator())
        menu.addItem(menuItem(CCXL10n.text("Close Pin", zh: "关闭贴图"), #selector(closePin(_:)), key: "w", symbol: "xmark.circle"))
        if canReopenClosedPinProvider?() == true {
            let reopenItem = menuItem(
                CCXL10n.text("Reopen Closed Pin", zh: "恢复刚关闭的贴图"),
                #selector(reopenClosedPinFromMenu(_:)),
                key: "t",
                symbol: "arrow.uturn.backward.circle"
            )
            reopenItem.keyEquivalentModifierMask = [.command, .shift]
            menu.addItem(reopenItem)
        }
        let clickThroughCount = clickThroughCountProvider?() ?? 0
        if clickThroughCount > 0 {
            menu.addItem(menuItem(
                CCXL10n.text("Unlock Click-Through Pins (\(clickThroughCount))", zh: "解除全部穿透 (\(clickThroughCount))"),
                #selector(unlockAllClickThroughPins(_:)),
                symbol: "lock.open"
            ))
        }
        menu.addItem(menuItem(CCXL10n.text("Hide All Pins", zh: "隐藏全部贴图"), #selector(hideAllPins(_:)), symbol: "eye.slash"))
        menu.addItem(menuItem(CCXL10n.text("Close All Pins", zh: "关闭全部贴图"), #selector(closeAllPins(_:)), symbol: "xmark.square"))
        return menu
    }

    private func menuItem(
        _ title: String,
        _ action: Selector,
        key: String = "",
        tag: Int = 0,
        symbol: String? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.tag = tag
        if let symbol {
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        return item
    }

    @objc func copyPin(_ sender: Any?) { onCopy?(self) }
    @objc func copyHexColor(_ sender: Any?) { onCopyFormattedColor?(self, .hex) }
    @objc func copyRGBColor(_ sender: Any?) { onCopyFormattedColor?(self, .rgb) }
    @objc func copyHSLColor(_ sender: Any?) { onCopyFormattedColor?(self, .hsl) }
    @objc func recognizeTextFromMenu(_ sender: Any?) { onRecognizeText?(self) }
    @objc func savePin(_ sender: Any?) { onSave?(self) }
    @objc func quickSavePin(_ sender: Any?) { onQuickSave?(self) }
    @objc func duplicatePin(_ sender: Any?) { onDuplicate?(self) }
    @objc func toggleTextSelectionFromMenu(_ sender: Any?) { setTextSelectionActive(!isTextSelectionActive) }
    @objc func copySelectedTextFromMenu(_ sender: Any?) {
        guard let textView = pinView.textSelectionViewForTesting, textView.selectedRange().length > 0 else { return }
        copySelectedRange(from: textView)
    }

    private func copySelectedRange(from textView: NSTextView) {
        let range = textView.selectedRange()
        guard range.length > 0 else { return }
        let nsText = textView.string as NSString
        guard range.location + range.length <= nsText.length else { return }
        let selected = nsText.substring(with: range)
        if let onCopyText {
            onCopyText(selected)
        } else {
            textView.copy(nil)
        }
        flashHUD(CCXL10n.text("Copied Selection", zh: "已拷贝选中文本"))
    }

    @objc func reopenClosedPinFromMenu(_ sender: Any?) { onReopenClosedPin?() }
    @objc func toggleAnnotationToolbarFromMenu(_ sender: Any?) {
        if isToolbarVisible {
            closeToolbar(commit: true)
        } else {
            if state.isThumbnail {
                toggleThumbnail()
            }
            showAnnotationToolbar()
        }
    }
    @objc func resetZoom(_ sender: Any?) { setZoom(1) }
    @objc func rotate90(_ sender: Any?) { rotateClockwise() }
    @objc func rotate270(_ sender: Any?) { rotateCounterClockwise() }
    @objc func flipHorizontalFromMenu(_ sender: Any?) { toggleFlipHorizontal() }
    @objc func flipVerticalFromMenu(_ sender: Any?) { toggleFlipVertical() }
    @objc func resetAllFromMenu(_ sender: Any?) { resetAllTransforms() }
    @objc func setOpacityFromMenu(_ sender: NSMenuItem) { setOpacity(CGFloat(sender.tag) / 100) }
    @objc func toggleClickThroughFromMenu(_ sender: Any?) { setClickThrough(!state.isClickThrough) }
    @objc func toggleThumbnailFromMenu(_ sender: Any?) { toggleThumbnail() }
    @objc func toggleBorderFromMenu(_ sender: Any?) { setShowsBorder(!state.showsBorder) }
    @objc func toggleShadowFromMenu(_ sender: Any?) { setShowsShadow(!state.showsShadow) }
    @objc func closePin(_ sender: Any?) {
        if isToolbarVisible {
            closeToolbar(commit: true)
        }
        close()
    }
    @objc func unlockAllClickThroughPins(_ sender: Any?) { onUnlockAllClickThrough?() }
    @objc func hideAllPins(_ sender: Any?) { onHideAll?() }
    @objc func closeAllPins(_ sender: Any?) { onCloseAll?() }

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
