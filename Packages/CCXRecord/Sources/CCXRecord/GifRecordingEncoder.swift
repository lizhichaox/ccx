import Accelerate
import CCXCore
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import os

/// Disk-spooled animated GIF encoder backed by the pure-Swift streaming `StreamingGifWriter`.
///
/// Unique downscaled BGRA frames are fingerprinted directly from locked pixel buffers (both 1:1
/// and scaled paths) and streamed sequentially to an unlinked, `F_NOCACHE`, `0600` temporary
/// spool file descriptor. During `finish()`, frames are streamed one at a time through a single
/// reused BGRA buffer into `StreamingGifWriter` with O(1) resident memory (< 20 MB peak).
public final class GifRecordingEncoder: @unchecked Sendable {
    public static let defaultMaxFrameCount = 900
    /// 4 GiB disk spool budget (decoupled from process RAM so large screen areas keep full 900 frames).
    public static let defaultMaxSpoolBytes = 4 * 1024 * 1024 * 1024
    public static let defaultMaxBufferedBytes = defaultMaxSpoolBytes

    private static let maxDimension = 4_096
    private static let maxSourcePixelDimension = 16_384
    private static let maxFPS = 60
    private static let maxFrameDelay: TimeInterval = 4.0
    private static let minFrameDelay: TimeInterval = 0.02
    static let fingerprintGrid = 24
    static let identicalMeanChannelDelta: Double = 2.0
    static let maxPendingVideoFrames = 2
    private static let maxPendingImageFrames = 64

    struct PendingVideoFrame: Sendable {
        let pixelBuffer: UncheckedSendableBox<CVPixelBuffer>
        let pts: CMTime
    }

    struct PendingImageFrame: Sendable {
        let image: CGImage
        let pts: CMTime
    }

    enum PendingItem: Sendable {
        case video(PendingVideoFrame)
        case image(PendingImageFrame)
        case pause(CMTime)
        case resume(CMTime)
    }

    private struct SpooledFrameMeta {
        let offset: Int64
        let delaySeconds: TimeInterval
    }

    private struct PendingFrameMeta {
        let offset: Int64
        let startPTS: TimeInterval
    }

    struct GateState: Sendable {
        var items: [PendingItem] = []
        var pendingVideoCount = 0
        var pendingImageCount = 0
        var hasPoppedFirstVideo = false
        var isDrainScheduled = false
        var isPaused = false
        var isAcceptingInput = true
        var isCancelled = false
        var limitReached = false
        var droppedVideoFrames = 0
        var onLimitReached: (@Sendable () -> Void)?
        var onFinalizeProgress: (@Sendable (Double) -> Void)?
        var onBeforeEncodeFrameForTesting: (@Sendable (Int) -> Void)?
    }

    private let queue = DispatchQueue(label: "com.lizhichaox.ccx.gif-encoder", qos: .userInitiated)
    let gate: OSAllocatedUnfairLock<GateState>
    private let outputURL: URL
    private let spoolURL: URL
    let targetWidth: Int
    let targetHeight: Int
    let frameByteCount: Int
    private let minInterval: TimeInterval
    public let maxFrames: Int

    var spoolFD: Int32 = -1
    var nextSpoolOffset: Int64 = 0
    var currentFrameBuffer: [UInt8] = []
    private var drainScratch: [PendingItem] = []
    private var spooledFrames: [SpooledFrameMeta] = []
    var spoolWriteError: Error?

    private var activeWriter: StreamingGifWriter?
    var lazyScaleContext: CGContext?
    let rgbColorSpace: CGColorSpace

    private var timeline = RecordingTimeline()
    private var lastAcceptedPTS: TimeInterval?
    private var pendingFrame: PendingFrameMeta?
    private var pendingFingerprint: [UInt8]
    private var scratchFingerprint: [UInt8]
    private var lastObservedPTS: TimeInterval = 0
    private var delayCarry: TimeInterval = 0
    private var writtenFrames = 0
    private var materializedFrameCount = 0
    private var isFinished = false
    private var finishedDuration: TimeInterval = 0
    private var finishedError: Error?

