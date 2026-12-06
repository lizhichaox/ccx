import Accelerate
import AVFoundation
import CCXCore
import CoreMedia
import Darwin
import Foundation

/// Combines system audio and microphone streams into a single stereo Float32 interleaved track
/// using Accelerate (`vDSP_vadd`, `vDSP_maxmgv`, `vvtanhf`) and a bounded circular ring buffer.
public struct DualAudioMixer: Sendable {
    public static let sampleRate: Double = 48_000
    public static let maxBufferedFloats = 96_000 // 1 second of 48kHz stereo
    private static let micStallThresholdFloats = 8_192 // 4096 stereo frames (~85ms)
    private static let maxMicLagSeconds: TimeInterval = 0.5
    private static let softClipKnee: Float = 0.85
    private static let softClipHeadroom: Float = 0.15
    private static let softClipChunkSize = 512

    private static let defaultFormatDescriptionBox = UncheckedSendableBox(
        createStereoFloat32FormatDescription(sampleRate: DualAudioMixer.sampleRate)
    )

    private var micRing = AudioFloatRingBuffer(capacity: DualAudioMixer.maxBufferedFloats)
    private var micReadScratch: [Float] = []
    private var micQueuePTS: CMTime?
    private var lastMixPTS: CMTime?
    private var lastEmittedEndPTS: CMTime?
    private var outputScratch: [Float] = []

    var unreadMicCountForTesting: Int { micRing.count }
    var micRingHeadForTesting: Int { micRing.head }

    public init() {}

    public mutating func reset() {
        micRing.removeAll(releasingStorage: true)
        micQueuePTS = nil
        lastMixPTS = nil
        lastEmittedEndPTS = nil
        if micReadScratch.capacity > 65_536 {
            micReadScratch.removeAll(keepingCapacity: false)
        }
        if outputScratch.capacity > 65_536 {
            outputScratch.removeAll(keepingCapacity: false)
        }
    }

    /// Mixes two Float32 buffers sample-wise using Accelerate (`vDSP_vadd` + `vDSP_maxmgv` peak
    /// short-circuit + `vvtanhf` C1-continuous soft clipping above 0.85) with non-finite sanitization.
    public static func mix(system: [Float], microphone: [Float]) -> [Float] {
        mix(system: system[...], microphone: microphone[...])
    }

    private static func mix(system: ArraySlice<Float>, microphone: ArraySlice<Float>) -> [Float] {
        let count = max(system.count, microphone.count)
        guard count > 0 else { return [] }
        return [Float](unsafeUninitializedCapacity: count) { output, initializedCount in
            mix(system: system, microphone: microphone, into: output)
            initializedCount = count
        }
    }

    private static func mix(
        system: ArraySlice<Float>,
        microphone: ArraySlice<Float>,
        into output: UnsafeMutableBufferPointer<Float>
    ) {
        let sysCount = system.count
        let micCount = microphone.count
        let commonCount = min(sysCount, micCount)
        let count = max(sysCount, micCount)
        guard count > 0, output.count >= count, let outBase = output.baseAddress else { return }

        system.withUnsafeBufferPointer { sysBuf in
            microphone.withUnsafeBufferPointer { micBuf in
                if commonCount > 0, let sysBase = sysBuf.baseAddress, let micBase = micBuf.baseAddress {
                    vDSP_vadd(sysBase, 1, micBase, 1, outBase, 1, vDSP_Length(commonCount))
                }
                if sysCount > commonCount, let sysBase = sysBuf.baseAddress {
                    memcpy(outBase + commonCount, sysBase + commonCount, (sysCount - commonCount) * MemoryLayout<Float>.stride)
                } else if micCount > commonCount, let micBase = micBuf.baseAddress {
                    memcpy(outBase + commonCount, micBase + commonCount, (micCount - commonCount) * MemoryLayout<Float>.stride)
                }

                var peak: Float = 0
                vDSP_maxmgv(outBase, 1, &peak, vDSP_Length(count))
                var sum: Float = 0
                vDSP_sve(outBase, 1, &sum, vDSP_Length(count))
                if sum.isFinite && peak.isFinite && peak <= softClipKnee {
                    return
                }

                if !sum.isFinite {
                    if let sysBase = sysBuf.baseAddress, let micBase = micBuf.baseAddress {
                        for idx in 0..<commonCount {
                            let s = sysBase[idx].isFinite ? sysBase[idx] : 0
                            let m = micBase[idx].isFinite ? micBase[idx] : 0
                            outBase[idx] = s + m
                        }
                    }
                    if sysCount > commonCount, let sysBase = sysBuf.baseAddress {
                        for idx in commonCount..<sysCount {
                            outBase[idx] = sysBase[idx].isFinite ? sysBase[idx] : 0
                        }
                    } else if micCount > commonCount, let micBase = micBuf.baseAddress {
                        for idx in commonCount..<micCount {
                            outBase[idx] = micBase[idx].isFinite ? micBase[idx] : 0
                        }
                    }
                    vDSP_maxmgv(outBase, 1, &peak, vDSP_Length(count))
                    if peak.isFinite && peak <= softClipKnee {
                        return
                    }
                }

                applyVectorizedSoftClip(outBase, count: count)
            }
        }
    }

