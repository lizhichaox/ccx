import Accelerate
import AVFoundation
import CoreMedia
import Darwin
import Foundation

/// Identifies the originating audio stream in `ScreenRecordingEngine`.
public enum RecordingAudioSource: Sendable {
    case system
    case microphone
}

/// Bounded circular ring buffer of interleaved stereo `Float32` samples with O(1) drop/consume
/// and wrap-around copying (zero `Array.removeFirst` shifting).
struct AudioFloatRingBuffer: Sendable {
    let capacity: Int
    private var storage: [Float] = []
    private(set) var head: Int = 0
    private(set) var count: Int = 0

    init(capacity: Int) {
        precondition(capacity > 0 && capacity.isMultiple(of: 2))
        self.capacity = capacity
    }

    var isEmpty: Bool { count == 0 }

    mutating func removeAll(releasingStorage: Bool = false) {
        head = 0
        count = 0
        if releasingStorage {
            storage.removeAll(keepingCapacity: false)
        }
    }

    @discardableResult
    mutating func append(_ slice: ArraySlice<Float>) -> Int {
        let incoming = slice.count
        guard incoming > 0 else { return 0 }
        if storage.count != capacity {
            storage = [Float](repeating: 0, count: capacity)
            head = 0
            count = 0
        }

        if incoming >= capacity {
            let dropFromIncoming = incoming - capacity
            let droppedTotal = count + dropFromIncoming
            let startIdx = slice.index(slice.startIndex, offsetBy: dropFromIncoming)
            let tailSlice = slice[startIdx..<slice.endIndex]
            tailSlice.withUnsafeBufferPointer { src in
                storage.withUnsafeMutableBufferPointer { dst in
                    guard let sBase = src.baseAddress, let dBase = dst.baseAddress else { return }
                    memcpy(dBase, sBase, capacity * MemoryLayout<Float>.stride)
                }
            }
            head = 0
            count = capacity
            return droppedTotal
        }

        var dropped = 0
        if count + incoming > capacity {
            let rawDrop = count + incoming - capacity
            let evenDrop = min(count, rawDrop + (rawDrop % 2))
            discardFirst(evenDrop)
            dropped = evenDrop
        }

        let writePos = (head + count) % capacity
        let firstPart = min(incoming, capacity - writePos)
        let secondPart = incoming - firstPart
        slice.withUnsafeBufferPointer { src in
            storage.withUnsafeMutableBufferPointer { dst in
                guard let sBase = src.baseAddress, let dBase = dst.baseAddress else { return }
                memcpy(dBase + writePos, sBase, firstPart * MemoryLayout<Float>.stride)
                if secondPart > 0 {
                    memcpy(dBase, sBase + firstPart, secondPart * MemoryLayout<Float>.stride)
                }
            }
        }
        count += incoming
        return dropped
    }

    mutating func discardFirst(_ n: Int) {
        let actual = min(max(0, n), count)
        guard actual > 0 else { return }
        count -= actual
        if count == 0 {
            head = 0
        } else {
            head = (head + actual) % capacity
        }
    }

    func peekPrefix(_ n: Int, into scratch: inout [Float]) -> ArraySlice<Float> {
        let actual = min(max(0, n), count)
        guard actual > 0, storage.count == capacity else { return [][...] }
        let firstPart = min(actual, capacity - head)
        if firstPart == actual {
            return storage[head..<(head + actual)]
        }
        if scratch.count < actual {
            scratch = [Float](repeating: 0, count: actual)
        }
        let secondPart = actual - firstPart
        storage.withUnsafeBufferPointer { src in
            scratch.withUnsafeMutableBufferPointer { dst in
                guard let sBase = src.baseAddress, let dBase = dst.baseAddress else { return }
                memcpy(dBase, sBase + head, firstPart * MemoryLayout<Float>.stride)
                memcpy(dBase + firstPart, sBase, secondPart * MemoryLayout<Float>.stride)
            }
        }
        return scratch[0..<actual]
    }
}

/// Converts arbitrary `CMSampleBuffer` PCM formats (non-interleaved stereo system audio,
/// mono 44.1/48kHz native microphone audio, etc.) into interleaved 48 kHz stereo Float32 samples
/// using Accelerate (`vDSP_ztoc`) and cached `AudioStreamBasicDescription` format lookup.
public final class AudioSampleNormalizer {
    public static let sampleRate: Double = 48_000
    public static let channelCount: AVAudioChannelCount = 2
    public static let maxFramesPerBuffer = 480_000 // 10 seconds at 48 kHz
    private static let minSupportedSampleRate: Double = 8_000
    private static let maxSupportedSampleRate: Double = 384_000
    private static let maxSupportedChannels: AVAudioChannelCount = 64