    public var onLimitReached: (@Sendable () -> Void)? {
        get { gate.withLock { $0.onLimitReached } }
        set { gate.withLock { $0.onLimitReached = newValue } }
    }

    public var onFinalizeProgress: (@Sendable (Double) -> Void)? {
        get { gate.withLock { $0.onFinalizeProgress } }
        set { gate.withLock { $0.onFinalizeProgress = newValue } }
    }

    var onBeforeEncodeFrameForTesting: (@Sendable (Int) -> Void)? {
        get { gate.withLock { $0.onBeforeEncodeFrameForTesting } }
        set { gate.withLock { $0.onBeforeEncodeFrameForTesting = newValue } }
    }

    var droppedVideoFrameCountForTesting: Int {
        gate.withLock { $0.droppedVideoFrames }
    }

    var spoolFileURLForTesting: URL { spoolURL }

    public init(
        outputURL: URL,
        pixelSize: CGSize,
        fps: Int = 15,
        maxFrameCount: Int = GifRecordingEncoder.defaultMaxFrameCount,
        maxBufferedBytes: Int = GifRecordingEncoder.defaultMaxBufferedBytes,
        onLimitReached: (@Sendable () -> Void)? = nil,
        onFinalizeProgress: (@Sendable (Double) -> Void)? = nil
    ) throws {
        guard pixelSize.width.isFinite, pixelSize.height.isFinite,
              pixelSize.width > 0, pixelSize.height > 0
        else {
            throw RecordingError.encoderInitializationFailed
        }

        self.outputURL = outputURL
        self.spoolURL = outputURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(outputURL.lastPathComponent).spool")

        let clampedW = min(max(2.0, pixelSize.width.rounded()), Double(Self.maxDimension))
        let clampedH = min(max(2.0, pixelSize.height.rounded()), Double(Self.maxDimension))
        let rawW = Int(clampedW)
        let rawH = Int(clampedH)
        self.targetWidth = max(2, rawW - rawW % 2)
        self.targetHeight = max(2, rawH - rawH % 2)

        let (rowBytes, rowOverflow) = targetWidth.multipliedReportingOverflow(by: 4)
        let (totalBytes, byteOverflow) = rowBytes.multipliedReportingOverflow(by: targetHeight)
        guard !rowOverflow, !byteOverflow, totalBytes > 0 else {
            throw RecordingError.encoderInitializationFailed
        }
        self.frameByteCount = totalBytes

        let clampedFPS = min(max(1, fps), Self.maxFPS)
        self.minInterval = 1.0 / Double(clampedFPS)

        let budgetFrames = max(1, max(1, maxBufferedBytes) / max(1, totalBytes))
        self.maxFrames = max(1, min(max(1, maxFrameCount), budgetFrames))
        self.gate = OSAllocatedUnfairLock(
            initialState: GateState(onLimitReached: onLimitReached, onFinalizeProgress: onFinalizeProgress)
        )
        let fingerprintLength = Self.fingerprintGrid * Self.fingerprintGrid * 3
        self.pendingFingerprint = [UInt8](repeating: 0, count: fingerprintLength)
        self.scratchFingerprint = [UInt8](repeating: 0, count: fingerprintLength)
        self.rgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        try RecordingFileSecurity.validateOutputURLForWriting(outputURL)
        try RecordingFileSecurity.createRestrictedEmptyFile(at: outputURL)
        do {
            self.spoolFD = try RecordingFileSecurity.createRestrictedSpoolFile(at: self.spoolURL)
        } catch {
            RecordingFileSecurity.removeRegularFileIfPresent(at: outputURL)
            throw error
        }
    }