    private static func applyVectorizedSoftClip(_ base: UnsafeMutablePointer<Float>, count: Int) {
        let chunkLimit = min(count, softClipChunkSize)
        withUnsafeTemporaryAllocation(of: Float.self, capacity: chunkLimit) { excessBuf in
            withUnsafeTemporaryAllocation(of: Float.self, capacity: chunkLimit) { tanhBuf in
                withUnsafeTemporaryAllocation(of: Int.self, capacity: chunkLimit) { indexBuf in
                    guard let excessPtr = excessBuf.baseAddress,
                          let tanhPtr = tanhBuf.baseAddress,
                          let indexPtr = indexBuf.baseAddress
                    else { return }

                    var offset = 0
                    while offset < count {
                        let end = min(count, offset + chunkLimit)
                        var overCount = 0
                        for idx in offset..<end {
                            let val = base[idx]
                            let absVal = abs(val)
                            if absVal > softClipKnee {
                                indexPtr[overCount] = idx
                                excessPtr[overCount] = (absVal - softClipKnee) / softClipHeadroom
                                overCount += 1
                            }
                        }
                        if overCount > 0 {
                            var n = Int32(overCount)
                            vvtanhf(tanhPtr, excessPtr, &n)
                            for k in 0..<overCount {
                                let idx = indexPtr[k]
                                let shaped = softClipKnee + softClipHeadroom * tanhPtr[k]
                                base[idx] = base[idx] >= 0 ? shaped : -shaped
                            }
                        }
                        offset = end
                    }
                }
            }
        }
    }

    /// Sanitizes non-finite samples and applies vectorized soft-clipping into `scratch`.
    static func sanitize(_ samples: ArraySlice<Float>, into scratch: inout [Float]) -> ArraySlice<Float> {
        let usableCount = samples.count - (samples.count % 2)
        guard usableCount > 0 else { return [][...] }
        if scratch.count < usableCount {
            scratch = [Float](repeating: 0, count: usableCount)
        }
        let aligned = samples.prefix(usableCount)
        scratch.withUnsafeMutableBufferPointer { dst in
            Self.mix(system: aligned, microphone: [][...], into: dst)
        }
        return scratch[0..<usableCount]
    }

    private mutating func mixIntoScratch(system: ArraySlice<Float>, microphone: ArraySlice<Float>) -> ArraySlice<Float> {
        let count = max(system.count, microphone.count)
        guard count > 0 else { return [][...] }
        if outputScratch.count < count {
            outputScratch = [Float](repeating: 0, count: count)
        }
        outputScratch.withUnsafeMutableBufferPointer { dst in
            Self.mix(system: system, microphone: microphone, into: dst)
        }
        return outputScratch[0..<count]
    }

    public mutating func pushSystem(_ samples: [Float], pts: CMTime) -> [(samples: [Float], pts: CMTime)] {
        guard let chunk = pushSystemSlice(samples[...], pts: pts) else { return [] }
        return [(Array(chunk.samples), chunk.pts)]
    }

