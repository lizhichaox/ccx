import AppKit
import CCXAnnotate
import CCXCore
import ScreenCaptureKit

extension SnipOverlayController {
    // MARK: - Adaptive Window-Corner Silhouette Prefetch

    func hasSilhouetteSource(for windowID: CGWindowID) -> Bool {
        resolvedSilhouettes.keys.contains(windowID)
            || silhouetteTasks[windowID] != nil
            || shareableWindows[windowID] != nil
            || silhouetteProvider != nil
    }

    private static func estimatedSilhouetteBytes(_ silhouette: CapturedWindowSilhouette?) -> Int {
        guard let image = silhouette?.image else { return 0 }
        let (pixels, pOverflow) = image.width.multipliedReportingOverflow(by: image.height)
        guard !pOverflow else { return Int.max / 4 }
        let (bytes, bOverflow) = pixels.multipliedReportingOverflow(by: 4)
        return bOverflow ? Int.max / 4 : bytes
    }

    private func cacheResolvedSilhouette(_ silhouette: CapturedWindowSilhouette?, for windowID: CGWindowID) {
        if let prevBytes = resolvedSilhouetteBytes.removeValue(forKey: windowID) {
            totalCachedSilhouetteBytes = max(0, totalCachedSilhouetteBytes - prevBytes)
        }
        let bytes = Self.estimatedSilhouetteBytes(silhouette)
        resolvedSilhouettes[windowID] = silhouette
        resolvedSilhouetteBytes[windowID] = bytes
        totalCachedSilhouetteBytes += bytes
        resolvedSilhouetteOrder.removeAll { $0 == windowID }
        resolvedSilhouetteOrder.append(windowID)
        while resolvedSilhouetteOrder.count > Self.maxCachedSilhouettes
            || (resolvedSilhouetteOrder.count > 1 && totalCachedSilhouetteBytes > Self.maxCachedSilhouetteBytes) {
            let evicted = resolvedSilhouetteOrder.removeFirst()
            resolvedSilhouettes.removeValue(forKey: evicted)
            if let evictedBytes = resolvedSilhouetteBytes.removeValue(forKey: evicted) {
                totalCachedSilhouetteBytes = max(0, totalCachedSilhouetteBytes - evictedBytes)
            }
        }
    }

    private func cancelSupersededSilhouetteTasks(keeping activeWindowID: CGWindowID?) {
        guard !isFinishing else { return }
        for (wid, task) in silhouetteTasks where wid != activeWindowID {
            task.cancel()
            silhouetteTasks.removeValue(forKey: wid)
        }
    }

    private func expectedQuartzFrame(for appKitFrame: CGRect) -> CGRect? {
        let primaryHeight = detector.cachedPrimaryScreenHeight
        guard primaryHeight > 0 else { return nil }
        return CoordinateConverter.appKitToQuartz(appKitFrame, primaryScreenHeight: primaryHeight)
    }

    func ensureSilhouetteTask(
        for windowID: CGWindowID,
        expectedAppKitFrame: CGRect,
        scale: CGFloat
    ) -> Task<CapturedWindowSilhouette?, Never>? {
        if let existing = silhouetteTasks[windowID] {
            return existing
        }
        let provider = silhouetteProvider
        let windowBox = shareableWindows[windowID]
        guard provider != nil || windowBox != nil else { return nil }
        let expectedQuartz = expectedQuartzFrame(for: expectedAppKitFrame)

        let task = Task<CapturedWindowSilhouette?, Never>(priority: .userInitiated) {
            let result: CapturedWindowSilhouette?
            if let provider {
                result = await provider(windowID, scale)
            } else if let windowBox {
                result = await ScreenSnapshotEngine.captureWindowSilhouetteWithMetadata(
                    window: windowBox.value,
                    scale: scale,
                    expectedQuartzFrame: expectedQuartz
                )
            } else {
                result = nil
            }
            return result
        }
        silhouetteTasks[windowID] = task
        Task { @MainActor [weak self] in
            let silhouette = await task.value
            guard let self, !self.isClosed, self.silhouetteTasks[windowID] == task else { return }
            self.silhouetteTasks.removeValue(forKey: windowID)
            self.cacheResolvedSilhouette(silhouette, for: windowID)
        }
        return task
    }