    deinit {
        if spoolFD >= 0 {
            _ = Darwin.close(spoolFD)
            spoolFD = -1
        }
    }

    static func validateBGRAPixelBuffer(_ pixelBuffer: CVPixelBuffer) -> (width: Int, height: Int, bytesPerRow: Int)? {
        guard !CVPixelBufferIsPlanar(pixelBuffer),
              CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA
        else {
            return nil
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0,
              width <= Self.maxSourcePixelDimension,
              height <= Self.maxSourcePixelDimension
        else {
            return nil
        }
        let (rowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, bytesPerRow >= rowBytes else { return nil }
        let (lastRowOffset, offsetOverflow) = (height - 1).multipliedReportingOverflow(by: bytesPerRow)
        let (minRequiredBytes, totalOverflow) = lastRowOffset.addingReportingOverflow(rowBytes)
        guard !offsetOverflow, !totalOverflow, minRequiredBytes > 0 else { return nil }
        let dataSize = CVPixelBufferGetDataSize(pixelBuffer)
        guard dataSize == 0 || dataSize >= minRequiredBytes else { return nil }
        return (width, height, bytesPerRow)
    }

    public func appendVideo(pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard pts.isNumeric, Self.validateBGRAPixelBuffer(pixelBuffer) != nil else { return }

        let frame = PendingVideoFrame(pixelBuffer: UncheckedSendableBox(pixelBuffer), pts: pts)
        let shouldSchedule: Bool = gate.withLock { state in
            guard state.isAcceptingInput, !state.isPaused, !state.limitReached, !state.isCancelled else { return false }
            if state.pendingVideoCount >= Self.maxPendingVideoFrames {
                var seenVideos = 0
                let targetOrdinal = (!state.hasPoppedFirstVideo && state.pendingVideoCount >= 2) ? 1 : 0
                if let evictIdx = state.items.firstIndex(where: { item in
                    guard case .video = item else { return false }
                    defer { seenVideos += 1 }
                    return seenVideos == targetOrdinal
                }) {
                    state.items.remove(at: evictIdx)
                    state.pendingVideoCount -= 1
                    state.droppedVideoFrames += 1
                }
            }
            state.items.append(.video(frame))
            state.pendingVideoCount += 1
            if state.isDrainScheduled { return false }
            state.isDrainScheduled = true
            return true
        }
        if shouldSchedule {
            queue.async { [weak self] in self?.drainPending() }
        }
    }

    public func appendImage(_ image: CGImage, pts: CMTime) {
        guard pts.isNumeric,
              image.width > 0, image.height > 0,
              image.width <= Self.maxSourcePixelDimension,
              image.height <= Self.maxSourcePixelDimension
        else { return }
        let frame = PendingImageFrame(image: image, pts: pts)
        let shouldSchedule: Bool = gate.withLock { state in
            guard state.isAcceptingInput, !state.isPaused, !state.limitReached, !state.isCancelled else { return false }
            if state.pendingImageCount >= Self.maxPendingImageFrames {
                if let evictIdx = state.items.firstIndex(where: {
                    if case .image = $0 { return true }
                    return false
                }) {
                    state.items.remove(at: evictIdx)
                    state.pendingImageCount -= 1
                }
            }
            state.items.append(.image(frame))
            state.pendingImageCount += 1
            if state.isDrainScheduled { return false }
            state.isDrainScheduled = true
            return true
        }
        if shouldSchedule {
            queue.async { [weak self] in self?.drainPending() }
        }
    }

    public func pause() {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let shouldSchedule: Bool = gate.withLock { state in
            guard !state.isCancelled else { return false }
            state.isPaused = true
            state.items.removeAll { item in
                switch item {
                case .video, .image: true
                case .pause, .resume: false
                }
            }
            state.pendingVideoCount = 0
            state.pendingImageCount = 0
            state.items.append(.pause(now))
            if state.isDrainScheduled { return false }
            state.isDrainScheduled = true
            return true
        }
        if shouldSchedule {
            queue.async { [weak self] in self?.drainPending() }
        }
    }

    public func resume() {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let shouldSchedule: Bool = gate.withLock { state in
            guard !state.isCancelled else { return false }
            state.isPaused = false
            state.items.append(.resume(now))
            if state.isDrainScheduled { return false }
            state.isDrainScheduled = true
            return true
        }
        if shouldSchedule {
            queue.async { [weak self] in self?.drainPending() }
        }
    }

    public func finish() async throws -> (duration: TimeInterval, frameCount: Int) {
        let finishWallTime = CMClockGetTime(CMClockGetHostTimeClock())
        gate.withLock { state in
            state.isAcceptingInput = false
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: RecordingError.noFramesCaptured)
                    return
                }
                self.performFinishOnQueue(finishWallTime: finishWallTime, continuation: continuation)
            }
        }
    }

    public func cancel() {
        gate.withLock { state in
            state.isAcceptingInput = false
            state.isCancelled = true
            state.items.removeAll()
            state.pendingVideoCount = 0
            state.pendingImageCount = 0
        }
        queue.async { [weak self] in
            guard let self, !self.isFinished else { return }
            self.abortForCancellation()
        }
    }

    // MARK: - Streaming Finalization

    private func performFinishOnQueue(
        finishWallTime: CMTime,
        continuation: CheckedContinuation<(duration: TimeInterval, frameCount: Int), Error>
    ) {
        if isFinished {
            if let error = finishedError {
                continuation.resume(throwing: error)
            } else {
                continuation.resume(returning: (finishedDuration, writtenFrames))
            }
            return
        }
        if gate.withLock({ $0.isCancelled }) {
            abortForCancellation()
            continuation.resume(throwing: CancellationError())
            return
        }

        drainPending()
        if gate.withLock({ $0.isCancelled }) {
            abortForCancellation()
            continuation.resume(throwing: CancellationError())
            return
        }

        isFinished = true
        timeline.finish(at: finishWallTime)

        let rawFinalEnd = max(lastObservedPTS, timeline.recordedDurationSeconds)
        let finalEnd = rawFinalEnd.isFinite ? max(0, rawFinalEnd) : 0
        if let last = pendingFrame {
            let finalSpan = finalEnd - last.startPTS
            let delay = finalSpan >= Self.minFrameDelay ? finalSpan : minInterval
            if writtenFrames < maxFrames {
                commitPendingFrame(last, delay: delay)
            }
            pendingFrame = nil
        }

        if spooledFrames.isEmpty {
            let failure = spoolWriteError ?? RecordingError.noFramesCaptured
            cleanupFinalizeArtifacts(removeOutput: true)
            finishedError = failure
            continuation.resume(throwing: failure)
            return
        }

        if gate.withLock({ $0.isCancelled }) {
            abortForCancellation()
            continuation.resume(throwing: CancellationError())
            return
        }

        let outputFD: Int32
        do {
            outputFD = try RecordingFileSecurity.openVerifiedOutputFileForFinalize(at: outputURL)
        } catch {
            cleanupFinalizeArtifacts(removeOutput: true)
            finishedError = error
            continuation.resume(throwing: error)
            return
        }

        var closeOutputNeeded = true
        defer {
            if closeOutputNeeded {
                _ = Darwin.close(outputFD)
            }
        }

        let writer: StreamingGifWriter
        do {
            writer = try StreamingGifWriter(outputFD: outputFD, width: targetWidth, height: targetHeight, loopCount: 0)
        } catch {
            cleanupFinalizeArtifacts(removeOutput: true)
            finishedError = error
            continuation.resume(throwing: error)
            return
        }
        activeWriter = writer

        let framesToEncode = spooledFrames
        spooledFrames.removeAll(keepingCapacity: false)
        let totalFrames = framesToEncode.count
        var lastReportedPercent = -1

        guard ensureCurrentFrameBuffer() else {
            let failure = RecordingError.encoderFinalizeFailed
            cleanupFinalizeArtifacts(removeOutput: true)
            finishedError = failure
            continuation.resume(throwing: failure)
            return
        }

        for (index, frame) in framesToEncode.enumerated() {
            let hook = gate.withLock { $0.onBeforeEncodeFrameForTesting }
            hook?(index)

            if gate.withLock({ $0.isCancelled }) {
                _ = Darwin.close(outputFD)
                closeOutputNeeded = false
                abortForCancellation()
                continuation.resume(throwing: CancellationError())
                return
            }

            guard readSpooledFrameIntoCurrentBuffer(atOffset: frame.offset) else {
                let failure = spoolWriteError ?? RecordingError.encoderFinalizeFailed
                _ = Darwin.close(outputFD)
                closeOutputNeeded = false
                cleanupFinalizeArtifacts(removeOutput: true)
                finishedError = failure
                continuation.resume(throwing: failure)
                return
            }

            do {
                try writer.appendFrame(bgraBytes: currentFrameBuffer, delaySeconds: frame.delaySeconds)
            } catch {
                _ = Darwin.close(outputFD)
                closeOutputNeeded = false
                cleanupFinalizeArtifacts(removeOutput: true)
                finishedError = error
                continuation.resume(throwing: error)
                return
            }

            let progress = Double(index + 1) / Double(totalFrames)
            let percent = Int((progress * 100.0).rounded(.down))
            if percent != lastReportedPercent || index + 1 == totalFrames {
                lastReportedPercent = percent
                let callback = gate.withLock { $0.onFinalizeProgress }
                callback?(progress)
            }
        }

        if gate.withLock({ $0.isCancelled }) {
            _ = Darwin.close(outputFD)
            closeOutputNeeded = false
            abortForCancellation()
            continuation.resume(throwing: CancellationError())
            return
        }

        do {
            try writer.finish()
        } catch {
            _ = Darwin.close(outputFD)
            closeOutputNeeded = false
            cleanupFinalizeArtifacts(removeOutput: true)
            finishedError = error
            continuation.resume(throwing: error)
            return
        }

        _ = Darwin.fchmod(outputFD, 0o600)
        let closeResult = Darwin.close(outputFD)
        closeOutputNeeded = false
        cleanupFinalizeArtifacts(removeOutput: false)

        if gate.withLock({ $0.isCancelled }) {
            finishedError = CancellationError()
            RecordingFileSecurity.removeRegularFileIfPresent(at: outputURL)
            continuation.resume(throwing: CancellationError())
            return
        }

        guard spoolWriteError == nil, closeResult == 0 else {
            let failure = spoolWriteError ?? RecordingError.encoderFinalizeFailed
            finishedError = failure
            RecordingFileSecurity.removeRegularFileIfPresent(at: outputURL)
            continuation.resume(throwing: failure)
            return
        }

        RecordingFileSecurity.restrictFilePermissions(at: outputURL)
        let duration = max(minInterval, finalEnd)
        finishedDuration = duration
        continuation.resume(returning: (duration, writtenFrames))
    }

    private func abortForCancellation() {
        isFinished = true
        finishedError = CancellationError()
        pendingFrame = nil
        cleanupFinalizeArtifacts(removeOutput: true)
    }

    private func cleanupFinalizeArtifacts(removeOutput: Bool) {
        spooledFrames.removeAll(keepingCapacity: false)
        currentFrameBuffer.removeAll(keepingCapacity: false)
        drainScratch.removeAll(keepingCapacity: false)
        activeWriter?.releaseBuffers()
        activeWriter = nil
        lazyScaleContext = nil
        closeSpool()
        if removeOutput {
            RecordingFileSecurity.removeRegularFileIfPresent(at: outputURL)
        }
    }

    private func closeSpool() {
        if spoolFD >= 0 {
            _ = Darwin.close(spoolFD)
            spoolFD = -1
        }
    }

    // MARK: - Testing Diagnostics

    func debugSpoolDescriptorInfo() async -> (isOpen: Bool, permissions: mode_t, linkCount: Int) {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, self.spoolFD >= 0 else {
                    continuation.resume(returning: (false, 0, 0))
                    return
                }
                var st = stat()
                guard fstat(self.spoolFD, &st) == 0 else {
                    continuation.resume(returning: (false, 0, 0))
                    return
                }
                continuation.resume(returning: (true, st.st_mode & 0o777, Int(st.st_nlink)))
            }
        }
    }

    func debugMaterializedFrameCount() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(returning: self?.materializedFrameCount ?? 0)
            }
        }
    }

    func debugIsDestinationReleased() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(returning: self?.activeWriter == nil && (self?.currentFrameBuffer.isEmpty ?? true))
            }
        }
    }

    func debugHasAllocatedScaleContext() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(returning: self?.lazyScaleContext != nil)
            }
        }
    }

    // MARK: - Serial Queue Helpers

    private func drainPending() {
        while true {
            drainScratch.removeAll(keepingCapacity: true)
            gate.withLock { state in
                if state.isCancelled {
                    state.items.removeAll()
                    state.pendingVideoCount = 0
                    state.pendingImageCount = 0
                    state.isDrainScheduled = false
                    return
                }
                swap(&drainScratch, &state.items)
                if state.pendingVideoCount > 0 {
                    state.hasPoppedFirstVideo = true
                }
                state.pendingVideoCount = 0
                state.pendingImageCount = 0
                if drainScratch.isEmpty {
                    state.isDrainScheduled = false
                }
            }
            if drainScratch.isEmpty || isFinished {
                drainScratch.removeAll(keepingCapacity: false)
                break
            }
            for item in drainScratch {
                if isFinished || gate.withLock({ $0.isCancelled }) {
                    break
                }
                switch item {
                case .pause(let wallTime):
                    timeline.pause(at: wallTime)
                case .resume(let wallTime):
                    timeline.resume(at: wallTime)
                case .video(let frame):
                    autoreleasepool {
                        processVideoBuffer(frame.pixelBuffer.value, pts: frame.pts)
                    }
                case .image(let frame):
                    autoreleasepool {
                        processCGImage(frame.image, pts: frame.pts)
                    }
                }
            }
            // Drop pixel buffer / CGImage references immediately while retaining array capacity.
            drainScratch.removeAll(keepingCapacity: true)
        }
    }

    private func notifyLimitReachedIfNeeded() -> Bool {
        guard writtenFrames >= maxFrames else { return false }
        let callback: (@Sendable () -> Void)? = gate.withLock { state in
            guard !state.limitReached else { return nil }
            state.limitReached = true
            state.items.removeAll { item in
                switch item {
                case .video, .image: true
                case .pause, .resume: false
                }
            }
            state.pendingVideoCount = 0
            state.pendingImageCount = 0
            return state.onLimitReached
        }
        callback?()
        return true
    }

    private func processVideoBuffer(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard !isFinished, spoolWriteError == nil, writtenFrames < maxFrames else { return }
        guard let (srcWidth, srcHeight, bytesPerRow) = Self.validateBGRAPixelBuffer(pixelBuffer) else {
            return
        }

        let now = CMClockGetTime(CMClockGetHostTimeClock())
        guard let adjusted = timeline.acceptVideoPTS(pts, wallTime: now) else { return }
        let seconds = adjusted.seconds
        guard seconds.isFinite else { return }
        lastObservedPTS = max(lastObservedPTS, seconds)

        if let lastPTS = lastAcceptedPTS, (seconds - lastPTS) < minInterval * 0.85 {
            return
        }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }

        lastAcceptedPTS = seconds
        computeBGRAFingerprint(
            baseAddress: baseAddress,
            width: srcWidth,
            height: srcHeight,
            bytesPerRow: bytesPerRow,
            into: &scratchFingerprint
        )
        if let pending = pendingFrame {
            let elapsed = seconds - pending.startPTS
            if elapsed < Self.maxFrameDelay,
               Self.areFingerprintsNearlyIdentical(pendingFingerprint, scratchFingerprint) {
                return
            }
            commitPendingFrame(pending, delay: elapsed)
            pendingFrame = nil
            if notifyLimitReachedIfNeeded() {
                return
            }
        }

        let prepared: Bool = if srcWidth == targetWidth && srcHeight == targetHeight {
            copyTightBGRAIntoCurrentBuffer(
                baseAddress: baseAddress,
                width: targetWidth,
                height: targetHeight,
                srcBytesPerRow: bytesPerRow
            )
        } else {
            scaleBGRAIntoCurrentBuffer(
                baseAddress: baseAddress,
                srcWidth: srcWidth,
                srcHeight: srcHeight,
                srcBytesPerRow: bytesPerRow
            )
        }
        guard prepared, let spooledOffset = writeCurrentBufferToSpool() else { return }
        materializedFrameCount += 1
        swap(&pendingFingerprint, &scratchFingerprint)
        pendingFrame = PendingFrameMeta(offset: spooledOffset, startPTS: seconds)
    }

    private func processCGImage(_ image: CGImage, pts: CMTime) {
        guard !isFinished, spoolWriteError == nil, writtenFrames < maxFrames else { return }
        guard let adjusted = timeline.acceptVideoPTS(pts) else { return }
        let seconds = adjusted.seconds
        guard seconds.isFinite else { return }
        lastObservedPTS = max(lastObservedPTS, seconds)

        if let lastPTS = lastAcceptedPTS, (seconds - lastPTS) < minInterval * 0.85 {
            return
        }
        guard let context = ensureScaleContext() else { return }
        context.clear(CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))

        lastAcceptedPTS = seconds
        guard let rawPtr = context.data,
              context.bytesPerRow >= targetWidth * 4,
              context.height >= targetHeight
        else { return }
        computeBGRAFingerprint(
            baseAddress: rawPtr,
            width: targetWidth,
            height: targetHeight,
            bytesPerRow: context.bytesPerRow,
            into: &scratchFingerprint
        )

        if let pending = pendingFrame {
            let elapsed = seconds - pending.startPTS
            if elapsed < Self.maxFrameDelay,
               Self.areFingerprintsNearlyIdentical(pendingFingerprint, scratchFingerprint) {
                return
            }
            commitPendingFrame(pending, delay: elapsed)
            pendingFrame = nil
            if notifyLimitReachedIfNeeded() {
                return
            }
        }

        guard copyTightBGRAIntoCurrentBuffer(
            baseAddress: rawPtr,
            width: targetWidth,
            height: targetHeight,
            srcBytesPerRow: context.bytesPerRow
        ),
            let spooledOffset = writeCurrentBufferToSpool()
        else { return }
        materializedFrameCount += 1
        swap(&pendingFingerprint, &scratchFingerprint)
        pendingFrame = PendingFrameMeta(offset: spooledOffset, startPTS: seconds)
    }

    private func commitPendingFrame(_ frame: PendingFrameMeta, delay: TimeInterval) {
        let clamped = min(max(delay, Self.minFrameDelay), Self.maxFrameDelay)
        let adjusted = clamped + delayCarry
        let centiseconds = max(2, min(400, Int((adjusted * 100.0).rounded())))
        let actualDelay = Double(centiseconds) / 100.0
        delayCarry = min(max(adjusted - actualDelay, -0.05), 0.05)

        spooledFrames.append(SpooledFrameMeta(offset: frame.offset, delaySeconds: actualDelay))
        writtenFrames += 1
    }
}