    mutating func pushSystemSlice(_ samples: ArraySlice<Float>, pts: CMTime) -> (samples: ArraySlice<Float>, pts: CMTime)? {
        guard pts.isNumeric else { return nil }
        let usableSystemCount = samples.count - (samples.count % 2)
        guard usableSystemCount > 0 else { return nil }
        let alignedSystem = samples.prefix(usableSystemCount)

        // Discard stale queued microphone samples when mic timestamps lag far behind system audio.
        if micRing.count > 0, let headPTS = micQueuePTS, headPTS.isNumeric {
            let lag = CMTimeSubtract(pts, headPTS).seconds
            if lag.isFinite, lag > Self.maxMicLagSeconds {
                let unreadFrames = Double(micRing.count / 2)
                let rawStaleFrames = (lag * Self.sampleRate).rounded(.down)
                if !rawStaleFrames.isFinite || rawStaleFrames >= unreadFrames {
                    micRing.removeAll(releasingStorage: false)
                    micQueuePTS = nil
                } else if rawStaleFrames >= 1 {
                    let staleFloats = min(micRing.count, Int(rawStaleFrames) * 2)
                    micRing.discardFirst(staleFloats)
                    let advance = CMTime(value: CMTimeValue(staleFloats / 2), timescale: CMTimeScale(Self.sampleRate))
                    micQueuePTS = CMTimeAdd(headPTS, advance)
                }
            }
        }

        // Keep emitted PTS strictly monotonic & non-overlapping when system audio resumes
        // after a stalled-microphone flush advanced `lastEmittedEndPTS`.
        var emitPTS = pts
        if let prevEnd = lastEmittedEndPTS, prevEnd.isNumeric, emitPTS < prevEnd {
            emitPTS = prevEnd
        }

        lastMixPTS = emitPTS
        let frameDuration = CMTime(value: CMTimeValue(usableSystemCount / 2), timescale: CMTimeScale(Self.sampleRate))
        let systemEnd = CMTimeAdd(emitPTS, frameDuration)
        if let prevEnd = lastEmittedEndPTS, prevEnd.isNumeric {
            lastEmittedEndPTS = systemEnd > prevEnd ? systemEnd : prevEnd
        } else {
            lastEmittedEndPTS = systemEnd
        }

        let availableMic = micRing.count
        if availableMic == 0 {
            let mixed = mixIntoScratch(system: alignedSystem, microphone: [][...])
            return (mixed, emitPTS)
        }

        let takeCount = min(usableSystemCount, availableMic)
        let alignedCount = takeCount - (takeCount % 2)
        guard alignedCount > 0 else {
            let mixed = mixIntoScratch(system: alignedSystem, microphone: [][...])
            return (mixed, emitPTS)
        }

        let micSlice = micRing.peekPrefix(alignedCount, into: &micReadScratch)
        let mixed = mixIntoScratch(system: alignedSystem, microphone: micSlice)
        micRing.discardFirst(alignedCount)

        if micRing.isEmpty {
            micQueuePTS = nil
        } else if let head = micQueuePTS {
            let advance = CMTime(value: CMTimeValue(alignedCount / 2), timescale: CMTimeScale(Self.sampleRate))
            micQueuePTS = CMTimeAdd(head, advance)
        }

        return (mixed, emitPTS)
    }

    public mutating func pushMicrophone(_ samples: [Float], pts: CMTime) -> [(samples: [Float], pts: CMTime)] {
        guard let chunk = pushMicrophoneSlice(samples[...], pts: pts) else { return [] }
        return [(Array(chunk.samples), chunk.pts)]
    }

    mutating func pushMicrophoneSlice(_ samples: ArraySlice<Float>, pts: CMTime) -> (samples: ArraySlice<Float>, pts: CMTime)? {
        guard pts.isNumeric else { return nil }
        let usableCount = samples.count - (samples.count % 2)
        guard usableCount > 0 else { return nil }
        let aligned = samples.prefix(usableCount)

        let maxEvenBuffered = Self.maxBufferedFloats - (Self.maxBufferedFloats % 2)
        if usableCount >= maxEvenBuffered {
            let skipCount = usableCount - maxEvenBuffered
            _ = micRing.append(aligned)
            let advance = CMTime(value: CMTimeValue(skipCount / 2), timescale: CMTimeScale(Self.sampleRate))
            micQueuePTS = CMTimeAdd(pts, advance)
        } else {
            if micRing.isEmpty {
                micQueuePTS = pts
            }
            let dropped = micRing.append(aligned)
            if dropped > 0 {
                if micRing.isEmpty {
                    micQueuePTS = nil
                } else if let head = micQueuePTS {
                    let advance = CMTime(value: CMTimeValue(dropped / 2), timescale: CMTimeScale(Self.sampleRate))
                    micQueuePTS = CMTimeAdd(head, advance)
                }
            }
        }

        let systemStalled: Bool = if let lastMixPTS, lastMixPTS.isNumeric {
            CMTimeSubtract(pts, lastMixPTS).seconds > 0.085
        } else {
            true
        }
        guard micRing.count > Self.micStallThresholdFloats && systemStalled else { return nil }
        return drainMicQueueSlice(fallbackPTS: pts)
    }