    func handleSelectionChanged(_ localRect: CGRect?, on view: SnipOverlayView) {
        let viewKey = ObjectIdentifier(view)
        previewUpdateTasks[viewKey]?.cancel()
        previewUpdateTasks[viewKey] = nil

        guard selectionMode == .snip,
              !isClosed,
              !isFinishing,
              let localRect
        else {
            cancelSupersededSilhouetteTasks(keeping: nil)
            return
        }

        let globalRect = localRect.offsetBy(
            dx: view.snapshot.screenFrame.minX,
            dy: view.snapshot.screenFrame.minY
        )
        guard let target = detector.matchingWindowCornerTarget(for: globalRect) else {
            cancelSupersededSilhouetteTasks(keeping: nil)
            return
        }
        let windowID = target.window.windowID
        cancelSupersededSilhouetteTasks(keeping: windowID)
        guard hasSilhouetteSource(for: windowID) else { return }

        // Fast synchronous path when this window's silhouette is already cached in the session.
        if let cached = resolvedSilhouettes[windowID] {
            resolvedSilhouetteOrder.removeAll { $0 == windowID }
            resolvedSilhouetteOrder.append(windowID)
            if let silhouette = cached,
               Self.silhouetteMatchesTarget(silhouette, target: target) {
                let radii = WindowCornerMaskExtractor.extractCornerRadii(
                    windowImage: silhouette.image,
                    windowFrame: target.backingWindowFrame,
                    selectionRect: globalRect,
                    eligibleCorners: target.eligibleCorners,
                    displayScale: silhouette.pointPixelScale
                )
                view.setAdaptiveCornerRadii(radii, forLocalRect: localRect)
            }
            return
        }

        guard let task = ensureSilhouetteTask(
            for: windowID,
            expectedAppKitFrame: target.backingWindowFrame,
            scale: view.snapshot.backingScaleFactor
        ) else {
            return
        }
        previewUpdateTasks[viewKey] = Task { @MainActor [weak self, weak view] in
            let silhouette = await task.value
            guard let self, let view, !self.isClosed, !self.isFinishing, !Task.isCancelled else { return }
            guard let silhouette,
                  Self.silhouetteMatchesTarget(silhouette, target: target)
            else { return }
            let radii = await Task.detached(priority: .userInitiated) {
                WindowCornerMaskExtractor.extractCornerRadii(
                    windowImage: silhouette.image,
                    windowFrame: target.backingWindowFrame,
                    selectionRect: globalRect,
                    eligibleCorners: target.eligibleCorners,
                    displayScale: silhouette.pointPixelScale
                )
            }.value
            guard !self.isClosed, !self.isFinishing, !Task.isCancelled else { return }
            view.setAdaptiveCornerRadii(radii, forLocalRect: localRect)
        }
    }

    private nonisolated static func silhouetteMatchesTarget(
        _ silhouette: CapturedWindowSilhouette,
        target: WindowCornerTarget
    ) -> Bool {
        abs(silhouette.contentSize.width - target.backingWindowFrame.width) <= WindowCornerMaskExtractor.windowSizeMatchTolerance
            && abs(silhouette.contentSize.height - target.backingWindowFrame.height) <= WindowCornerMaskExtractor.windowSizeMatchTolerance
    }

    /// Awaits an unstructured silhouette fetch with a hard wall-clock timeout and cancellation support
    /// so a stalled ScreenCaptureKit call never delays commit and closing cancels immediately.
    internal nonisolated static func awaitSilhouette(
        _ task: Task<CapturedWindowSilhouette?, Never>,
        timeoutNanoseconds: UInt64
    ) async -> CapturedWindowSilhouette? {
        await withTimeoutRace(timeout: .nanoseconds(Int64(clamping: timeoutNanoseconds))) {
            await task.value
        }
    }

    // MARK: - Image Export & Baking

    func finishImageExport(
        rect: CGRect,
        from view: SnipOverlayView,
        renderError: String,
        buildOutcome: @escaping @MainActor (SnipResult) -> SnipOutcome
    ) {
        let globalRect = rect.offsetBy(
            dx: view.snapshot.screenFrame.minX,
            dy: view.snapshot.screenFrame.minY
        )
        let cornerTarget = detector.matchingWindowCornerTarget(for: globalRect)

        guard let cornerTarget, hasSilhouetteSource(for: cornerTarget.window.windowID) else {
            completeImageExport(
                rect: rect,
                from: view,
                cornerTarget: cornerTarget,
                silhouette: nil,
                renderError: renderError,
                buildOutcome: buildOutcome
            )
            return
        }

        let windowID = cornerTarget.window.windowID
        if let cached = resolvedSilhouettes[windowID] {
            completeImageExport(
                rect: rect,
                from: view,
                cornerTarget: cornerTarget,
                silhouette: cached,
                renderError: renderError,
                buildOutcome: buildOutcome
            )
            return
        }

        guard let task = ensureSilhouetteTask(
            for: windowID,
            expectedAppKitFrame: cornerTarget.backingWindowFrame,
            scale: view.snapshot.backingScaleFactor
        ) else {
            completeImageExport(
                rect: rect,
                from: view,
                cornerTarget: cornerTarget,
                silhouette: nil,
                renderError: renderError,
                buildOutcome: buildOutcome
            )
            return
        }

        // Hide overlay panels immediately while awaiting the in-flight silhouette (bounded by 120ms).
        isFinishing = true
        for panel in panels { panel.orderOut(nil) }
        finishTask = Task { @MainActor [weak self, weak view] in
            let silhouette = await Self.awaitSilhouette(
                task,
                timeoutNanoseconds: Self.silhouetteCommitTimeoutNanoseconds
            )
            guard let self, let view, !self.isClosed, !Task.isCancelled else { return }
            self.finishTask = nil
            self.completeImageExport(
                rect: rect,
                from: view,
                cornerTarget: cornerTarget,
                silhouette: silhouette,
                renderError: renderError,
                buildOutcome: buildOutcome
            )
        }
    }

