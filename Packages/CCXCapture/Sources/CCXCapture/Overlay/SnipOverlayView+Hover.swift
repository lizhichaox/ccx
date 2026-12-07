import AppKit

extension SnipOverlayView {
    // MARK: - Hover Tracking & Tier 2 AX Refinement

    /// Returns whether this view currently displays or tracks any active hover highlight, magnifier, or AX state.
    var hasActiveHoverState: Bool {
        lastMousePoint != nil
            || lastTier1LocalRect != nil
            || lastRefinedLocalRect != nil
            || lastRefinedIsOverlayElement
            || lastAXQueryPoint != nil
            || hasInFlightAXQuery
            || lastSampledPixel != nil
            || currentSample != nil
            || pendingShiftColorCycle
            || (machine.isHovering && machine.highlightedRect != nil)
            || !magnifier.isHidden
            || !sizeLabel.isHidden
    }

    /// Clears hover highlights, magnifier, and AX state when the cursor leaves this display.
    func clearHover() {
        guard hasActiveHoverState else {
            lastCursorKind = nil
            return
        }
        pendingShiftColorCycle = false
        bumpAXEpoch(cancelPending: hasInFlightAXQuery)
        lastMousePoint = nil
        lastTier1LocalRect = nil
        lastRefinedLocalRect = nil
        lastRefinedIsOverlayElement = false
        lastAXQueryPoint = nil
        lastSampledPixel = nil
        lastCursorKind = nil
        lastAppliedCursor = nil
        didSetSystemCursor = false
        if machine.isHovering {
            machine.updateHover(detectedRect: nil)
        }
        refresh()
    }

    /// Seeds hover detection and the magnifier at the current mouse location.
    func primeWithMouseLocation(_ globalPoint: CGPoint, allowClosedEdge: Bool = true) {
        let local = toLocal(globalPoint)
        guard containsPoint(local, allowClosedEdge: allowClosedEdge) else {
            clearHover()
            return
        }
        handleHover(at: clampedLocalPoint(local))
    }

