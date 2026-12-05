import CoreGraphics
import CoreVideo
import Foundation

/// Canonical `32BGRA` (little-endian `[B, G, R, X]`) frame buffer with precomputed horizontal
/// row signatures and gradient energy for fast, low-allocation vertical scroll stitching.
public struct ScrollFrameBuffer: Sendable {
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    public let bgraData: Data
    public let colorSpaceName: String?
    public let iccProfileData: Data?

    let marginLeft: Int
    let marginRight: Int
    let signatureWidth: Int
    /// Flattened `height * signatureWidth` 8-bit luma samples in top-down row order.
    let rowSignatures: [UInt8]
    /// Horizontal luma gradient energy per row across `signatureWidth` interior samples.
    let rowEnergy: [Int32]
    /// Combined horizontal + vertical luma contrast per row across interior samples.
    let rowContrast: [Int32]

    private static let signatureSampleLimit = 64
    public static let maxFrameDimension = 16_384
    public static let maxFrameBytes = 256 * 1024 * 1024

    /// Canonical bitmap info matching `kCVPixelFormatType_32BGRA` on macOS (little-endian `arm64` and `x86_64`).
    nonisolated static var canonicalBitmapInfo: CGBitmapInfo {
        CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
    }

    private static func checkedFrameByteLayout(width: Int, height: Int) -> (bytesPerRow: Int, byteCount: Int)? {
        guard width >= 4, height >= 8, width <= maxFrameDimension, height <= maxFrameDimension else { return nil }
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow else { return nil }
        let (byteCount, countOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !countOverflow, byteCount > 0, byteCount <= maxFrameBytes else { return nil }
        return (bytesPerRow, byteCount)
    }

    private static func resolvedOutputRGBColorSpace(for colorSpace: CGColorSpace?) -> CGColorSpace {
        if let space = colorSpace, space.model == .rgb {
            if space.supportsOutput && !CGColorSpaceUsesExtendedRange(space) && !CGColorSpaceUsesITUR_2100TF(space) {
                return space
            }
            if let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) {
                return displayP3
            }
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    /// Initializes a canonical buffer directly from a ScreenCaptureKit `kCVPixelFormatType_32BGRA`
    /// `CVPixelBuffer`, releasing the read-only pixel buffer lock before returning.
    public init?(pixelBuffer: CVPixelBuffer) {
        self.init(pixelBuffer: pixelBuffer, extractColorSpace: true)
    }

    init?(pixelBuffer: CVPixelBuffer, extractColorSpace: Bool) {
        guard !CVPixelBufferIsPlanar(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard let layout = Self.checkedFrameByteLayout(width: width, height: height) else { return nil }
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }

        let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockResult == kCVReturnSuccess, let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dstBytesPerRow = layout.bytesPerRow
        guard srcBytesPerRow >= dstBytesPerRow else { return nil }

        // Validate that reading all rows stays strictly inside the backing allocation.
        let dataSize = CVPixelBufferGetDataSize(pixelBuffer)
        let (leadingRowsBytes, leadingOverflow) = srcBytesPerRow.multipliedReportingOverflow(by: height - 1)
        guard !leadingOverflow else { return nil }
        let (requiredSrcBytes, totalOverflow) = leadingRowsBytes.addingReportingOverflow(dstBytesPerRow)
        guard !totalOverflow, requiredSrcBytes <= dataSize else { return nil }

        // Avoid zero-filling 10–25 MB before immediately overwriting every byte at 20 Hz.
        let data: Data
        if srcBytesPerRow == dstBytesPerRow {
            data = Data(bytes: baseAddress, count: layout.byteCount)
        } else {
            let rawStorage = UnsafeMutableRawPointer.allocate(byteCount: layout.byteCount, alignment: 16)
            let dstPtr = rawStorage.assumingMemoryBound(to: UInt8.self)
            let srcPtr = baseAddress.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                dstPtr.advanced(by: y * dstBytesPerRow)
                    .initialize(from: srcPtr.advanced(by: y * srcBytesPerRow), count: dstBytesPerRow)
            }
            data = Data(bytesNoCopy: rawStorage, count: layout.byteCount, deallocator: .custom { ptr, _ in
                ptr.deallocate()
            })
        }

        let colorSpaceName: String?
        let iccProfileData: Data?
        if extractColorSpace {
            let attachedCS = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferCGColorSpaceKey, nil)
            let rawCGCS: CGColorSpace? = attachedCS.flatMap { raw in
                CFGetTypeID(raw) == CGColorSpace.typeID ? unsafeDowncast(raw, to: CGColorSpace.self) : nil
            }
            let cgCS = rawCGCS.map { Self.resolvedOutputRGBColorSpace(for: $0) }
            colorSpaceName = cgCS?.name as String?
            iccProfileData = cgCS?.name == nil ? (cgCS?.copyICCData() as Data?) : nil
        } else {
            colorSpaceName = nil
            iccProfileData = nil
        }

        self.init(
            width: width,
            height: height,
            bytesPerRow: dstBytesPerRow,
            bgraData: data,
            colorSpaceName: colorSpaceName,
            iccProfileData: iccProfileData
        )
    }

    /// Renders `cgImage` into the canonical `32BGRA` layout used at runtime by `SCStream`.
    public init?(cgImage: CGImage) {
        let width = cgImage.width
        let height = cgImage.height
        guard let layout = Self.checkedFrameByteLayout(width: width, height: height) else { return nil }

        let bytesPerRow = layout.bytesPerRow
        var data = Data(count: layout.byteCount)
        let preferredCS = Self.resolvedOutputRGBColorSpace(for: cgImage.colorSpace)
        let fallbackCS = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        var usedCS = preferredCS
        let rendered: Bool = data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress else { return false }
            let context: CGContext?
            if let primary = CGContext(
                data: ptr,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: preferredCS,
                bitmapInfo: Self.canonicalBitmapInfo.rawValue
            ) {
                context = primary
            } else if let secondary = CGContext(
                data: ptr,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: fallbackCS,
                bitmapInfo: Self.canonicalBitmapInfo.rawValue
            ) {
                usedCS = fallbackCS
                context = secondary
            } else {
                context = nil
            }
            guard let context else { return false }
            context.interpolationQuality = .none
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }

        self.init(
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            bgraData: data,
            colorSpaceName: usedCS.name as String?,
            iccProfileData: usedCS.name == nil ? (usedCS.copyICCData() as Data?) : nil
        )
    }

    private init(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        bgraData: Data,
        colorSpaceName: String?,
        iccProfileData: Data?
    ) {
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.bgraData = bgraData
        self.colorSpaceName = colorSpaceName
        self.iccProfileData = iccProfileData

        // Exclude window chrome/overlay scrollbars along edges when wide enough.
        let mLeft = width >= 120 ? min(24, width / 12) : 0
        let mRight = width >= 120 ? min(36, width / 8) : 0
        self.marginLeft = mLeft
        self.marginRight = mRight

        let interiorWidth = max(1, width - mLeft - mRight)
        let sigWidth = min(Self.signatureSampleLimit, interiorWidth)
        self.signatureWidth = sigWidth

        var sampleOffsets = [Int](repeating: 0, count: sigWidth)
        for i in 0..<sigWidth {
            let col = mLeft + (i * interiorWidth) / sigWidth
            sampleOffsets[i] = min(max(col, 0), width - 1) * 4
        }

        var signatures = [UInt8](repeating: 0, count: height * sigWidth)
        var horizEnergies = [Int32](repeating: 0, count: height)
        var combinedContrast = [Int32](repeating: 0, count: height)

        bgraData.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var prevRowFirstOffset = 0
            for y in 0..<height {
                let rowBase = y * bytesPerRow
                let sigBase = y * sigWidth
                var prevLuma = 0
                var hEnergy: Int32 = 0
                var vEnergy: Int32 = 0
                for i in 0..<sigWidth {
                    let px = rowBase + sampleOffsets[i]
                    let b = Int(ptr[px])
                    let g = Int(ptr[px + 1])
                    let r = Int(ptr[px + 2])
                    let luma = (77 * r + 150 * g + 29 * b) >> 8
                    let lumaByte = UInt8(clamping: luma)
                    signatures[sigBase + i] = lumaByte
                    if i > 0 {
                        hEnergy += Int32(abs(luma - prevLuma))
                    }
                    if y > 0 {
                        vEnergy += Int32(abs(luma - Int(signatures[prevRowFirstOffset + i])))
                    }
                    prevLuma = luma
                }
                horizEnergies[y] = hEnergy
                combinedContrast[y] = hEnergy + vEnergy
                prevRowFirstOffset = sigBase
            }
        }

        self.rowSignatures = signatures
        self.rowEnergy = horizEnergies
        self.rowContrast = combinedContrast
    }

    func resolvedColorSpace() -> CGColorSpace {
        if let colorSpaceName, let cs = CGColorSpace(name: colorSpaceName as CFString) {
            return cs
        }
        if let iccProfileData, let cs = CGColorSpace(iccData: iccProfileData as CFData) {
            return cs
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    /// Creates a compact `CGImage` containing only rows `[yStart, yStart + sliceHeight)`.
    public func cropCGImage(yStart: Int, height sliceHeight: Int) -> CGImage? {
        guard sliceHeight > 0, yStart >= 0, yStart <= height, sliceHeight <= height - yStart else { return nil }
        let (byteStart, startOverflow) = yStart.multipliedReportingOverflow(by: bytesPerRow)
        let (byteEnd, endOverflow) = (yStart + sliceHeight).multipliedReportingOverflow(by: bytesPerRow)
        guard !startOverflow, !endOverflow, byteStart >= 0, byteEnd <= bgraData.count else { return nil }
        let sliceData = (byteStart == 0 && byteEnd == bgraData.count)
            ? bgraData
            : bgraData.subdata(in: byteStart..<byteEnd)
        guard let provider = CGDataProvider(data: sliceData as CFData) else { return nil }
        return CGImage(
            width: width,
            height: sliceHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: resolvedColorSpace(),
            bitmapInfo: Self.canonicalBitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

/// Verified downward vertical displacement (`dy > 0`) between two scroll frames.
public struct ScrollMatchResult: Equatable, Sendable {
    public let dy: Int
    public let mad: Double

    public init(dy: Int, mad: Double) {
        self.dy = dy
        self.mad = mad
    }
}

/// Static header/footer thickness detected across two frames.
public struct ScrollStickyBounds: Equatable, Sendable {
    public let stickyTop: Int
    public let stickyBottom: Int
    public let isIdenticalFrame: Bool

    public init(stickyTop: Int, stickyBottom: Int, isIdenticalFrame: Bool) {
        self.stickyTop = stickyTop
        self.stickyBottom = stickyBottom
        self.isIdenticalFrame = isIdenticalFrame
    }
}

/// Static left/right sidebar widths detected across two frames.
public struct ScrollSidebarBounds: Equatable, Sendable {
    public let stickyLeft: Int
    public let stickyRight: Int

    public init(stickyLeft: Int, stickyRight: Int) {
        self.stickyLeft = stickyLeft
        self.stickyRight = stickyRight
    }
}

/// Detailed outcome of attempting to stitch a new scroll frame.
public enum ScrollAppendResult: Equatable, Sendable {
    case stitched
    case unchanged
    case misaligned
    case atHeightLimit
    case dimensionMismatch
}