    /// Flushes any remaining buffered microphone tail (for clean end-of-stream finalization).
    public mutating func flush() -> (samples: [Float], pts: CMTime)? {
        guard let tail = flushSlice() else { return nil }
        return (Array(tail.samples), tail.pts)
    }

    mutating func flushSlice() -> (samples: ArraySlice<Float>, pts: CMTime)? {
        guard let fallbackPTS = micQueuePTS ?? lastEmittedEndPTS ?? lastMixPTS else {
            micRing.removeAll(releasingStorage: false)
            micQueuePTS = nil
            return nil
        }
        return drainMicQueueSlice(fallbackPTS: fallbackPTS)
    }

    private mutating func drainMicQueueSlice(fallbackPTS: CMTime) -> (samples: ArraySlice<Float>, pts: CMTime)? {
        let usableCount = micRing.count - (micRing.count % 2)
        guard usableCount > 0 else {
            micRing.removeAll(releasingStorage: false)
            micQueuePTS = nil
            return nil
        }
        let slice = micRing.peekPrefix(usableCount, into: &micReadScratch)
        let sanitized = mixIntoScratch(system: [][...], microphone: slice)
        var flushPTS = micQueuePTS ?? fallbackPTS
        if let minNextPTS = lastEmittedEndPTS, minNextPTS.isNumeric, flushPTS < minNextPTS {
            flushPTS = minNextPTS
        }
        micRing.removeAll(releasingStorage: false)
        micQueuePTS = nil

        guard flushPTS.isNumeric else { return nil }
        let duration = CMTime(value: CMTimeValue(sanitized.count / 2), timescale: CMTimeScale(Self.sampleRate))
        lastEmittedEndPTS = CMTimeAdd(flushPTS, duration)
        return (sanitized, flushPTS)
    }

    private static func createStereoFloat32FormatDescription(sampleRate: Double) -> CMAudioFormatDescription? {
        guard sampleRate.isFinite, sampleRate >= 8_000, sampleRate <= 384_000 else { return nil }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr else { return nil }
        return formatDesc
    }

    /// Packages interleaved 48 kHz stereo Float32 samples into an owned CoreMedia `CMSampleBuffer`.
    public static func makePCMSampleBuffer(
        interleavedStereoFloat32 samples: [Float],
        pts: CMTime,
        sampleRate: Double = DualAudioMixer.sampleRate
    ) -> CMSampleBuffer? {
        makePCMSampleBuffer(interleavedStereoFloat32: samples[...], pts: pts, sampleRate: sampleRate)
    }

    static func makePCMSampleBuffer(
        interleavedStereoFloat32 samples: ArraySlice<Float>,
        pts: CMTime,
        sampleRate: Double = DualAudioMixer.sampleRate
    ) -> CMSampleBuffer? {
        guard pts.isNumeric, sampleRate.isFinite, sampleRate >= 8_000, sampleRate <= 384_000 else { return nil }
        let frameCount = samples.count / 2
        guard frameCount > 0, frameCount <= AudioSampleNormalizer.maxFramesPerBuffer else { return nil }

        let resolvedDesc: CMAudioFormatDescription? = if sampleRate == Self.sampleRate {
            Self.defaultFormatDescriptionBox.value ?? createStereoFloat32FormatDescription(sampleRate: sampleRate)
        } else {
            createStereoFloat32FormatDescription(sampleRate: sampleRate)
        }
        guard let formatDesc = resolvedDesc else { return nil }

        let byteCount = frameCount * 8
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let replaceStatus = samples.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress, raw.count >= byteCount else {
                return kCMBlockBufferBadLengthParameterErr
            }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: CMItemCount(frameCount),
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard createStatus == noErr else { return nil }
        return sampleBuffer
    }
}
