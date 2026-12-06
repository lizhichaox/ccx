import CoreGraphics
import Foundation
import Vision

/// Recognized text fragment paired with its Vision normalized bottom-left bounding box (`0...1`).
public struct RecognizedTextBlock: Equatable, Sendable {
    public let text: String
    public let boundingBox: CGRect

    public init(text: String, boundingBox: CGRect) {
        self.text = text
        self.boundingBox = boundingBox
    }
}

/// Recognized barcode payload paired with its Vision normalized bottom-left bounding box (`0...1`).
internal struct RecognizedBarcode: Equatable, Sendable {
    let payload: String
    let boundingBox: CGRect

    init(payload: String, boundingBox: CGRect) {
        self.payload = payload
        self.boundingBox = boundingBox
    }
}

/// Content source produced by `TextRecognizer.recognize(in:)`.
public enum TextRecognitionKind: Equatable, Sendable {
    case text
    case qrCode
}

/// Extracted text or barcode payload returned by on-device Vision recognition.
public struct TextRecognitionResult: Equatable, Sendable {
    public let text: String
    public let kind: TextRecognitionKind

    public init(text: String, kind: TextRecognitionKind) {
        self.text = text
        self.kind = kind
    }
}

/// Performs local macOS Vision OCR and barcode/QR decoding on frozen snips and pinned images.
public enum TextRecognizer {
    /// Reconstructs visual rows, tabular column gaps (`\t`), and paragraph breaks (`\n\n`) from
    /// unordered normalized bottom-left Vision bounding boxes (`0...1`).
    public static func assembleLayout(from blocks: [RecognizedTextBlock]) -> String {
        struct NormalizedBlock {
            let text: String
            let box: CGRect
            var charWidth: CGFloat {
                max(0.002, box.width / CGFloat(max(1, text.count)))
            }
        }

        let cleaned: [NormalizedBlock] = blocks.compactMap { block in
            let trimmed = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let box = block.boundingBox
            guard !box.isNull, !box.isInfinite,
                  box.origin.x.isFinite, box.origin.y.isFinite,
                  box.width.isFinite, box.height.isFinite,
                  box.width > 0, box.height > 0
            else { return nil }
            let standardized = box.standardized
            guard standardized.minX.isFinite,
                  standardized.maxX.isFinite,
                  standardized.minY.isFinite,
                  standardized.maxY.isFinite,
                  standardized.midY.isFinite
            else { return nil }
            return NormalizedBlock(text: trimmed, box: standardized)
        }
        guard !cleaned.isEmpty else { return "" }

        let sortedHeights = cleaned.map(\.box.height).sorted()
        let medianRowHeight = max(0.004, sortedHeights[sortedHeights.count / 2])

        let topToBottom = cleaned.sorted { lhs, rhs in
            if lhs.box.midY != rhs.box.midY {
                return lhs.box.midY > rhs.box.midY
            }
            return lhs.box.minX < rhs.box.minX
        }

        struct VisualRow {
            var items: [NormalizedBlock]
            var minY: CGFloat
            var maxY: CGFloat
            var averageMidY: CGFloat

            mutating func append(_ item: NormalizedBlock) {
                let count = CGFloat(items.count)
                averageMidY = (averageMidY * count + item.box.midY) / (count + 1)
                minY = min(minY, item.box.minY)
                maxY = max(maxY, item.box.maxY)
                items.append(item)
            }
        }

        var rows: [VisualRow] = []
        for item in topToBottom {
            var bestRowIndex: Int?
            var bestDistance = CGFloat.greatestFiniteMagnitude
            for index in rows.indices {
                let row = rows[index]
                let overlap = min(row.maxY, item.box.maxY) - max(row.minY, item.box.minY)
                let minHeight = min(row.maxY - row.minY, item.box.height)
                let overlapRatio = minHeight > 0 ? (overlap / minHeight) : 0
                let midDistance = abs(item.box.midY - row.averageMidY)
                if overlapRatio >= 0.45 || midDistance <= 0.5 * medianRowHeight {
                    if midDistance < bestDistance {
                        bestDistance = midDistance
                        bestRowIndex = index
                    }
                }
            }
            if let bestRowIndex {
                rows[bestRowIndex].append(item)
            } else {
                rows.append(VisualRow(
                    items: [item],
                    minY: item.box.minY,
                    maxY: item.box.maxY,
                    averageMidY: item.box.midY
                ))
            }
        }

        rows.sort { $0.averageMidY > $1.averageMidY }

        var output = ""
        for (rowIndex, row) in rows.enumerated() {
            if rowIndex > 0 {
                let previousRow = rows[rowIndex - 1]
                let verticalGap = previousRow.minY - row.maxY
                output.append(verticalGap > 1.2 * medianRowHeight ? "\n\n" : "\n")
            }

            let leftToRight = row.items.sorted { lhs, rhs in
                if lhs.box.minX != rhs.box.minX {
                    return lhs.box.minX < rhs.box.minX
                }
                return lhs.box.midY > rhs.box.midY
            }

            for (itemIndex, item) in leftToRight.enumerated() {
                if itemIndex > 0 {
                    let prev = leftToRight[itemIndex - 1]
                    let horizontalGap = item.box.minX - prev.box.maxX
                    let estCharW = max(0.002, (prev.charWidth + item.charWidth) * 0.5)
                    if horizontalGap >= 2.5 * estCharW {
                        output.append("\t")
                    } else if horizontalGap < 0.45 * estCharW,
                              isCJKCharacter(prev.text.last),
                              isCJKCharacter(item.text.first)
                    {
                        // Join tightly adjacent CJK text observations without inserting stray ASCII spaces.
                    } else {
                        output.append(" ")
                    }
                }
                output.append(item.text)
            }
        }

        return normalizeRecognizedPunctuation(output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static let barcodePriorityMinArea: CGFloat = 0.12
    private static let barcodePriorityMaxTextCharacters = 60
    private static let barcodePriorityMaxTextLines = 3
    private static let maxBatchedBarcodeDimension = 3_200
    private static let maxBatchedBarcodeAspectRatio = 3

    private static func isCJKCharacter(_ character: Character?) -> Bool {
        guard let scalar = character?.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x4E00...0x9FFF,
             0x3400...0x4DBF,
             0x3000...0x303F,
             0x3040...0x309F,
             0x30A0...0x30FF,
             0xFF00...0xFFEF:
            return true
        default:
            return false
        }
    }

    private static func isCJKLetter(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x4E00...0x9FFF,
                 0x3400...0x4DBF,
                 0x20000...0x2A6DF,
                 0xF900...0xFAFF,
                 0x3040...0x309F,
                 0x30A0...0x30FF,
                 0xAC00...0xD7AF,
                 0x1100...0x11FF:
                return true
            default:
                return false
            }
        }
    }

    private static func isASCIIVisible(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else {
            return false
        }
        return scalar.value >= 0x21 && scalar.value <= 0x7E
    }

    private static let fullWidthToASCIIPunctuation: [Character: Character] = [
        "（": "(",
        "）": ")",
        "［": "[",
        "］": "]",
        "｛": "{",
        "｝": "}",
        "：": ":",
        "，": ",",
        "；": ";",
        "！": "!",
        "？": "?",
    ]

    private static let fullWidthCodeBrackets: Set<Character> = ["（", "）", "［", "］", "｛", "｝"]

    /// Normalizes full-width punctuation erroneously emitted by Vision's CJK-primary neural model
    /// inside ASCII/code lines and non-CJK bracketed spans while preserving genuine CJK prose punctuation.
    internal static func normalizeRecognizedPunctuation(_ text: String) -> String {
        guard !text.isEmpty, text.contains(where: { fullWidthToASCIIPunctuation[$0] != nil }) else {
            return text
        }
        let documentHasCJK = text.contains(where: isCJKLetter)
        return text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { normalizeRecognizedLine(String($0), documentHasCJK: documentHasCJK) }
            .joined(separator: "\n")
    }

    private static func normalizeRecognizedLine(_ line: String, documentHasCJK: Bool) -> String {
        guard !line.isEmpty, line.contains(where: { fullWidthToASCIIPunctuation[$0] != nil }) else {
            return line
        }
        let chars = Array(line)
        let hasCJKLetter = chars.contains(where: isCJKLetter)
        let hasASCII = chars.contains(where: isASCIIVisible)

        // Pure non-CJK lines containing ASCII (code, logs, URLs, English sentences),
        // non-CJK documents, or standalone bracket-only lines (e.g. closing `}` / `]` / `)`):
        // convert all full-width ASCII-equivalent punctuation back to standard ASCII.
        if !hasCJKLetter {
            let isStandaloneCodeBracketLine = chars.contains(where: { fullWidthCodeBrackets.contains($0) })
                && chars.allSatisfy { $0.isWhitespace || fullWidthToASCIIPunctuation[$0] != nil }
            guard hasASCII || !documentHasCJK || isStandaloneCodeBracketLine else { return line }
            return String(chars.map { fullWidthToASCIIPunctuation[$0] ?? $0 })
        }

        guard hasASCII else { return line }

        var output = chars
        var parenStack: [Int] = []
        var bracketStack: [Int] = []
        var braceStack: [Int] = []

        func convertSpanIfNonCJK(openIndex: Int, closeIndex: Int) {
            let inner = chars[(openIndex + 1)..<closeIndex]
            let innerHasCJK = inner.contains(where: isCJKLetter)
            guard !innerHasCJK else { return }
            if let mappedOpen = fullWidthToASCIIPunctuation[chars[openIndex]],
               let mappedClose = fullWidthToASCIIPunctuation[chars[closeIndex]]
            {
                output[openIndex] = mappedOpen
                output[closeIndex] = mappedClose
            }
        }

        for index in chars.indices {
            switch chars[index] {
            case "（": parenStack.append(index)
            case "）":
                if let open = parenStack.popLast() {
                    convertSpanIfNonCJK(openIndex: open, closeIndex: index)
                }
            case "［": bracketStack.append(index)
            case "］":
                if let open = bracketStack.popLast() {
                    convertSpanIfNonCJK(openIndex: open, closeIndex: index)
                }
            case "｛": braceStack.append(index)
            case "｝":
                if let open = braceStack.popLast() {
                    convertSpanIfNonCJK(openIndex: open, closeIndex: index)
                }
            default:
                break
            }
        }

        func nearestNonWhitespace(before index: Int) -> Character? {
            var cursor = index - 1
            while cursor >= 0 {
                if !chars[cursor].isWhitespace { return chars[cursor] }
                cursor -= 1
            }
            return nil
        }

        func nearestNonWhitespace(after index: Int) -> Character? {
            var cursor = index + 1
            while cursor < chars.count {
                if !chars[cursor].isWhitespace { return chars[cursor] }
                cursor += 1
            }
            return nil
        }

        for index in output.indices {
            let ch = output[index]
            switch ch {
            case "［", "］", "｛", "｝":
                let leftIsCJK = nearestNonWhitespace(before: index).map(isCJKLetter) ?? false
                let rightIsCJK = nearestNonWhitespace(after: index).map(isCJKLetter) ?? false
                if !(leftIsCJK && rightIsCJK), let mapped = fullWidthToASCIIPunctuation[ch] {
                    output[index] = mapped
                }
            case "：", "，", "；":
                let leftIsASCII = nearestNonWhitespace(before: index).map(isASCIIVisible) ?? false
                let rightIsASCII = nearestNonWhitespace(after: index).map(isASCIIVisible) ?? false
                if leftIsASCII && rightIsASCII, let mapped = fullWidthToASCIIPunctuation[ch] {
                    output[index] = mapped
                }
            default:
                break
            }
        }

        return String(output)
    }

    internal static func shouldBatchBarcodeDetection(pixelWidth: Int, pixelHeight: Int) -> Bool {
        guard pixelWidth > 0, pixelHeight > 0 else { return false }
        let longest = max(pixelWidth, pixelHeight)
        let shortest = min(pixelWidth, pixelHeight)
        guard longest <= maxBatchedBarcodeDimension else { return false }
        let (maxAllowedLongest, overflow) = shortest.multipliedReportingOverflow(by: maxBatchedBarcodeAspectRatio)
        return overflow || longest <= maxAllowedLongest
    }

    internal static func shouldConsiderBarcodeOverText(_ assembledText: String) -> Bool {
        let trimmed = assembledText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        guard trimmed.count <= barcodePriorityMaxTextCharacters else { return false }
        let lineCount = trimmed.split(whereSeparator: \.isNewline).count
        return lineCount <= barcodePriorityMaxTextLines
    }

    /// Resolves OCR text and barcode observations into a single recognition result.
    ///
    /// Returns `.qrCode` when no text is present and barcodes exist, or when both exist
    /// and a prominent barcode (area >= 12% of the image) is paired with only a short caption
    /// (<= 60 characters and <= 3 lines); otherwise returns `.text`.
    internal static func resolveResult(
        assembledText: String,
        barcodes: [RecognizedBarcode]
    ) -> TextRecognitionResult {
        let trimmedText = assembledText.trimmingCharacters(in: .whitespacesAndNewlines)
        var payloads: [String] = []
        var largestBarcodeArea: CGFloat = 0

        for barcode in barcodes {
            let payload = barcode.payload.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !payload.isEmpty else { continue }
            if !payloads.contains(payload) {
                payloads.append(payload)
            }
            let box = barcode.boundingBox
            if !box.isNull, !box.isInfinite,
               box.origin.x.isFinite, box.origin.y.isFinite,
               box.width.isFinite, box.height.isFinite
            {
                let standardized = box.standardized
                if standardized.width > 0, standardized.height > 0 {
                    let clampedWidth = min(max(standardized.width, 0), 1)
                    let clampedHeight = min(max(standardized.height, 0), 1)
                    largestBarcodeArea = max(largestBarcodeArea, clampedWidth * clampedHeight)
                }
            }
        }

        if trimmedText.isEmpty {
            if !payloads.isEmpty {
                return TextRecognitionResult(text: payloads.joined(separator: "\n"), kind: .qrCode)
            }
            return TextRecognitionResult(text: "", kind: .text)
        }

        if !payloads.isEmpty,
           largestBarcodeArea >= barcodePriorityMinArea,
           shouldConsiderBarcodeOverText(trimmedText)
        {
            return TextRecognitionResult(text: payloads.joined(separator: "\n"), kind: .qrCode)
        }

        return TextRecognitionResult(text: trimmedText, kind: .text)
    }

    /// Extracts multi-line text using Apple Vision's accurate recognizer across
    /// Simplified/Traditional Chinese and English without leaving the device, also detecting
    /// QR/2D barcodes when no text is present or when a prominent QR card has a short caption.
    public static func recognize(in image: CGImage) async throws -> TextRecognitionResult {
        try Task.checkCancellation()
        guard image.width > 0, image.height > 0 else {
            return TextRecognitionResult(text: "", kind: .text)
        }

        let cancelBox = CancelableVisionRequestBox()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try autoreleasepool {
                    try cancelBox.checkCancellation()

                    let textRequest = makeAccurateTextRequest()

                    let batchBarcode = shouldBatchBarcodeDetection(
                        pixelWidth: image.width,
                        pixelHeight: image.height
                    )
                    let handler = VNImageRequestHandler(cgImage: image, options: [:])
                    defer { cancelBox.clear() }

                    var barcodes: [RecognizedBarcode] = []
                    if batchBarcode {
                        let barcodeRequest = makeBarcodeRequest()
                        guard cancelBox.install([textRequest, barcodeRequest]) else {
                            throw CancellationError()
                        }
                        do {
                            try handler.perform([textRequest, barcodeRequest])
                            try cancelBox.checkCancellation()
                            barcodes = extractBarcodes(from: barcodeRequest)
                        } catch {
                            try cancelBox.checkCancellation()
                            // Retry text-only so a barcode detector error never fails text OCR.
                            let fallbackTextRequest = makeAccurateTextRequest()
                            guard cancelBox.install([fallbackTextRequest]) else {
                                throw CancellationError()
                            }
                            try handler.perform([fallbackTextRequest])
                            try cancelBox.checkCancellation()
                            let fallbackAssembled = assembleLayout(from: extractTextBlocks(from: fallbackTextRequest))
                            return resolveResult(assembledText: fallbackAssembled, barcodes: [])
                        }

                        let assembled = assembleLayout(from: extractTextBlocks(from: textRequest))
                        return resolveResult(assembledText: assembled, barcodes: barcodes)
                    }

                    guard cancelBox.install([textRequest]) else {
                        throw CancellationError()
                    }
                    try handler.perform([textRequest])
                    try cancelBox.checkCancellation()

                    let assembled = assembleLayout(from: extractTextBlocks(from: textRequest))

                    if assembled.isEmpty || shouldConsiderBarcodeOverText(assembled) {
                        let barcodeRequest = makeBarcodeRequest()
                        guard cancelBox.install([barcodeRequest]) else {
                            throw CancellationError()
                        }

                        do {
                            try handler.perform([barcodeRequest])
                        } catch {
                            try cancelBox.checkCancellation()
                            if assembled.isEmpty {
                                throw error
                            }
                        }
                        try cancelBox.checkCancellation()
                        barcodes = extractBarcodes(from: barcodeRequest)
                    }

                    return resolveResult(assembledText: assembled, barcodes: barcodes)
                }
            }.value
        } onCancel: {
            cancelBox.cancel()
        }
    }

    private static func makeAccurateTextRequest() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        // Keep language auto-detection disabled: Vision Rev 3 with `zh-Hans` first already
        // uses the unified CJK+Latin neural model (~300–400ms cold), whereas enabling
        // `automaticallyDetectsLanguage` additionally loads the separate Latin/language-ID
        // models (+2.8s+ cold-start stall on Apple Silicon).
        request.automaticallyDetectsLanguage = false
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        return request
    }

    private static func makeBarcodeRequest() -> VNDetectBarcodesRequest {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr, .aztec, .dataMatrix, .pdf417]
        return request
    }

    private static func extractTextBlocks(from request: VNRecognizeTextRequest) -> [RecognizedTextBlock] {
        (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            return RecognizedTextBlock(text: text, boundingBox: observation.boundingBox)
        }
    }

    private static func extractBarcodes(from request: VNDetectBarcodesRequest) -> [RecognizedBarcode] {
        (request.results ?? []).compactMap { observation in
            guard let payload = observation.payloadStringValue else { return nil }
            return RecognizedBarcode(payload: payload, boundingBox: observation.boundingBox)
        }
    }

    /// Backwards-compatible convenience returning the recognized text or barcode string.
    public static func recognizeText(in image: CGImage) async throws -> String {
        try await recognize(in: image).text
    }
}

private final class CancelableVisionRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [VNRequest] = []
    private var isCancelled = false

    func install(_ requests: [VNRequest]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isCancelled {
            return false
        }
        self.requests = requests
        return true
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let activeRequests = requests
        lock.unlock()
        for request in activeRequests {
            request.cancel()
        }
    }

    func clear() {
        lock.lock()
        requests = []
        lock.unlock()
    }

    func checkCancellation() throws {
        lock.lock()
        let cancelled = isCancelled
        lock.unlock()
        if cancelled {
            throw CancellationError()
        }
    }
}
