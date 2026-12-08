import AppKit
import CCXCore
import Foundation

extension RecordingBorderView {
    // MARK: - Mouse & Keyboard

    override func mouseEntered(with event: NSEvent) {
        guard isInteractive else { return }
        lastMousePoint = convert(event.locationInWindow, from: nil)
        lastCursorKind = nil
        updateCursor()
    }

    override func mouseMoved(with event: NSEvent) {
        guard isInteractive else { return }
        lastMousePoint = convert(event.locationInWindow, from: nil)
        updateCursor()
    }

    override func mouseExited(with event: NSEvent) {
        guard isInteractive, !adjuster.isInteracting else { return }
        lastMousePoint = nil
        lastCursorKind = nil
        NSCursor.arrow.set()
    }

    override func cursorUpdate(with event: NSEvent) {
        guard isInteractive else {
            super.cursorUpdate(with: event)
            return
        }
        lastCursorKind = nil
        updateCursor()
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractive else {
            super.mouseDown(with: event)
            return
        }
        window?.makeKey()
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        lastMousePoint = point
        isShiftDown = event.modifierFlags.contains(.shift)
        adjuster.mouseDown(at: point)
        render()
        updateCursor()
        if adjuster.isInteracting {
            onInteractionStateChanged?(true)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isInteractive, adjuster.isInteracting else {
            super.mouseDragged(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        lastMousePoint = point
        let previousActiveRect = adjuster.activeRect
        let wasShiftDown = isShiftDown
        let constrain = event.modifierFlags.contains(.shift)
        isShiftDown = constrain
        adjuster.mouseDragged(to: point, constrainSquare: constrain, moveOrigin: isSpaceDown)
        let nextActiveRect = adjuster.activeRect
        let updated = currentRegion.updating(localRect: nextActiveRect)
        if updated != currentRegion {
            currentRegion = updated
            onRegionChanged?(updated)
        }
        if nextActiveRect != previousActiveRect {
            render()
        } else if wasShiftDown != constrain {
            updateSizeLabel(for: nextActiveRect)
        }
        updateCursor()
    }

    override func mouseUp(with event: NSEvent) {
        guard isInteractive, adjuster.isInteracting else {
            super.mouseUp(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        lastMousePoint = point
        adjuster.mouseUp(at: point)
        isSpaceDown = false
        isShiftDown = false
        let updated = currentRegion.updating(localRect: adjuster.rect)
        if updated != currentRegion {
            currentRegion = updated
            onRegionChanged?(updated)
        }
        render()
        updateCursor()
        onInteractionStateChanged?(false)
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        if event.keyCode == 49 && isInteractive && adjuster.isInteracting {
            if adjuster.isRedrawing && !isSpaceDown {
                isSpaceDown = true
                updateSizeLabel(for: adjuster.activeRect)
            }
            return true
        }
        return false
    }

    override func keyDown(with event: NSEvent) {
        if handleKeyDown(event) {
            return
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            let wasDown = isSpaceDown
            isSpaceDown = false
            if wasDown && isInteractive {
                updateSizeLabel(for: adjuster.activeRect)
            }
            return
        }
        super.keyUp(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        let shift = event.modifierFlags.contains(.shift)
        guard shift != isShiftDown else {
            super.flagsChanged(with: event)
            return
        }
        isShiftDown = shift
        guard isInteractive else { return }
        switch adjuster.interaction {
        case .redrawing, .resizing:
            if let point = lastMousePoint {
                let previousActiveRect = adjuster.activeRect
                adjuster.mouseDragged(to: point, constrainSquare: shift, moveOrigin: isSpaceDown)
                let nextActiveRect = adjuster.activeRect
                let updated = currentRegion.updating(localRect: nextActiveRect)
                if updated != currentRegion {
                    currentRegion = updated
                    onRegionChanged?(updated)
                }
                if nextActiveRect != previousActiveRect {
                    render()
                } else {
                    updateSizeLabel(for: nextActiveRect)
                }
                updateCursor()
            } else {
                updateSizeLabel(for: adjuster.activeRect)
            }
        case .idle, .moving:
            break
        }
    }

    // MARK: - Size Pill & Cursor

    private func formattedSizeLabelText(for rect: CGRect) -> String {
        let liveRegion = currentRegion.updating(localRect: rect)
        let pixelSize = liveRegion.pixelSize(for: settings.format)
        var display = "\(Int(pixelSize.width)) × \(Int(pixelSize.height)) · \(settings.effectiveFPS) fps"
        switch adjuster.interaction {
        case let .redrawing(_, _, _, didExceedThreshold):
            if didExceedThreshold {
                if isSpaceDown {
                    let moveHint = CCXL10n.text("Move", zh: "移动")
                    display = "\(display) · \(moveHint)"
                } else if isShiftDown {
                    display = "\(display) · 1:1"
                }
            }
        case let .resizing(_, handle):
            if isShiftDown && handle.isCorner {
                display = "\(display) · 1:1"
            }
        case .idle, .moving:
            break
        }
        return " \(display) "
    }

    func updateSizeLabel(for rect: CGRect) {
        let formatted = formattedSizeLabelText(for: rect)
        if formatted != lastSizeLabelText {
            lastSizeLabelText = formatted
            sizeLabel.stringValue = formatted
            sizeLabel.sizeToFit()
        }

        let labelSize = sizeLabel.frame.size
        let usableMaxY = max(bounds.minY, bounds.maxY - topInset)
        let maxOriginX = max(bounds.minX + 4, bounds.maxX - labelSize.width - 4)
        let maxOriginY = max(bounds.minY + 4, usableMaxY - labelSize.height - 4)

        func clampedOrigin(_ raw: CGPoint) -> CGPoint {
            CGPoint(
                x: min(max(raw.x, bounds.minX + 4), maxOriginX),
                y: min(max(raw.y, bounds.minY + 4), maxOriginY)
            )
        }

        var origin = CGPoint(x: rect.minX, y: rect.maxY + 6)
        if origin.y + labelSize.height > usableMaxY {
            let insideTopY = min(rect.maxY, usableMaxY) - labelSize.height - 6
            origin.y = insideTopY >= rect.minY ? insideTopY : rect.minY - labelSize.height - 6
        }
        origin = clampedOrigin(origin)

        if let hudScreen = hudFrameInScreen,
           !hudScreen.isNull, !hudScreen.isInfinite,
           hudScreen.width > 0, hudScreen.height > 0 {
            let hudLocal = CGRect(
                x: hudScreen.minX - currentRegion.displayFrame.minX,
                y: hudScreen.minY - currentRegion.displayFrame.minY,
                width: hudScreen.width,
                height: hudScreen.height
            )
            let paddedHUD = hudLocal.insetBy(dx: -4, dy: -4)
            let proposed = CGRect(origin: origin, size: labelSize)
            if proposed.intersects(paddedHUD) {
                let insideTop = clampedOrigin(CGPoint(x: rect.minX + 6, y: min(rect.maxY, usableMaxY) - labelSize.height - 6))
                let insideBottom = clampedOrigin(CGPoint(x: rect.minX + 6, y: rect.minY + 6))
                let belowSelection = clampedOrigin(CGPoint(x: rect.minX, y: rect.minY - labelSize.height - 6))
                let candidates = [insideTop, insideBottom, belowSelection]
                if let clearOrigin = candidates.first(where: { !CGRect(origin: $0, size: labelSize).intersects(paddedHUD) }) {
                    origin = clearOrigin
                } else {
                    origin = insideTop
                }
            }
        }

        sizeLabel.setFrameOrigin(origin)
        if sizeLabel.isHidden { sizeLabel.isHidden = false }
    }

    func updateCursor() {
        guard isInteractive else {
            applyCursor(.arrow, cursor: .arrow)
            return
        }
        let (kind, cursor): (CursorKind, NSCursor)
        switch adjuster.interaction {
        case .moving:
            (kind, cursor) = (.closedHand, .closedHand)
        case let .resizing(_, handle):
            (kind, cursor) = (.resize(handle), Self.cursor(for: handle))
        case .redrawing:
            (kind, cursor) = (.crosshair, .crosshair)
        case .idle:
            guard let point = lastMousePoint else { return }
            switch adjuster.hitTarget(at: point) {
            case let .handle(handle): (kind, cursor) = (.resize(handle), Self.cursor(for: handle))
            case .interior: (kind, cursor) = (.openHand, .openHand)
            case .outside: (kind, cursor) = (.crosshair, .crosshair)
            }
        }
        applyCursor(kind, cursor: cursor)
    }

    private func applyCursor(_ kind: CursorKind, cursor: NSCursor) {
        guard kind != lastCursorKind || NSCursor.current != cursor else { return }
        lastCursorKind = kind
        cursor.set()
    }

    private static func cursor(for handle: RecordingResizeHandle) -> NSCursor {
        let position: NSCursor.FrameResizePosition = switch handle {
        case .topLeft: .topLeft
        case .top: .top
        case .topRight: .topRight
        case .right: .right
        case .bottomRight: .bottomRight
        case .bottom: .bottom
        case .bottomLeft: .bottomLeft
        case .left: .left
        }
        return NSCursor.frameResize(position: position, directions: .all)
    }
}
