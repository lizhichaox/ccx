import AppKit
import AVFoundation
import CCXCore
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import CCXRecord

@Suite("CCXRecord Phase 3")
struct Phase3RecordEngineTests {

    // MARK: - Streaming GIF89a + LZW Encoder Tests

    @Test func streamingGifWriterDeltaCroppingPixelFidelityAndHighEntropyLZW() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccx-sgif-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // 1. Multi-frame delta cropping: full frame 0, moving green block, second move, unchanged frame.
        let deltaURL = root.appendingPathComponent("delta.gif")
        let width = 80
        let height = 60

        func makeBGRA(bgR: UInt8, bgG: UInt8, bgB: UInt8, box: (x: Int, y: Int, w: Int, h: Int, r: UInt8, g: UInt8, b: UInt8)? = nil) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let off = (y * width + x) * 4
                    bytes[off] = bgB
                    bytes[off + 1] = bgG
                    bytes[off + 2] = bgR
                    bytes[off + 3] = 255
                }
            }
            if let box {
                for y in box.y..<(box.y + box.h) {
                    for x in box.x..<(box.x + box.w) {
                        let off = (y * width + x) * 4
                        bytes[off] = box.b
                        bytes[off + 1] = box.g
                        bytes[off + 2] = box.r
                        bytes[off + 3] = 255
                    }
                }
            }
            return bytes
        }

        let frame0 = makeBGRA(bgR: 220, bgG: 40, bgB: 40)
        let frame1 = makeBGRA(bgR: 220, bgG: 40, bgB: 40, box: (10, 12, 16, 14, 30, 210, 60))
        let frame2 = makeBGRA(bgR: 220, bgG: 40, bgB: 40, box: (44, 24, 16, 14, 30, 80, 230))
        let frame3 = frame2 // Completely identical -> 1x1 transparent frame.

        let fd = Darwin.open(deltaURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        do {
            defer { _ = Darwin.close(fd) }
            let writer = try StreamingGifWriter(outputFD: fd, width: width, height: height, loopCount: 0)

            try writer.appendFrame(bgraBytes: frame0, delaySeconds: 0.12)
            #expect(writer.lastDirtyRectForTesting == StreamingGifWriter.DirtyRect(x: 0, y: 0, width: width, height: height))
            #expect(!writer.lastUsedTransparencyForTesting)

            try writer.appendFrame(bgraBytes: frame1, delaySeconds: 0.20)
            #expect(writer.lastDirtyRectForTesting == StreamingGifWriter.DirtyRect(x: 10, y: 12, width: 16, height: 14))
            #expect(writer.lastUsedTransparencyForTesting)

            try writer.appendFrame(bgraBytes: frame2, delaySeconds: 0.30)
            // Must span both old box (10..25, 12..25) and new box (44..59, 24..37).
            #expect(writer.lastDirtyRectForTesting == StreamingGifWriter.DirtyRect(x: 10, y: 12, width: 50, height: 26))
            #expect(writer.lastUsedTransparencyForTesting)

            try writer.appendFrame(bgraBytes: frame3, delaySeconds: 0.15)
            #expect(writer.lastDirtyRectForTesting == StreamingGifWriter.DirtyRect(x: 0, y: 0, width: 1, height: 1))
            #expect(writer.lastUsedTransparencyForTesting)

            try writer.finish()
            #expect(writer.encodedFrameCount == 4)
        }

        // Decode back via Apple ImageIO CGImageSource and verify structure, loop, delays, and pixels.
        let source = try #require(CGImageSourceCreateWithURL(deltaURL as CFURL, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.gif.identifier)
        #expect(CGImageSourceGetCount(source) == 4)

        let containerProps = try #require(CGImageSourceCopyProperties(source, nil) as? [CFString: Any])
        let containerGIF = try #require(containerProps[kCGImagePropertyGIFDictionary] as? [CFString: Any])
        #expect((containerGIF[kCGImagePropertyGIFLoopCount] as? Int) == 0)

        let expectedDelays = [0.12, 0.20, 0.30, 0.15]
        for (idx, expectedDelay) in expectedDelays.enumerated() {
            let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, idx, nil) as? [CFString: Any])
            let gifProps = try #require(props[kCGImagePropertyGIFDictionary] as? [CFString: Any])
            let delay = (gifProps[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                ?? (gifProps[kCGImagePropertyGIFDelayTime] as? Double) ?? 0
            #expect(abs(delay - expectedDelay) < 0.015)
        }

        let decoded0 = try renderRGBABytes(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
        let decoded1 = try renderRGBABytes(try #require(CGImageSourceCreateImageAtIndex(source, 1, nil)))
        let decoded2 = try renderRGBABytes(try #require(CGImageSourceCreateImageAtIndex(source, 2, nil)))
        let decoded3 = try renderRGBABytes(try #require(CGImageSourceCreateImageAtIndex(source, 3, nil)))
        #expect(decoded0.width == width && decoded0.height == height)

        // Frame 0: red background everywhere.
        assertPixelClose(decoded0, x: 5, y: 5, r: 220, g: 40, b: 40, tolerance: 2)
        assertPixelClose(decoded0, x: 15, y: 18, r: 220, g: 40, b: 40, tolerance: 2)

        // Frame 1: green box at (15, 18), unchanged red background at (5, 5) and (50, 30).
        assertPixelClose(decoded1, x: 5, y: 5, r: 220, g: 40, b: 40, tolerance: 2)
        assertPixelClose(decoded1, x: 15, y: 18, r: 30, g: 210, b: 60, tolerance: 2)
        assertPixelClose(decoded1, x: 50, y: 30, r: 220, g: 40, b: 40, tolerance: 2)

        // Frame 2: old box restored to red (15, 18), new blue box at (50, 30), static bg at (5, 5).
        assertPixelClose(decoded2, x: 5, y: 5, r: 220, g: 40, b: 40, tolerance: 2)
        assertPixelClose(decoded2, x: 15, y: 18, r: 220, g: 40, b: 40, tolerance: 2)
        assertPixelClose(decoded2, x: 50, y: 30, r: 30, g: 80, b: 230, tolerance: 2)

        // Frame 3: identical to frame 2.
        assertPixelClose(decoded3, x: 5, y: 5, r: 220, g: 40, b: 40, tolerance: 2)
        assertPixelClose(decoded3, x: 50, y: 30, r: 30, g: 80, b: 230, tolerance: 2)

        // 2. High-entropy 200x200 frame (>4000 unique colors -> full Median-Cut + 9->10->11->12-bit LZW + clear reset).
        let hiW = 200
        let hiH = 200
        var hiBytes = [UInt8](repeating: 0, count: hiW * hiH * 4)
        var rng: UInt64 = 0x1234_5678_9ABC_DEF0
        for y in 0..<hiH {
            for x in 0..<hiW {
                rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let jitter = Int((rng >> 56) & 0x1F) - 16
                let r = UInt8(min(255, max(0, (x * 255) / (hiW - 1) + jitter)))
                let g = UInt8(min(255, max(0, (y * 255) / (hiH - 1) + jitter)))
                let b = UInt8(min(255, max(0, ((x + y) * 255) / (hiW + hiH - 2))))
                let off = (y * hiW + x) * 4
                hiBytes[off] = b
                hiBytes[off + 1] = g
                hiBytes[off + 2] = r
                hiBytes[off + 3] = 255
            }
        }

        let hiURL = root.appendingPathComponent("high-entropy.gif")
        let hiFD = Darwin.open(hiURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        try #require(hiFD >= 0)
        do {
            defer { _ = Darwin.close(hiFD) }
            let hiWriter = try StreamingGifWriter(outputFD: hiFD, width: hiW, height: hiH, loopCount: 0)
            try hiWriter.appendFrame(bgraBytes: hiBytes, delaySeconds: 0.05)
            try hiWriter.finish()
        }

        let hiSource = try #require(CGImageSourceCreateWithURL(hiURL as CFURL, nil))
        #expect(CGImageSourceGetCount(hiSource) == 1)
        let hiDecoded = try renderRGBABytes(try #require(CGImageSourceCreateImageAtIndex(hiSource, 0, nil)))
        #expect(hiDecoded.width == hiW && hiDecoded.height == hiH)

        // Verify low mean quantization error across all 40,000 pixels (proves LZW stream stayed in lockstep).
        var totalChannelError = 0
        for p in 0..<(hiW * hiH) {
            let off = p * 4
            let origB = Int(hiBytes[off])
            let origG = Int(hiBytes[off + 1])
            let origR = Int(hiBytes[off + 2])
            let decR = Int(hiDecoded.rgba[off])
            let decG = Int(hiDecoded.rgba[off + 1])
            let decB = Int(hiDecoded.rgba[off + 2])
            totalChannelError += abs(origR - decR) + abs(origG - decG) + abs(origB - decB)
        }
        let meanChannelError = Double(totalChannelError) / Double(hiW * hiH * 3)
        #expect(meanChannelError < 14.0)
    }

    @Test func gifEncoderReportsProgressCancelsMidFinalizeAndStaysBoundedOn150FrameStressRun() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccx-gif-p3-\(UUID().uuidString)", isDirectory: true)
        try RecordingFileSecurity.ensureSecureStagingDirectory(at: root)
        defer { try? fm.removeItem(at: root) }

        // 1. Progress callback reports monotonic values reaching 1.0 during finalize.
        let progressURL = root.appendingPathComponent("CCX-Rec-progress.gif")
        let progressValues = OSAllocatedUnfairLock<[Double]>(initialState: [])
        let progressEncoder = try GifRecordingEncoder(
            outputURL: progressURL,
            pixelSize: CGSize(width: 96, height: 64),
            fps: 30,
            onFinalizeProgress: { value in
                progressValues.withLock { $0.append(value) }
            }
        )
        for idx in 0..<20 {
            let pb = try #require(makeDistinctFramePixelBuffer(width: 96, height: 64, frameIndex: idx))
            progressEncoder.appendVideo(pixelBuffer: pb, pts: CMTime(value: CMTimeValue(idx), timescale: 30))
            _ = await progressEncoder.debugMaterializedFrameCount()
        }
        let progSummary = try await progressEncoder.finish()
        #expect(progSummary.frameCount == 20)
        let reported = progressValues.withLock { $0 }
        #expect(reported.count >= 5)
        #expect(reported.first ?? 0 > 0)
        #expect(reported.last == 1.0)
        for pair in zip(reported, reported.dropFirst()) {
            #expect(pair.1 > pair.0)
        }

        // 2. Mid-finalize cancellation aborts between frames within milliseconds and removes partial output.
        let cancelURL = root.appendingPathComponent("CCX-Rec-midcancel.gif")
        let cancelEncoder = try GifRecordingEncoder(
            outputURL: cancelURL,
            pixelSize: CGSize(width: 128, height: 96),
            fps: 30
        )
        for idx in 0..<30 {
            let pb = try #require(makeDistinctFramePixelBuffer(width: 128, height: 96, frameIndex: idx))
            cancelEncoder.appendVideo(pixelBuffer: pb, pts: CMTime(value: CMTimeValue(idx), timescale: 30))
            _ = await cancelEncoder.debugMaterializedFrameCount()
        }
        let cancelTimestamp = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)
        let encodedFramesBeforeCancel = OSAllocatedUnfairLock<Int>(initialState: 0)
        cancelEncoder.onBeforeEncodeFrameForTesting = { [weak cancelEncoder] frameIdx in
            encodedFramesBeforeCancel.withLock { $0 = frameIdx }
            if frameIdx == 4 {
                cancelTimestamp.withLock { $0 = ProcessInfo.processInfo.systemUptime }
                cancelEncoder?.cancel()
            }
        }
        await #expect(throws: CancellationError.self) {
            _ = try await cancelEncoder.finish()
        }
        let finishAfterCancelTime = ProcessInfo.processInfo.systemUptime
        let triggeredAt = try #require(cancelTimestamp.withLock { $0 })
        #expect(finishAfterCancelTime - triggeredAt < 0.25)
        #expect(encodedFramesBeforeCancel.withLock { $0 } == 4)
        #expect(!fm.fileExists(atPath: cancelURL.path))
        #expect(await cancelEncoder.debugIsDestinationReleased())

        // 3. 150-frame multi-frame stress run stays O(1) in resident memory and decodes all 150 frames cleanly.
        let stressURL = root.appendingPathComponent("CCX-Rec-stress150.gif")
        let stressEncoder = try GifRecordingEncoder(
            outputURL: stressURL,
            pixelSize: CGSize(width: 320, height: 240),
            fps: 30
        )
        for idx in 0..<150 {
            let pb = try #require(makeDistinctFramePixelBuffer(width: 320, height: 240, frameIndex: idx))
            stressEncoder.appendVideo(pixelBuffer: pb, pts: CMTime(value: CMTimeValue(idx), timescale: 30))
            _ = await stressEncoder.debugMaterializedFrameCount()
        }
        let beforeFinishFootprint = currentPhysicalFootprintBytes()
        let stressSummary = try await stressEncoder.finish()
        let afterFinishFootprint = currentPhysicalFootprintBytes()
        #expect(stressSummary.frameCount == 150)
        #expect(await stressEncoder.debugIsDestinationReleased())

        // Streaming finalize reads one frame at a time; footprint growth across finish() stays tightly bounded
        // (headroom accounts for concurrent AppKit test panels in the shared test-runner process).
        if let beforeFinishFootprint, let afterFinishFootprint, afterFinishFootprint > beforeFinishFootprint {
            let finishDeltaMB = Double(afterFinishFootprint - beforeFinishFootprint) / (1024 * 1024)
            #expect(finishDeltaMB < 64.0)
        }

        let stressSource = try #require(CGImageSourceCreateWithURL(stressURL as CFURL, nil))
        #expect(CGImageSourceGetCount(stressSource) == 150)
        let firstImage = try #require(CGImageSourceCreateImageAtIndex(stressSource, 0, nil))
        let lastImage = try #require(CGImageSourceCreateImageAtIndex(stressSource, 149, nil))
        #expect(firstImage.width == 320 && firstImage.height == 240)
        #expect(lastImage.width == 320 && lastImage.height == 240)

        // 4. Direct O(1) StreamingGifWriter buffer invariance check across 150 frames (zero per-frame RAM growth).
        let o1URL = root.appendingPathComponent("CCX-Rec-o1-mem.gif")
        let o1FD = Darwin.open(o1URL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        try #require(o1FD >= 0)
        do {
            defer { _ = Darwin.close(o1FD) }
            let o1Writer = try StreamingGifWriter(outputFD: o1FD, width: 320, height: 240, loopCount: 0)
            var frameBuf = [UInt8](repeating: 0, count: 320 * 240 * 4)
            var bytesAfterFrame1 = 0
            for idx in 0..<150 {
                let bVal = UInt8((idx * 29) & 0xFF)
                let boxX = (idx * 7) % 260
                let boxY = (idx * 5) % 180
                for y in boxY..<(boxY + 48) {
                    let row = y * 320 * 4
                    for x in boxX..<(boxX + 48) {
                        let off = row + x * 4
                        frameBuf[off] = bVal
                        frameBuf[off + 1] = 180
                        frameBuf[off + 2] = UInt8(255 - bVal)
                        frameBuf[off + 3] = 255
                    }
                }
                try o1Writer.appendFrame(bgraBytes: frameBuf, delaySeconds: 0.04)
                if idx == 1 {
                    bytesAfterFrame1 = o1Writer.debugResidentBufferBytesForTesting
                }
            }
            let bytesAfterFrame150 = o1Writer.debugResidentBufferBytesForTesting
            #expect(bytesAfterFrame1 > 0)
            #expect(bytesAfterFrame150 == bytesAfterFrame1)
            #expect(bytesAfterFrame150 < 4 * 1024 * 1024)
            try o1Writer.finish()
            #expect(o1Writer.encodedFrameCount == 150)
        }
    }

    // MARK: - Audio Vectorization, ASBD Cache, Ring Buffer & computeLevel Tests

    @Test func audioNormalizerCachesASBDVectorizesInterleaveAndSkipsRMSWhenDisabled() throws {
        let normalizer = AudioSampleNormalizer()

        // 1. ASBD struct equality caching allocates AVAudioFormat only once across repeated buffers.
        let stereoSamples = [Float](repeating: 0.4, count: 256)
        for idx in 0..<30 {
            let buf = try #require(DualAudioMixer.makePCMSampleBuffer(
                interleavedStereoFloat32: stereoSamples,
                pts: CMTime(value: CMTimeValue(idx * 128), timescale: 48_000)
            ))
            let out = normalizer.normalize(buf, computeLevel: false)
            #expect(out.count == 256)
        }
        #expect(normalizer.debugFormatAllocationCountForTesting == 1)
        #expect(normalizer.debugRMSComputationCountForTesting == 0)
        #expect(normalizer.lastNormalizedRMSLevel == 0)

        // Changing sample rate invalidates the ASBD cache cleanly and computes RMS when requested.
        let buf44k = try #require(DualAudioMixer.makePCMSampleBuffer(
            interleavedStereoFloat32: stereoSamples,
            pts: CMTime(value: 0, timescale: 44_100),
            sampleRate: 44_100
        ))
        let resampled = normalizer.normalize(buf44k, computeLevel: true)
        #expect(!resampled.isEmpty)
        #expect(normalizer.debugFormatAllocationCountForTesting == 2)
        #expect(normalizer.debugRMSComputationCountForTesting == 1)
        #expect(normalizer.lastNormalizedRMSLevel > 0.5)

        // 2. vDSP_ztoc non-interleaved stereo -> interleaved exactness across odd/even/large counts.
        let nonInterleavedStereo = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        for frameCount in [1, 17, 1024] {
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: nonInterleavedStereo, frameCapacity: AVAudioFrameCount(frameCount)))
            pcm.frameLength = AVAudioFrameCount(frameCount)
            let left = try #require(pcm.floatChannelData?[0])
            let right = try #require(pcm.floatChannelData?[1])
            for i in 0..<frameCount {
                left[i] = Float(i) / Float(max(1, frameCount))
                right[i] = -Float(i + 1) / Float(max(1, frameCount + 1))
            }
            let out = normalizer.normalize(pcmBuffer: pcm, computeLevel: false)
            #expect(out.count == frameCount * 2)
            for i in 0..<frameCount {
                #expect(out[i * 2] == left[i])
                #expect(out[i * 2 + 1] == right[i])
            }
        }

        // 3. vDSP_ztoc mono -> interleaved stereo exactness across odd/even/large counts.
        let monoFormat = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        for frameCount in [1, 17, 1024] {
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(frameCount)))
            pcm.frameLength = AVAudioFrameCount(frameCount)
            let mono = try #require(pcm.floatChannelData?[0])
            for i in 0..<frameCount {
                mono[i] = sinf(Float(i) * 0.13) * 0.7
            }
            let out = normalizer.normalize(pcmBuffer: pcm, computeLevel: false)
            #expect(out.count == frameCount * 2)
            for i in 0..<frameCount {
                #expect(out[i * 2] == mono[i])
                #expect(out[i * 2 + 1] == mono[i])
            }
        }
        // Still only the 1 RMS computation from the computeLevel: true call above.
        #expect(normalizer.debugRMSComputationCountForTesting == 1)
    }

    @Test func dualAudioMixerVectorizedSoftClipAndCircularRingBufferWrapAround() {
        // 1. Sub-knee (<= 0.85) short-circuit preserves exact vDSP_vadd sums.
        let subSys: [Float] = [0.40, -0.50, 0.85, -0.85, 0.125, -0.375]
        let subMic: [Float] = [0.45, -0.35, 0.0, 0.0, 0.25, 0.125]
        let subMixed = DualAudioMixer.mix(system: subSys, microphone: subMic)
        #expect(subMixed.count == subSys.count)
        for i in 0..<subSys.count {
            #expect(abs(subMixed[i] - (subSys[i] + subMic[i])) < 1e-6)
        }

        // 2. Over-knee (> 0.85) across >512 chunk boundary matches scalar C1 tanh formula precisely.
        let count = 1_200
        var overSys = [Float](repeating: 0, count: count)
        var overMic = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let phase = Float(i) * 0.07
            overSys[i] = sinf(phase) * 1.1
            overMic[i] = cosf(phase * 0.5) * 0.9
        }
        let overMixed = DualAudioMixer.mix(system: overSys, microphone: overMic)
        #expect(overMixed.count == count)
        for i in 0..<count {
            let sum = overSys[i] + overMic[i]
            let expected: Float
            if abs(sum) <= 0.85 {
                expected = sum
            } else {
                let shaped = 0.85 + 0.15 * Darwin.tanhf((abs(sum) - 0.85) / 0.15)
                expected = sum >= 0 ? shaped : -shaped
            }
            #expect(abs(overMixed[i] - expected) < 1e-5)
        }

        // 3. Non-finite samples in either stream sanitize to 0 while preserving the finite partner.
        let mixedDirty = DualAudioMixer.mix(
            system: [.nan, .infinity, -.infinity, 0.3],
            microphone: [0.5, 0.2, -0.4, .nan]
        )
        #expect(abs(mixedDirty[0] - 0.5) < 1e-6)
        #expect(abs(mixedDirty[1] - 0.2) < 1e-6)
        #expect(abs(mixedDirty[2] - (-0.4)) < 1e-6)
        #expect(abs(mixedDirty[3] - 0.3) < 1e-6)

        // 4. Direct AudioFloatRingBuffer wrap-around, overflow drop, and oversized write.
        var ring = AudioFloatRingBuffer(capacity: 16)
        var scratch: [Float] = []
        #expect(ring.append([0, 1, 2, 3, 4, 5, 6, 7, 8, 9][...]) == 0)
        #expect(Array(ring.peekPrefix(6, into: &scratch)) == [0, 1, 2, 3, 4, 5])
        ring.discardFirst(6)
        #expect(ring.head == 6 && ring.count == 4)

        // Append 10 more -> wraps across end of capacity 16 into indices 0..<4.
        #expect(ring.append([10, 11, 12, 13, 14, 15, 16, 17, 18, 19][...]) == 0)
        #expect(ring.count == 14)
        #expect(Array(ring.peekPrefix(14, into: &scratch)) == [6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19])

        // Overflow drops oldest 4 floats cleanly.
        #expect(ring.append([20, 21, 22, 23, 24, 25][...]) == 4)
        #expect(ring.count == 16)
        #expect(Array(ring.peekPrefix(16, into: &scratch)) == [10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25])

        // 5. DualAudioMixer streaming wrap-around across > 2.5x maxBufferedFloats.
        var mixer = DualAudioMixer()
        for chunk in 0..<120 {
            let pts = CMTime(value: CMTimeValue(chunk * 1_000), timescale: 48_000)
            let micVal = Float(chunk % 5) * 0.05
            #expect(mixer.pushMicrophone([Float](repeating: micVal, count: 2_000), pts: pts).isEmpty)
            let out = mixer.pushSystem([Float](repeating: 0.1, count: 2_000), pts: pts)
            #expect(out.count == 1)
            #expect(out[0].samples.count == 2_000)
            #expect(abs(out[0].samples[0] - (0.1 + micVal)) < 1e-5)
        }
        #expect(mixer.unreadMicCountForTesting == 0)
    }

    // MARK: - Per-Session Temp Directory Hygiene Tests

    @Test func videoWriterIsolatesTempDirectoryAndCleanupSweepsAbandonedSubdirectories() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccx-tempdir-\(UUID().uuidString)", isDirectory: true)
        try RecordingFileSecurity.ensureSecureStagingDirectory(at: root)
        defer { try? fm.removeItem(at: root) }

        // 1. VideoRecordingWriter places directoryForTemporaryFiles in a dedicated 0700 per-session subdir.
        let mp4URL = root.appendingPathComponent("CCX-Rec-session.mp4")
        let writer = try VideoRecordingWriter(
            outputURL: mp4URL,
            format: .mp4,
            pixelSize: CGSize(width: 64, height: 48),
            capturesSystemAudio: true,
            capturesMicrophone: true
        )
        let tempDir = writer.tempDirectoryURLForTesting
        #expect(writer.writerTemporaryDirectoryForTesting == tempDir)
        #expect(tempDir.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL)
        var st = stat()
        #expect(lstat(tempDir.path, &st) == 0)
        #expect((st.st_mode & S_IFMT) == S_IFDIR)
        #expect((st.st_mode & 0o777) == 0o700)

        writer.cancelAndWait()
        #expect(!fm.fileExists(atPath: tempDir.path))
        #expect(!fm.fileExists(atPath: mp4URL.path))

        // 2. cleanupStagingDirectory sweeps abandoned .CCX-Rec-*.tmp subdirectories while protecting active & symlinks.
        let staleMP4 = root.appendingPathComponent("CCX-Rec-abandoned.mp4")
        let staleTemp = try RecordingFileSecurity.createPrivateTempSubdirectory(for: staleMP4)
        try Data("orphan-moov".utf8).write(to: staleTemp.appendingPathComponent("frag.tmp"))

        let activeMP4 = root.appendingPathComponent("CCX-Rec-active.mp4")
        try Data("active".utf8).write(to: activeMP4)
        let activeTemp = try RecordingFileSecurity.createPrivateTempSubdirectory(for: activeMP4)
        let activeFrag = activeTemp.appendingPathComponent("live.tmp")
        try Data("live".utf8).write(to: activeFrag)

        let victimDir = root.appendingPathComponent("victim-dir", isDirectory: true)
        try fm.createDirectory(at: victimDir, withIntermediateDirectories: true)
        let victimFile = victimDir.appendingPathComponent("precious.txt")
        try Data("keep".utf8).write(to: victimFile)
        let symlinkTemp = root.appendingPathComponent(".CCX-Rec-evil.mp4.tmp")
        try fm.createSymbolicLink(at: symlinkTemp, withDestinationURL: victimDir)

        RecordingFileSecurity.cleanupStagingDirectory(
            at: root,
            olderThan: 0,
            activeFileURLs: [activeMP4]
        )

        #expect(!fm.fileExists(atPath: staleTemp.path))
        #expect(fm.fileExists(atPath: activeTemp.path))
        #expect(fm.fileExists(atPath: activeFrag.path))
        #expect(fm.fileExists(atPath: victimFile.path))
    }

    // MARK: - HUD VoiceOver Accessibility & Finalize Progress Tests

    @Test @MainActor func hudControlsExposeVoiceOverRolesLabelsValuesAndFinalizeProgress() throws {
        func collectViews(in root: NSView) -> [NSView] {
            var all: [NSView] = [root]
            for child in root.subviews {
                all.append(contentsOf: collectViews(in: child))
            }
            return all
        }

        for language in CCXLanguage.allCases {
            try CCXL10n.withLanguageForTesting(language) {
                let settings = RecordingSettings(
                    format: .gif,
                    gifFPS: 15,
                    capturesSystemAudio: true,
                    capturesMicrophone: true
                )
                let panel = RecordingControlPanel(
                    captureRect: CGRect(x: 200, y: 200, width: 480, height: 320),
                    visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                    settings: settings
                )
                defer { panel.tearDown() }

                // Ready phase: FormatSegmentedControl, FormatSegmentButtons, PrimaryPillButton, CloseIconButton, toggles.
                let readyRow = try #require(panel.activeRowView)
                let readyViews = collectViews(in: readyRow)

                let formatGroup = try #require(readyViews.first { $0 is FormatSegmentedControl })
                #expect(formatGroup.accessibilityRole() == .radioGroup)
                #expect(!(formatGroup.accessibilityLabel() ?? "").isEmpty)

                let segmentButtons = readyViews.filter { $0.accessibilityRole() == .radioButton }
                #expect(segmentButtons.count == RecordingFormat.allCases.count)
                let chosenCount = segmentButtons.filter { ($0.accessibilityValue() as? Int) == 1 }.count
                #expect(chosenCount == 1)
                for seg in segmentButtons {
                    #expect(!(seg.accessibilityLabel() ?? "").isEmpty)
                }

                let startPill = try #require(readyViews.first { $0 is PrimaryPillButton })
                #expect(startPill.accessibilityRole() == .button)
                #expect(!(startPill.accessibilityLabel() ?? "").isEmpty)

                let closeBtn = try #require(readyViews.first { $0 is CloseIconButton })
                #expect(closeBtn.accessibilityRole() == .button)
                #expect(!(closeBtn.accessibilityLabel() ?? "").isEmpty)

                // Recording phase: MicLevelMeterView role, label, and dynamic percentage value.
                var mp4Mic = settings
                mp4Mic.format = .mp4
                panel.update(phase: .recording, settings: mp4Mic, elapsedSeconds: 3)
                let recRow = try #require(panel.activeRowView)
                let micMeter = try #require(collectViews(in: recRow).first { $0 is MicLevelMeterView } as? MicLevelMeterView)
                #expect(micMeter.isAccessibilityElement())
                #expect(micMeter.accessibilityRole() == .levelIndicator)
                #expect(!(micMeter.accessibilityLabel() ?? "").isEmpty)
                #expect((micMeter.accessibilityValue() as? String) == "0%")

                panel.updateMicrophoneLevel(0.65)
                #expect((micMeter.accessibilityValue() as? String) == "65%")
                panel.updateMicrophoneLevel(0)
                #expect((micMeter.accessibilityValue() as? String) == "0%")

                // Finalizing phase: real percentage progress string in both en & zh-Hans with clean layout.
                panel.update(phase: .finalizing, settings: settings, elapsedSeconds: 3)
                panel.updateFinalizingProgress(0.42)
                let expectedProgress = language == .en ? "Encoding GIF 42%..." : "正在生成 GIF 42%…"
                #expect(panel.finalizingTextForTesting == expectedProgress)
                panel.contentView?.layoutSubtreeIfNeeded()
                let bounds = panel.contentContainerBounds
                for frame in panel.activeControlFramesInContent {
                    #expect(frame.minX >= -0.5 && frame.maxX <= bounds.width + 0.5)
                }

                // Completed phase: HUDIconOnlyButtons (Copy, Save As, Reveal), PrimaryPillButton, CloseIconButton.
                let result = RecordingResult(
                    fileURL: URL(fileURLWithPath: "/tmp/a11y-test.gif"),
                    format: .gif,
                    duration: 3,
                    fileSizeBytes: 512_000,
                    pixelSize: CGSize(width: 480, height: 320),
                    screenRect: CGRect(x: 200, y: 200, width: 480, height: 320)
                )
                panel.update(phase: .completed(result), settings: settings, elapsedSeconds: 3)
                let doneRow = try #require(panel.activeRowView)
                let doneViews = collectViews(in: doneRow)
                let iconOnlyButtons = doneViews.filter { $0 is HUDIconOnlyButton }
                #expect(iconOnlyButtons.count == 3)
                for btn in iconOnlyButtons {
                    #expect(btn.accessibilityRole() == .button)
                    #expect(!(btn.accessibilityLabel() ?? "").isEmpty)
                    if let control = btn as? NSControl {
                        #expect(control.focusRingType == .none)
                        #expect(control.refusesFirstResponder)
                    }
                }
            }
        }
    }

    @MainActor
    @Test("RecordingCoordinator switches back to Smart Snip on S key in ready phase only")
    func recordingCoordinatorSwitchesToSnipInReadyPhase() {
        let coordinator = RecordingCoordinator()
        let region = RecordingRegion(
            displayID: 1,
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            localRect: CGRect(x: 120, y: 140, width: 640, height: 360),
            screenRect: CGRect(x: 120, y: 140, width: 640, height: 360),
            scale: 2
        )
        var capturedRegion: RecordingRegion?
        coordinator.startSession(region: region) { outcome in
            if case .switchToSnip(let returned) = outcome {
                capturedRegion = returned
            }
        }
        defer { coordinator.cancelActiveSession() }

        let winNum = coordinator.controlPanelWindowNumberForTesting ?? 0
        #expect(winNum > 0)
        let handled = coordinator.handleLocalKeyDown(
            keyCode: 1,
            modifiers: [],
            chars: "s",
            windowNumber: winNum,
            isEditingText: false
        )
        #expect(handled)
        #expect(!coordinator.isSessionActive)
        #expect(capturedRegion?.localRect == region.localRect)
        #expect(capturedRegion?.displayID == region.displayID)
    }

    @MainActor
    @Test("RecordingControlPanel uses dark tinted glass surface and suppresses button focus rings")
    func recordingControlPanelDarkGlassAndNoFocusRing() {
        let panel = RecordingControlPanel(
            captureRect: CGRect(x: 100, y: 100, width: 640, height: 360),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            settings: RecordingSettings()
        )
        defer { panel.tearDown() }

        #expect(panel.initialFirstResponder == nil)
        #expect(!(panel.firstResponder is NSButton))
        #expect(panel.contentView?.appearance?.name == .darkAqua)
        if #available(macOS 26.0, *), let glass = panel.contentView as? NSGlassEffectView {
            #expect(glass.tintColor != nil)
        }

        func collectButtons(in root: NSView) -> [NSButton] {
            var result: [NSButton] = []
            if let btn = root as? NSButton { result.append(btn) }
            for sub in root.subviews { result.append(contentsOf: collectButtons(in: sub)) }
            return result
        }

        if let row = panel.activeRowView {
            let buttons = collectButtons(in: row)
            #expect(!buttons.isEmpty)
            for button in buttons {
                #expect(button.focusRingType == .none)
                #expect(button.refusesFirstResponder)
            }
        }
    }

    // MARK: - Helpers

    private func renderRGBABytes(_ image: CGImage) throws -> (width: Int, height: Int, rgba: [UInt8]) {
        let w = image.width
        let h = image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try #require(rgba.withUnsafeMutableBytes { raw in
            CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        })
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (w, h, rgba)
    }

    private func assertPixelClose(
        _ img: (width: Int, height: Int, rgba: [UInt8]),
        x: Int,
        y: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8,
        tolerance: Int
    ) {
        let off = (y * img.width + x) * 4
        #expect(abs(Int(img.rgba[off]) - Int(r)) <= tolerance)
        #expect(abs(Int(img.rgba[off + 1]) - Int(g)) <= tolerance)
        #expect(abs(Int(img.rgba[off + 2]) - Int(b)) <= tolerance)
    }

    private func makeDistinctFramePixelBuffer(width: Int, height: Int, frameIndex: Int) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pb = pixelBuffer else { return nil }
        guard CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let boxW = max(16, width / 3)
        let boxH = max(16, height / 3)
        let maxX = max(1, width - boxW)
        let maxY = max(1, height - boxH)
        let boxX = (frameIndex * 11) % maxX
        let boxY = (frameIndex * 7) % maxY
        let boxR = UInt8((frameIndex * 37 + 40) % 256)
        let boxG = UInt8((220 - (frameIndex * 23) % 180))
        let boxB = UInt8((frameIndex * 53 + 60) % 256)
        var bgPixel: [UInt8] = [210, 40, 30, 255]
        memset_pattern4(base, &bgPixel, bytesPerRow * height)
        for y in boxY..<(boxY + boxH) {
            let row = y * bytesPerRow
            for x in boxX..<(boxX + boxW) {
                let off = row + x * 4
                ptr[off] = boxB
                ptr[off + 1] = boxG
                ptr[off + 2] = boxR
                ptr[off + 3] = 255
            }
        }
        return pb
    }

    private func currentPhysicalFootprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return info.phys_footprint
    }
}