    private final class InputProviderState: @unchecked Sendable {
        var buffer: AVAudioPCMBuffer?
        var consumed = false
    }

    public let targetFormat: AVAudioFormat
    public private(set) var lastNormalizedRMSLevel: Float = 0

    private var cachedInputASBD: AudioStreamBasicDescription?
    private var cachedInputLayoutTag: AudioChannelLayoutTag?
    private var cachedInputFormat: AVAudioFormat?
    private var cachedInputFormatValid = false
    private var cachedSourceFormat: AVAudioFormat?
    private var cachedConverter: AVAudioConverter?
    private var cachedInputBuffer: AVAudioPCMBuffer?
    private var cachedOutputBuffer: AVAudioPCMBuffer?
    private let inputProviderState = InputProviderState()
    private var scratchOutput: [Float] = []

    private(set) var debugFormatAllocationCountForTesting = 0
    private(set) var debugRMSComputationCountForTesting = 0

    public init() {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: Self.channelCount,
            interleaved: true
        ) else {
            preconditionFailure("Failed to construct standard 48 kHz stereo Float32 AVAudioFormat.")
        }
        self.targetFormat = format
    }

    /// Resets cached resampler filter state across discontinuities such as pause/resume.
    public func reset() {
        cachedConverter?.reset()
        lastNormalizedRMSLevel = 0
        if scratchOutput.capacity > 65_536 {
            scratchOutput.removeAll(keepingCapacity: false)
        }
    }

    /// Computes a smooth perceptual `[0, 1]` RMS level from `Float32` PCM samples using `Accelerate`.
    public static func normalizedRMSLevel(from samples: UnsafePointer<Float>?, count: Int) -> Float {
        guard let samples, count > 0 else { return 0 }
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(count))
        guard rms.isFinite, rms > 1e-6 else { return 0 }
        let db = 20 * log10f(rms)
        guard db.isFinite else { return 0 }
        let normalized = (db + 50) / 47
        return min(max(normalized, 0), 1)
    }

    public func normalize(_ sampleBuffer: CMSampleBuffer, computeLevel: Bool = true) -> [Float] {
        let slice = normalizeSlice(sampleBuffer, computeLevel: computeLevel)
        return slice.isEmpty ? [] : Array(slice)
    }

    public func normalize(pcmBuffer inputBuffer: AVAudioPCMBuffer, computeLevel: Bool = true) -> [Float] {
        let slice = normalizeSlice(pcmBuffer: inputBuffer, computeLevel: computeLevel)
        return slice.isEmpty ? [] : Array(slice)
    }

    /// Normalizes `sampleBuffer` into the internal reusable scratch buffer, returning a slice
    /// valid until the next `normalize*` or `reset()` call on this normalizer.
    func normalizeSlice(_ sampleBuffer: CMSampleBuffer, computeLevel: Bool = true) -> ArraySlice<Float> {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc),
              asbdPtr.pointee.mFormatID == kAudioFormatLinearPCM
        else {
            if computeLevel { lastNormalizedRMSLevel = 0 }
            return [][...]
        }

        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0, frameCount <= Self.maxFramesPerBuffer else {
            if computeLevel { lastNormalizedRMSLevel = 0 }
            return [][...]
        }

        guard let sourceFormat = resolveInputFormat(from: formatDesc, asbd: asbdPtr.pointee) else {
            if computeLevel { lastNormalizedRMSLevel = 0 }
            return [][...]
        }

        let requestedFrames = AVAudioFrameCount(frameCount)
        let inputBuffer: AVAudioPCMBuffer
        if let cached = cachedInputBuffer,
           (cached.format === sourceFormat || cached.format == sourceFormat),
           cached.frameCapacity >= requestedFrames {
            inputBuffer = cached
        } else {
            guard let created = AVAudioPCMBuffer(
                pcmFormat: sourceFormat,
                frameCapacity: requestedFrames
            ) else {
                if computeLevel { lastNormalizedRMSLevel = 0 }
                return [][...]
            }
            cachedInputBuffer = created
            inputBuffer = created
        }
        inputBuffer.frameLength = requestedFrames

        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: inputBuffer.mutableAudioBufferList
        )
        guard copyStatus == noErr else {
            if computeLevel { lastNormalizedRMSLevel = 0 }
            return [][...]
        }

        return normalizeSlice(pcmBuffer: inputBuffer, computeLevel: computeLevel)
    }

    func normalizeSlice(pcmBuffer inputBuffer: AVAudioPCMBuffer, computeLevel: Bool = true) -> ArraySlice<Float> {
        let slice = extractNormalizedSlice(pcmBuffer: inputBuffer)
        if computeLevel {
            if slice.isEmpty {
                lastNormalizedRMSLevel = 0
            } else {
                debugRMSComputationCountForTesting += 1
                lastNormalizedRMSLevel = slice.withUnsafeBufferPointer { buffer in
                    Self.normalizedRMSLevel(from: buffer.baseAddress, count: buffer.count)
                }
            }
        }
        return slice
    }

    private func ensureScratchCount(_ sampleCount: Int) {
        if scratchOutput.count < sampleCount {
            scratchOutput = [Float](repeating: 0, count: sampleCount)
        }
    }

    private static func asbdEquals(_ lhs: AudioStreamBasicDescription, _ rhs: AudioStreamBasicDescription) -> Bool {
        lhs.mSampleRate == rhs.mSampleRate
            && lhs.mFormatID == rhs.mFormatID
            && lhs.mFormatFlags == rhs.mFormatFlags
            && lhs.mBytesPerPacket == rhs.mBytesPerPacket
            && lhs.mFramesPerPacket == rhs.mFramesPerPacket
            && lhs.mBytesPerFrame == rhs.mBytesPerFrame
            && lhs.mChannelsPerFrame == rhs.mChannelsPerFrame
            && lhs.mBitsPerChannel == rhs.mBitsPerChannel
            && lhs.mReserved == rhs.mReserved
    }

    private func resolveInputFormat(
        from formatDesc: CMAudioFormatDescription,
        asbd: AudioStreamBasicDescription
    ) -> AVAudioFormat? {
        var layoutSize = 0
        let layoutPtr = CMAudioFormatDescriptionGetChannelLayout(formatDesc, sizeOut: &layoutSize)
        let layoutTag: AudioChannelLayoutTag? = (layoutPtr != nil && layoutSize >= MemoryLayout<AudioChannelLayout>.size)
            ? layoutPtr?.pointee.mChannelLayoutTag
            : nil
        let cacheableLayout = layoutTag != kAudioChannelLayoutTag_UseChannelDescriptions

        if cacheableLayout,
           let cachedASBD = cachedInputASBD,
           Self.asbdEquals(cachedASBD, asbd),
           cachedInputLayoutTag == layoutTag {
            return cachedInputFormatValid ? cachedInputFormat : nil
        }

        let created = AVAudioFormat(cmAudioFormatDescription: formatDesc)
        debugFormatAllocationCountForTesting += 1
        let isValid = Self.isValidPCMFormat(created)
        if cacheableLayout {
            cachedInputASBD = asbd
            cachedInputLayoutTag = layoutTag
            cachedInputFormat = created
            cachedInputFormatValid = isValid
        }
        return isValid ? created : nil
    }

    private func extractNormalizedSlice(pcmBuffer inputBuffer: AVAudioPCMBuffer) -> ArraySlice<Float> {
        let format = inputBuffer.format
        let frames = Int(inputBuffer.frameLength)
        guard frames > 0,
              frames <= Int(inputBuffer.frameCapacity),
              frames <= Self.maxFramesPerBuffer,
              Self.isValidPCMFormat(format)
        else {
            return [][...]
        }

        // Vectorized fast paths avoid AVAudioConverter when sample rate and Float32 already match.
        if format.sampleRate == Self.sampleRate, format.commonFormat == .pcmFormatFloat32 {
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputBuffer.audioBufferList))
            let sampleCount = frames * 2
            if format.channelCount == 2, format.isInterleaved {
                guard let buf = list.first, let mData = buf.mData else { return [][...] }
                let requiredBytes = sampleCount * MemoryLayout<Float>.stride
                guard Int(buf.mDataByteSize) >= requiredBytes else { return [][...] }
                ensureScratchCount(sampleCount)
                scratchOutput.withUnsafeMutableBytes { dst in
                    if let base = dst.baseAddress { memcpy(base, mData, requiredBytes) }
                }
                return scratchOutput[0..<sampleCount]
            } else if format.channelCount == 2, !format.isInterleaved {
                let requiredPerChannel = frames * MemoryLayout<Float>.stride
                guard list.count >= 2,
                      Int(list[0].mDataByteSize) >= requiredPerChannel,
                      Int(list[1].mDataByteSize) >= requiredPerChannel,
                      let channels = inputBuffer.floatChannelData
                else {
                    return [][...]
                }
                ensureScratchCount(sampleCount)
                var split = DSPSplitComplex(realp: channels[0], imagp: channels[1])
                scratchOutput.withUnsafeMutableBufferPointer { buffer in
                    guard let base = buffer.baseAddress else { return }
                    base.withMemoryRebound(to: DSPComplex.self, capacity: frames) { complexDst in
                        vDSP_ztoc(&split, 1, complexDst, 2, vDSP_Length(frames))
                    }
                }
                return scratchOutput[0..<sampleCount]
            } else if format.channelCount == 1 {
                let requiredPerChannel = frames * MemoryLayout<Float>.stride
                guard let first = list.first,
                      Int(first.mDataByteSize) >= requiredPerChannel,
                      let channels = inputBuffer.floatChannelData
                else {
                    return [][...]
                }
                let mono = channels[0]
                ensureScratchCount(sampleCount)
                var split = DSPSplitComplex(realp: mono, imagp: mono)
                scratchOutput.withUnsafeMutableBufferPointer { buffer in
                    guard let base = buffer.baseAddress else { return }
                    base.withMemoryRebound(to: DSPComplex.self, capacity: frames) { complexDst in
                        vDSP_ztoc(&split, 1, complexDst, 2, vDSP_Length(frames))
                    }
                }
                return scratchOutput[0..<sampleCount]
            }
        }

        guard let converter = resolveConverter(for: format) else { return [][...] }
        let ratio = Self.sampleRate / format.sampleRate
        let scaledFrames = ceil(Double(frames) * ratio)
        guard scaledFrames.isFinite, scaledFrames >= 1 else { return [][...] }
        let maxConvertedFrames = Double(Self.maxFramesPerBuffer) * 6.0
        guard scaledFrames <= maxConvertedFrames else { return [][...] }
        let capacity = AVAudioFrameCount(Int(scaledFrames) + 32)

        let outputBuffer: AVAudioPCMBuffer
        if let cached = cachedOutputBuffer, cached.frameCapacity >= capacity {
            cached.frameLength = 0
            outputBuffer = cached
        } else {
            guard let created = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
                return [][...]
            }
            cachedOutputBuffer = created
            outputBuffer = created
        }

        let state = inputProviderState
        state.buffer = inputBuffer
        state.consumed = false
        defer { state.buffer = nil }

        var convertError: NSError?
        let status = converter.convert(to: outputBuffer, error: &convertError) { _, outStatus in
            if state.consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            state.consumed = true
            outStatus.pointee = .haveData
            return state.buffer
        }
        guard status == .haveData || status == .inputRanDry || status == .endOfStream,
              convertError == nil
        else {
            return [][...]
        }

        let outFrames = Int(outputBuffer.frameLength)
        guard outFrames > 0, outFrames <= Int(outputBuffer.frameCapacity) else { return [][...] }
        let outList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: outputBuffer.audioBufferList))
        guard let outBuf = outList.first, let mData = outBuf.mData else { return [][...] }
        let sampleCount = outFrames * 2
        let requiredBytes = sampleCount * MemoryLayout<Float>.stride
        guard Int(outBuf.mDataByteSize) >= requiredBytes else { return [][...] }
        ensureScratchCount(sampleCount)
        scratchOutput.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress { memcpy(base, mData, requiredBytes) }
        }
        return scratchOutput[0..<sampleCount]
    }

    private static func isValidPCMFormat(_ format: AVAudioFormat) -> Bool {
        format.commonFormat != .otherFormat &&
            format.channelCount >= 1 &&
            format.channelCount <= Self.maxSupportedChannels &&
            format.sampleRate.isFinite &&
            format.sampleRate >= Self.minSupportedSampleRate &&
            format.sampleRate <= Self.maxSupportedSampleRate
    }

    private func resolveConverter(for sourceFormat: AVAudioFormat) -> AVAudioConverter? {
        guard Self.isValidPCMFormat(sourceFormat) else { return nil }
        if let cachedSourceFormat,
           (cachedSourceFormat === sourceFormat || cachedSourceFormat == sourceFormat),
           let cachedConverter {
            return cachedConverter
        }
        let usableSource: AVAudioFormat
        if sourceFormat.channelCount > 2, sourceFormat.channelLayout == nil {
            let layoutTag = kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(sourceFormat.channelCount)
            guard let layout = AVAudioChannelLayout(layoutTag: layoutTag) else {
                return nil
            }
            usableSource = AVAudioFormat(
                commonFormat: sourceFormat.commonFormat,
                sampleRate: sourceFormat.sampleRate,
                interleaved: sourceFormat.isInterleaved,
                channelLayout: layout
            )
        } else {
            usableSource = sourceFormat
        }
        guard let converter = AVAudioConverter(from: usableSource, to: targetFormat) else { return nil }
        cachedSourceFormat = sourceFormat
        cachedConverter = converter
        return converter
    }
}