    private func completeImageExport(
        rect: CGRect,
        from view: SnipOverlayView,
        cornerTarget: WindowCornerTarget?,
        silhouette: CapturedWindowSilhouette?,
        renderError: String,
        buildOutcome: @MainActor (SnipResult) -> SnipOutcome
    ) {
        // The window may have changed after the preview cached a valid silhouette.
        let currentSilhouette: CapturedWindowSilhouette?
        if let silhouette, let cornerTarget, silhouetteProvider == nil {
            if let expected = expectedQuartzFrame(for: cornerTarget.backingWindowFrame),
               let live = ScreenSnapshotEngine.liveQuartzWindowBounds(for: cornerTarget.window.windowID),
               ScreenSnapshotEngine.windowBoundsMatch(live, expected) {
                currentSilhouette = silhouette
            } else {
                currentSilhouette = nil
            }
        } else {
            currentSilhouette = silhouette
        }
        let result = Self.makeResult(
            localRect: rect,
            snapshot: view.snapshot,
            document: view.annotations,
            mosaicCache: view.mosaicCache,
            cornerTarget: cornerTarget,
            windowSilhouette: currentSilhouette
        )
        if result != nil {
            onSelectionCommitted?(view.snapshot.displayID, rect)
        }
        let outcome = result.map(buildOutcome) ?? .failed(renderError)
        close()
        onFinish(outcome)
    }

    /// Crops the exact backing pixels for a view-local AppKit rect from a display snapshot.
    nonisolated static func makeResult(
        localRect: CGRect,
        snapshot: DisplaySnapshot,
        cornerTarget: WindowCornerTarget? = nil,
        windowSilhouette: CapturedWindowSilhouette? = nil,
        cornerMask: CGImage? = nil,
        detachFromSnapshot: Bool = false
    ) -> SnipResult? {
        let imageSize = CGSize(width: snapshot.image.width, height: snapshot.image.height)
        let pixelRect = CoordinateConverter.appKitLocalRectToImagePixelRect(
            localRect,
            screenSize: snapshot.screenFrame.size,
            imageSize: imageSize
        ).integral
        guard pixelRect.width >= 1, pixelRect.height >= 1, let cropped = snapshot.image.cropping(to: pixelRect) else {
            return nil
        }
        let scale = snapshot.screenFrame.width > 0 ? imageSize.width / snapshot.screenFrame.width : snapshot.backingScaleFactor
        let screenRect = localRect.offsetBy(dx: snapshot.screenFrame.minX, dy: snapshot.screenFrame.minY)
        let maskedImage = applyAdaptiveCornerMaskIfNeeded(
            to: cropped,
            globalRect: screenRect,
            cornerTarget: cornerTarget,
            windowSilhouette: windowSilhouette,
            cornerMask: cornerMask
        )
        // `CGImage.cropping(to:)` retains the entire full-display backing buffer/IOSurface.
        // Materialize a tightly-sized detached copy when unmasked and smaller than the display
        // (or explicitly requested, e.g. for ScrollCaptureRequest) so display snapshots free promptly.
        let finalImage: CGImage = if maskedImage === cropped {
            detachCroppedImage(cropped, from: snapshot.image, forceDetach: detachFromSnapshot)
        } else {
            maskedImage
        }
        return SnipResult(image: finalImage, scale: scale, screenRect: screenRect)
    }