    /// Applies a Tier 2 (AX) element rect (or `nil` when no sub-element matched) while hovering.
    func applyRefinedElementRect(
        _ globalRect: CGRect?,
        forGlobalPoint globalPoint: CGPoint,
        isOverlayElement: Bool = false,
        epoch: UInt64? = nil
    ) {
        if let epoch, epoch != axEpoch { return }
        guard machine.isHovering, let current = lastMousePoint else { return }

        let localQueryPoint = toLocal(globalPoint)
        if let lastQuery = lastAXQueryPoint,
           hypot(localQueryPoint.x - lastQuery.x, localQueryPoint.y - lastQuery.y) < 0.5 {
            hasInFlightAXQuery = false
        }

        if let globalRect {
            guard !globalRect.isNull,
                  !globalRect.isInfinite,
                  globalRect.origin.x.isFinite,
                  globalRect.origin.y.isFinite,
                  globalRect.size.width.isFinite,
                  globalRect.size.height.isFinite
            else { return }
            let localRect = globalRect.standardized.offsetBy(dx: -snapshot.screenFrame.minX, dy: -snapshot.screenFrame.minY)
            guard localRect.insetBy(dx: -1, dy: -1).contains(current) else { return }
            if isOverlayElement {
                if let shouldQuery = shouldQueryElementRect, !shouldQuery(toGlobal(current)) {
                    return
                }
            } else if let tier1 = lastTier1LocalRect {
                guard tier1.insetBy(dx: -2, dy: -2).contains(localRect) else { return }
            }

            // Prevent a stale outer container queried outside the active refined element from
            // bouncing the highlight back out once the cursor is already inside the smaller element.
            if let existing = lastRefinedLocalRect,
               existing.contains(current),
               !existing.contains(localQueryPoint),
               localRect.insetBy(dx: -1, dy: -1).contains(existing),
               !rectsNearlyEqual(localRect, existing) {
                return
            }

            let clamped = localRect.intersection(bounds)
            guard !clamped.isNull, !clamped.isEmpty else { return }
            if rectsNearlyEqual(localRect, lastRefinedLocalRect) &&
               lastRefinedIsOverlayElement == isOverlayElement &&
               rectsNearlyEqual(clamped, machine.highlightedRect) {
                return
            }
            lastRefinedLocalRect = localRect
            lastRefinedIsOverlayElement = isOverlayElement
            machine.updateHover(detectedRect: localRect)
            refresh()
        } else {
            if let refined = lastRefinedLocalRect, refined.contains(current) {
                return
            }
            // Drop stale `nil` replies from an earlier gap point after a newer AX query has moved on.
            let referencePoint = lastAXQueryPoint ?? current
            if hypot(localQueryPoint.x - referencePoint.x, localQueryPoint.y - referencePoint.y) > Self.axRequeryDistance {
                return
            }
            if lastRefinedLocalRect != nil {
                lastRefinedLocalRect = nil
                lastRefinedIsOverlayElement = false
                machine.updateHover(detectedRect: lastTier1LocalRect ?? bounds)
                refresh()
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        handleHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        if (shouldBecomeKeyOnHover?() ?? true) && window?.isKeyWindow == false {
            window?.makeKey()
            if !isEditingText {
                window?.makeFirstResponder(self)
            }
        }
        lastCursorKind = nil
        handleHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        if window != nil {
            if containsPoint(toLocal(NSEvent.mouseLocation), allowClosedEdge: true) {
                return
            }
        } else {
            let local = convert(event.locationInWindow, from: nil)
            guard !containsPoint(local, allowClosedEdge: true) else { return }
        }
        if machine.isHovering {
            clearHover()
        } else {
            lastMousePoint = nil
            lastAXQueryPoint = nil
            lastCursorKind = nil
            refresh()
        }
    }

    func handleHover(at point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite else { return }
        lastMousePoint = point
        guard machine.isHovering else {
            updateCursor()
            return
        }
        onHoverActive?()
        if (shouldBecomeKeyOnHover?() ?? true) && window?.isKeyWindow == false {
            window?.makeKey()
            if !isEditingText {
                window?.makeFirstResponder(self)
            }
        }

        let global = toGlobal(point)
        let tier1Global: CGRect?
        let canRequestAX: Bool
        if let hoverTargetProvider {
            let lookup = hoverTargetProvider(global)
            tier1Global = lookup.windowRect
            canRequestAX = lookup.shouldQueryAX
        } else {
            tier1Global = hoverRectProvider?(global)
            canRequestAX = shouldQueryElementRect?(global) ?? (tier1Global != nil)
        }
        let tier1Local = tier1Global.map {
            $0.offsetBy(dx: -snapshot.screenFrame.minX, dy: -snapshot.screenFrame.minY)
        }
        let sameWindow = rectsNearlyEqual(tier1Local, lastTier1LocalRect)
        lastTier1LocalRect = tier1Local

        var forceAXRequery = false
        if !canRequestAX {
            bumpAXEpoch(cancelPending: hasInFlightAXQuery)
            lastRefinedLocalRect = nil
            lastRefinedIsOverlayElement = false
            lastAXQueryPoint = nil
            machine.updateHover(detectedRect: tier1Local ?? bounds)
        } else if !sameWindow {
            if lastRefinedIsOverlayElement,
               let refined = lastRefinedLocalRect,
               refined.contains(point) {
                // Keep a fallback overlay card stable when crossing an underlying window boundary
                // and immediately re-verify via AX rather than flashing the window behind it.
                machine.updateHover(detectedRect: refined)
                forceAXRequery = true
            } else {
                bumpAXEpoch(cancelPending: hasInFlightAXQuery)
                lastRefinedLocalRect = nil
                lastRefinedIsOverlayElement = false
                lastAXQueryPoint = nil
                machine.updateHover(detectedRect: tier1Local ?? bounds)
            }
        } else if let refined = lastRefinedLocalRect {
            if refined.contains(point) {
                machine.updateHover(detectedRect: refined)
            } else {
                let canBridgeGap = (tier1Local != nil || lastRefinedIsOverlayElement) &&
                    refined.insetBy(dx: -Self.axGapBridgeMargin, dy: -Self.axGapBridgeMargin).contains(point)
                if canBridgeGap {
                    machine.updateHover(detectedRect: refined)
                    // Stepping across the element edge by < axRequeryDistance must still trigger AX
                    // so the stale element does not remain pinned in the gap bridge indefinitely.
                    if let prevQuery = lastAXQueryPoint, refined.contains(prevQuery) {
                        forceAXRequery = true
                    }
                } else {
                    lastRefinedLocalRect = nil
                    lastRefinedIsOverlayElement = false
                    machine.updateHover(detectedRect: tier1Local ?? bounds)
                    forceAXRequery = true
                }
            }
        } else {
            machine.updateHover(detectedRect: tier1Local ?? bounds)
        }

        if canRequestAX && (forceAXRequery || shouldRequestAX(at: point)) {
            lastAXQueryPoint = point
            hasInFlightAXQuery = true
            elementRectRequester?(global)
        }
        refresh()
    }

    func bumpAXEpoch(cancelPending: Bool) {
        axEpoch &+= 1
        if cancelPending {
            hasInFlightAXQuery = false
            cancelElementRectRequests?()
        }
    }

    private func shouldRequestAX(at point: CGPoint) -> Bool {
        guard let prev = lastAXQueryPoint else { return true }
        return hypot(point.x - prev.x, point.y - prev.y) >= Self.axRequeryDistance
    }
}