    /// Copies `cropped` into a tightly-sized standalone 8-bit RGBA `CGImage` so pinned snips,
    /// history items, and scroll sessions never retain full-display GPU `IOSurface` framebuffers
    /// (including large `>= 75%` or HDR crops).
    nonisolated static func detachCroppedImage(
        _ cropped: CGImage,
        from fullImage: CGImage,
        forceDetach: Bool = false
    ) -> CGImage {
        _ = (fullImage, forceDetach)
        let cropW = cropped.width
        let cropH = cropped.height
        let (cropPixels, cropOverflow) = cropW.multipliedReportingOverflow(by: cropH)
        guard !cropOverflow, cropPixels > 0, cropPixels <= 150_000_000 else { return cropped }

        guard let context = WindowCornerMaskExtractor.makeOutputRGBAContext(
            width: cropW,
            height: cropH,
            matching: cropped
        ) else {
            return cropped
        }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropW, height: cropH))
        return context.makeImage() ?? cropped
    }

    /// Crops the exact backing pixels, bakes any committed annotations at full Retina resolution,
    /// and applies any resolved adaptive window-corner mask in-place inside the bake context so
    /// annotations crossing rounded corners are clipped without a second full-crop bitmap allocation.
    static func makeResult(
        localRect: CGRect,
        snapshot: DisplaySnapshot,
        document: AnnotationDocument?,
        mosaicCache: MosaicImageCache?,
        cornerTarget: WindowCornerTarget? = nil,
        windowSilhouette: CapturedWindowSilhouette? = nil,
        cornerMask: CGImage? = nil
    ) -> SnipResult? {
        guard let document, !document.items.isEmpty else {
            return makeResult(
                localRect: localRect,
                snapshot: snapshot,
                cornerTarget: cornerTarget,
                windowSilhouette: windowSilhouette,
                cornerMask: cornerMask
            )
        }
        let imageSize = CGSize(width: snapshot.image.width, height: snapshot.image.height)
        let rawPixelRect = CoordinateConverter.appKitLocalRectToImagePixelRect(
            localRect,
            screenSize: snapshot.screenFrame.size,
            imageSize: imageSize
        ).integral
        let imageBounds = CGRect(origin: .zero, size: imageSize)
        let pixelRect = rawPixelRect.standardized.intersection(imageBounds).integral
        guard !pixelRect.isNull, pixelRect.width >= 1, pixelRect.height >= 1 else { return nil }

        let scale = snapshot.screenFrame.width > 0 ? imageSize.width / snapshot.screenFrame.width : snapshot.backingScaleFactor
        let screenRect = localRect.offsetBy(dx: snapshot.screenFrame.minX, dy: snapshot.screenFrame.minY)

        // Pre-extract tiny corner patches (<= 72pt) so they can modulate the bake context in-place
        // without allocating a second full-crop bitmap buffer after baking.
        let extractedPatches: WindowCornerMaskExtractor.ExtractedCornerPatches?
        if cornerMask == nil,
           let cornerTarget,
           let windowSilhouette,
           Self.silhouetteMatchesTarget(windowSilhouette, target: cornerTarget) {
            extractedPatches = WindowCornerMaskExtractor.extractCornerPatches(
                windowImage: windowSilhouette.image,
                windowFrame: cornerTarget.backingWindowFrame,
                selectionRect: screenRect,
                eligibleCorners: cornerTarget.eligibleCorners,
                outputPixelSize: (width: Int(pixelRect.width), height: Int(pixelRect.height)),
                displayScale: windowSilhouette.pointPixelScale
            )
        } else {
            extractedPatches = nil
        }

        var appliedMaskInPlace = false
        guard let baked = AnnotationRenderer.bake(
            baseImage: snapshot.image,
            localSelectionRect: localRect,
            pixelCropRect: pixelRect,
            screenSize: snapshot.screenFrame.size,
            document: document,
            mosaicCache: mosaicCache,
            postProcessContext: extractedPatches.map { patches in
                { context in
                    appliedMaskInPlace = WindowCornerMaskExtractor.applyExtractedPatches(patches, in: context)
                }
            }
        ) else {
            return nil
        }

        let finalImage: CGImage
        if let cornerMask {
            finalImage = WindowCornerMaskExtractor.applyMask(cornerMask, to: baked)
        } else if appliedMaskInPlace {
            finalImage = baked
        } else {
            finalImage = applyAdaptiveCornerMaskIfNeeded(
                to: baked,
                globalRect: screenRect,
                cornerTarget: cornerTarget,
                windowSilhouette: windowSilhouette,
                cornerMask: nil
            )
        }
        return SnipResult(image: finalImage, scale: scale, screenRect: screenRect)
    }

    private nonisolated static func applyAdaptiveCornerMaskIfNeeded(
        to image: CGImage,
        globalRect: CGRect,
        cornerTarget: WindowCornerTarget?,
        windowSilhouette: CapturedWindowSilhouette?,
        cornerMask: CGImage?
    ) -> CGImage {
        if let cornerMask {
            return WindowCornerMaskExtractor.applyMask(cornerMask, to: image)
        }
        guard let cornerTarget,
              let windowSilhouette,
              silhouetteMatchesTarget(windowSilhouette, target: cornerTarget),
              let masked = WindowCornerMaskExtractor.extractAndApplyMask(
                  windowImage: windowSilhouette.image,
                  windowFrame: cornerTarget.backingWindowFrame,
                  selectionRect: globalRect,
                  eligibleCorners: cornerTarget.eligibleCorners,
                  to: image,
                  displayScale: windowSilhouette.pointPixelScale
              )
        else {
            return image
        }
        return masked
    }
}
