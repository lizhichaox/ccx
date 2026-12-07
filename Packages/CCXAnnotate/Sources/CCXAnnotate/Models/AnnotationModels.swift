import AppKit
import CCXCore
import CoreGraphics
import Foundation

/// Interactive annotation modes available inside the snip canvas.
public enum AnnotationTool: String, CaseIterable, Sendable {
    case select
    case rectangle
    case ellipse
    case arrow
    case pen
    case highlighter
    case mosaic
    case text
    case counter

    /// Drawing tools exposed directly in the floating annotation toolbar (keyboard 1-8).
    public static let drawingTools: [AnnotationTool] = [
        .rectangle, .ellipse, .arrow, .pen, .highlighter, .mosaic, .text, .counter,
    ]

    public var isDrawingTool: Bool { self != .select }
    public var showsStyleBar: Bool { isDrawingTool }
    public var usesColor: Bool { self != .select && self != .mosaic }
    public var usesMosaicMode: Bool { self == .mosaic }

    public var symbolName: String {
        switch self {
        case .select: "cursorarrow"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .arrow: "arrow.up.right"
        case .pen: "scribble"
        case .highlighter: "highlighter"
        case .mosaic: "checkerboard.rectangle"
        case .text: "t.square"
        case .counter: "number.circle"
        }
    }

    /// Returns the crisp template icon rendered in the floating annotation toolbar.
    ///
    /// `.pen`, `.highlighter`, and `.text` use custom locale-independent vector glyphs:
    /// - `.pen` renders an open freehand S-wave (matching the draw-output grammar of
    ///   `rectangle`, `circle`, and `arrow.up.right` with zero diagonal stick).
    /// - `.highlighter` renders a broad chisel nib over a thick 4.2pt translucent swath,
    ///   giving an unmistakably different silhouette from `.pen` at 14pt toolbar size.
    /// - `.text` renders `T` + an I-beam insertion cursor rather than Apple's `"textformat"`
    ///   / `"text.cursor"` SF Symbols, which localize into Chinese characters under `zh-Hans`.
    public func toolbarIconImage(accessibilityDescription: String? = nil) -> NSImage {
        switch self {
        case .pen:
            return Self.makeFreehandPenIcon(accessibilityDescription: accessibilityDescription)
        case .highlighter:
            return Self.makeHighlighterIcon(accessibilityDescription: accessibilityDescription)
        case .text:
            return Self.makeTextInputIcon(accessibilityDescription: accessibilityDescription)
        default:
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            let raw = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityDescription)
            let configured = raw?.withSymbolConfiguration(config) ?? raw ?? NSImage()
            configured.isTemplate = true
            return configured
        }
    }

    private static func makeFreehandPenIcon(accessibilityDescription: String?) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 16), flipped: false) { _ in
            NSColor.black.setStroke()

            // Smooth horizontal-flowing S-wave matching the ~1.5pt optical weight of neighbor shapes.
            let wave = NSBezierPath()
            wave.lineWidth = 1.6
            wave.lineCapStyle = .round
            wave.lineJoinStyle = .round
            wave.move(to: NSPoint(x: 1.9, y: 6.0))
            wave.curve(
                to: NSPoint(x: 9.0, y: 8.0),
                controlPoint1: NSPoint(x: 3.8, y: 12.5),
                controlPoint2: NSPoint(x: 6.8, y: 12.1)
            )
            wave.curve(
                to: NSPoint(x: 16.1, y: 10.0),
                controlPoint1: NSPoint(x: 11.2, y: 3.9),
                controlPoint2: NSPoint(x: 14.2, y: 3.5)
            )
            wave.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    private static func makeHighlighterIcon(accessibilityDescription: String?) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 16), flipped: false) { _ in
            // 1. Thick 4.2pt translucent chisel-cut highlight swath spanning the bottom.
            let swath = NSBezierPath()
            swath.move(to: NSPoint(x: 1.5, y: 1.8))
            swath.line(to: NSPoint(x: 14.7, y: 1.8))
            swath.line(to: NSPoint(x: 16.5, y: 6.0))
            swath.line(to: NSPoint(x: 3.3, y: 6.0))
            swath.close()
            NSColor.black.withAlphaComponent(0.46).setFill()
            swath.fill()

            swath.lineWidth = 0.85
            swath.lineJoinStyle = .round
            NSColor.black.withAlphaComponent(0.32).setStroke()
            swath.stroke()

            // 2. Broad 38°-tilted chisel marker barrel with perpendicular collar seam touching y = 6.0.
            let collarL = NSPoint(x: 8.65, y: 10.35)
            let collarR = NSPoint(x: 11.80, y: 7.89)
            let dx: CGFloat = 0.616 * 4.5
            let dy: CGFloat = 0.788 * 4.5
            let topL = NSPoint(x: collarL.x + dx, y: collarL.y + dy)
            let topR = NSPoint(x: collarR.x + dx, y: collarR.y + dy)

            let barrel = NSBezierPath()
            barrel.move(to: collarL)
            barrel.line(to: topL)
            barrel.line(to: topR)
            barrel.line(to: collarR)
            barrel.close()
            barrel.lineWidth = 1.35
            barrel.lineJoinStyle = .round
            NSColor.black.setStroke()
            barrel.stroke()

            // Solid broad 3.4pt flat chisel nib wedge resting squarely on the swath top edge.
            let nib = NSBezierPath()
            nib.move(to: collarL)
            nib.line(to: collarR)
            nib.line(to: NSPoint(x: 10.65, y: 6.0))
            nib.line(to: NSPoint(x: 7.25, y: 6.0))
            nib.close()
            NSColor.black.setFill()
            nib.fill()

            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    private static func makeTextInputIcon(accessibilityDescription: String?) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 16), flipped: false) { _ in
            NSColor.black.setStroke()

            // Typographic "T" on the left (x: 2.25...10.25, y: 3.25...12.5).
            let letter = NSBezierPath()
            letter.lineWidth = 1.45
            letter.lineCapStyle = .round
            letter.lineJoinStyle = .round
            letter.move(to: NSPoint(x: 2.25, y: 11.35))
            letter.line(to: NSPoint(x: 2.25, y: 12.5))
            letter.line(to: NSPoint(x: 10.25, y: 12.5))
            letter.line(to: NSPoint(x: 10.25, y: 11.35))
            letter.move(to: NSPoint(x: 6.25, y: 12.5))
            letter.line(to: NSPoint(x: 6.25, y: 3.25))
            letter.move(to: NSPoint(x: 4.5, y: 3.25))
            letter.line(to: NSPoint(x: 8.0, y: 3.25))
            letter.stroke()

            // Vertical I-beam text-insertion cursor on the right (x: 14.25, y: 2.0...14.0).
            let cursor = NSBezierPath()
            cursor.lineWidth = 1.25
            cursor.lineCapStyle = .round
            cursor.lineJoinStyle = .round
            cursor.move(to: NSPoint(x: 14.25, y: 2.0))
            cursor.line(to: NSPoint(x: 14.25, y: 14.0))
            cursor.move(to: NSPoint(x: 12.5, y: 14.0))
            cursor.line(to: NSPoint(x: 16.0, y: 14.0))
            cursor.move(to: NSPoint(x: 12.5, y: 2.0))
            cursor.line(to: NSPoint(x: 16.0, y: 2.0))
            cursor.stroke()

            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    public var displayName: String {
        switch self {
        case .select: CCXL10n.text("Select / Move", zh: "选择 / 移动")
        case .rectangle: CCXL10n.text("Rectangle", zh: "矩形")
        case .ellipse: CCXL10n.text("Ellipse", zh: "椭圆")
        case .arrow: CCXL10n.text("Arrow", zh: "箭头")
        case .pen: CCXL10n.text("Freehand Pen", zh: "画笔")
        case .highlighter: CCXL10n.text("Highlighter", zh: "荧光笔")
        case .mosaic: CCXL10n.text("Mosaic / Blur", zh: "马赛克 / 模糊")
        case .text: CCXL10n.text("Text", zh: "文字")
        case .counter: CCXL10n.text("Step Counter", zh: "序号")
        }
    }

    public var shortcutHint: String? {
        switch self {
        case .select: "V"
        case .rectangle: "1"
        case .ellipse: "2"
        case .arrow: "3"
        case .pen: "4"
        case .highlighter: "5"
        case .mosaic: "6"
        case .text: "7"
        case .counter: "8"
        }
    }

    /// Concise single-line localized tooltip combining tool name, shortcut key, and modifier hint.
    public var toolbarTooltip: String {
        switch self {
        case .select:
            return CCXL10n.text("Select / Move (V)", zh: "选择 / 移动 (V)")
        case .rectangle:
            return CCXL10n.text("Rectangle (1) · ⇧ Square", zh: "矩形 (1) · ⇧ 正方形")
        case .ellipse:
            return CCXL10n.text("Ellipse (2) · ⇧ Circle", zh: "椭圆 (2) · ⇧ 正圆")
        case .arrow:
            return CCXL10n.text("Arrow (3) · ⇧ 15° Snap", zh: "箭头 (3) · ⇧ 15° 对齐")
        case .pen:
            return CCXL10n.text("Freehand Pen (4)", zh: "画笔 (4)")
        case .highlighter:
            return CCXL10n.text("Highlighter (5)", zh: "荧光笔 (5)")
        case .mosaic:
            return CCXL10n.text("Mosaic / Blur (6) · ⇧ Square", zh: "马赛克 / 模糊 (6) · ⇧ 正方形")
        case .text:
            return CCXL10n.text("Text (7) · ⇧↩ New Line", zh: "文字 (7) · ⇧↩ 换行")
        case .counter:
            return CCXL10n.text("Step Counter (8)", zh: "序号 (8)")
        }
    }

    public static func forNumberKey(_ character: String) -> AnnotationTool? {
        switch character {
        case "1": .rectangle
        case "2": .ellipse
        case "3": .arrow
        case "4": .pen
        case "5": .highlighter
        case "6": .mosaic
        case "7": .text
        case "8": .counter
        default: nil
        }
    }

    public func formattedSizeHUDLabel(for size: StrokeSize, mosaicMode: MosaicMode) -> String {
        switch self {
        case .select, .rectangle, .ellipse, .arrow, .pen:
            return "\(size.formattedLineWidth) pt"
        case .highlighter:
            let halves = Int((size.highlighterWidth * 2).rounded())
            let widthText = halves.isMultiple(of: 2) ? "\(halves / 2)" : "\(halves / 2).5"
            return "\(widthText) pt"
        case .text:
            return "\(Int(size.fontSize.rounded())) pt"
        case .counter:
            return "\(Int(size.counterDiameter.rounded())) px"
        case .mosaic:
            switch mosaicMode {
            case .pixelate:
                let block = Int(size.mosaicBlockSize.rounded())
                return CCXL10n.text("Mosaic \(block)", zh: "马赛克 \(block)")
            case .blur:
                let radius = Int(size.blurRadius.rounded())
                return CCXL10n.text("Blur \(radius)", zh: "模糊 \(radius)")
            }
        }
    }
}

/// Curated annotation palette designed to stay crisp over light and dark UI captures.
public struct AnnotationColor: Equatable, Hashable, Sendable {
    public let r: CGFloat
    public let g: CGFloat
    public let b: CGFloat
    public let hex: String

    public init(r: CGFloat, g: CGFloat, b: CGFloat, hex: String) {
        self.r = r.isFinite ? min(max(r, 0), 1) : 0
        self.g = g.isFinite ? min(max(g, 0), 1) : 0
        self.b = b.isFinite ? min(max(b, 0), 1) : 0
        self.hex = hex
    }

    public static let red = AnnotationColor(r: 1.00, g: 0.231, b: 0.188, hex: "#FF3B30")
    public static let orange = AnnotationColor(r: 1.00, g: 0.584, b: 0.000, hex: "#FF9500")
    public static let yellow = AnnotationColor(r: 1.00, g: 0.800, b: 0.000, hex: "#FFCC00")
    public static let green = AnnotationColor(r: 0.204, g: 0.780, b: 0.349, hex: "#34C759")
    public static let blue = AnnotationColor(r: 0.000, g: 0.478, b: 1.000, hex: "#007AFF")
    public static let white = AnnotationColor(r: 1.00, g: 1.000, b: 1.000, hex: "#FFFFFF")
    public static let charcoal = AnnotationColor(r: 0.110, g: 0.110, b: 0.118, hex: "#1C1C1E")

    public static let palette: [AnnotationColor] = [
        .red, .orange, .yellow, .green, .blue, .white, .charcoal,
    ]

    /// Localized human-readable name for curated palette colors, falling back to `hex`.
    public var displayName: String {
        switch self {
        case .red: CCXL10n.text("Red", zh: "红色")
        case .orange: CCXL10n.text("Orange", zh: "橙色")
        case .yellow: CCXL10n.text("Yellow", zh: "黄色")
        case .green: CCXL10n.text("Green", zh: "绿色")
        case .blue: CCXL10n.text("Blue", zh: "蓝色")
        case .white: CCXL10n.text("White", zh: "白色")
        case .charcoal: CCXL10n.text("Charcoal", zh: "炭黑")
        default: hex
        }
    }

    public var cgColor: CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    public var nsColor: NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    /// Relative luminance for picking contrasting badge label text on bright fills.
    public var isLightColor: Bool {
        (0.299 * r + 0.587 * g + 0.114 * b) > 0.72
    }
}

/// Continuous annotation thickness control ranging smoothly from minimum (`0`) to maximum (`1`),
/// with `.small`, `.medium`, and `.large` reference anchors.
public struct StrokeSize: Equatable, Hashable, Sendable {
    public static let minLineWidth: CGFloat = 1.5
    public static let maxLineWidth: CGFloat = 12.0
    private static let lineWidthExponent: CGFloat = 1.6

    private let permille: Int

    public var progress: CGFloat { CGFloat(permille) / 1000 }

    public static let minimum = StrokeSize(progress: 0)
    public static let maximum = StrokeSize(progress: 1)
    public static let small = StrokeSize(progress: 0.23)
    public static let medium = StrokeSize(progress: 0.41)
    public static let large = StrokeSize(progress: 0.63)
    public static let presets: [StrokeSize] = [.small, .medium, .large]

    public init(progress: CGFloat) {
        let safe = progress.isFinite ? progress : 0.41
        let clamped = min(max(safe, 0), 1)
        self.permille = Int((clamped * 1000).rounded())
    }

    public init(lineWidth: CGFloat) {
        let safe = lineWidth.isFinite ? lineWidth : 4.0
        let clamped = min(max(safe, Self.minLineWidth), Self.maxLineWidth)
        let normalized = (clamped - Self.minLineWidth) / (Self.maxLineWidth - Self.minLineWidth)
        self.init(progress: pow(normalized, 1 / Self.lineWidthExponent))
    }

    public func adjusted(byProgressDelta delta: CGFloat) -> StrokeSize {
        guard delta.isFinite else { return self }
        return StrokeSize(progress: progress + delta)
    }

    public var lineWidth: CGFloat {
        let raw = Self.minLineWidth + (Self.maxLineWidth - Self.minLineWidth) * pow(progress, Self.lineWidthExponent)
        return (raw * 10).rounded() / 10
    }

    public var formattedLineWidth: String {
        let tenths = Int((lineWidth * 10).rounded())
        if tenths.isMultiple(of: 10) {
            return "\(tenths / 10)"
        }
        return "\(tenths / 10).\(tenths % 10)"
    }

    public var highlighterWidth: CGFloat {
        ((8 + 38 * pow(progress, 1.15)) * 2).rounded() / 2
    }

    public var fontSize: CGFloat {
        (11 + 35 * pow(progress, 1.35)).rounded()
    }

    public var mosaicBlockSize: CGFloat {
        CGFloat(max(4, min(24, Int(((4 + 20 * pow(progress, 1.3)) / 2).rounded()) * 2)))
    }

    public var blurRadius: CGFloat {
        CGFloat(max(6, min(32, Int(((6 + 26 * pow(progress, 1.15)) / 2).rounded()) * 2)))
    }

    public var mosaicRadius: CGFloat { mosaicBlockSize }

    public var counterDiameter: CGFloat {
        (18 + 34 * pow(progress, 1.15)).rounded()
    }
}

/// Visual filter modes supported by the privacy redaction tool.
public enum MosaicMode: String, CaseIterable, Sendable {
    case pixelate
    case blur

    public var label: String {
        switch self {
        case .pixelate: CCXL10n.text("Mosaic", zh: "马赛克")
        case .blur: CCXL10n.text("Blur", zh: "模糊")
        }
    }

    public var tooltip: String {
        switch self {
        case .pixelate: CCXL10n.text("Pixelate redaction", zh: "马赛克打码")
        case .blur: CCXL10n.text("Gaussian blur redaction", zh: "高斯模糊打码")
        }
    }
}

/// Visual attributes applied to an annotation item.
public struct AnnotationStyle: Equatable, Sendable {
    public var color: AnnotationColor
    public var size: StrokeSize
    public var mosaicMode: MosaicMode

    public init(
        color: AnnotationColor = .red,
        size: StrokeSize = .medium,
        mosaicMode: MosaicMode = .pixelate
    ) {
        self.color = color
        self.size = size
        self.mosaicMode = mosaicMode
    }
}

/// Interactive resize/endpoint handles on a selected annotation.
public enum AnnotationHandle: Equatable, Hashable, Sendable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    case start, end
}

/// Geometric representation of one annotation in view-local AppKit coordinates (bottom-left origin).
public enum AnnotationKind: Equatable, Sendable {
    case rectangle(CGRect)
    case ellipse(CGRect)
    case arrow(start: CGPoint, end: CGPoint)
    case pen([CGPoint])
    case highlighter([CGPoint])
    case mosaic(CGRect, MosaicMode)
    /// `origin` is the top-left corner of the text block in AppKit coordinates so extra lines grow downward.
    case text(origin: CGPoint, content: String)
    case counter(center: CGPoint, number: Int)

    public var tool: AnnotationTool {
        switch self {
        case .rectangle: .rectangle
        case .ellipse: .ellipse
        case .arrow: .arrow
        case .pen: .pen
        case .highlighter: .highlighter
        case .mosaic: .mosaic
        case .text: .text
        case .counter: .counter
        }
    }
}

/// A single non-destructive annotation item stored in `AnnotationDocument`.
public struct AnnotationItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    private var _kind: AnnotationKind
    /// Cached finite bounding box for `.pen` and `.highlighter` polylines (`nil` for non-polyline
    /// kinds or polylines without finite points), kept in sync across mutations for O(1) `boundingBox`.
    internal private(set) var cachedPolylineBounds: CGRect?
    public var style: AnnotationStyle
    /// Optional word-wrap width (in AppKit points) captured from the live inline text editor so
    /// committed rendering and hit-testing wrap identically to editing instead of expanding to 640pt.
    public var textMaxWidth: CGFloat?

    public var kind: AnnotationKind {
        get { _kind }
        set {
            _kind = newValue
            cachedPolylineBounds = Self.computePolylineBounds(for: newValue)
        }
    }

    public init(
        id: UUID = UUID(),
        kind: AnnotationKind,
        style: AnnotationStyle,
        textMaxWidth: CGFloat? = nil
    ) {
        self.id = id
        self._kind = kind
        self.cachedPolylineBounds = Self.computePolylineBounds(for: kind)
        self.style = style
        self.textMaxWidth = textMaxWidth
    }

    public static func == (lhs: AnnotationItem, rhs: AnnotationItem) -> Bool {
        lhs.id == rhs.id
            && lhs._kind == rhs._kind
            && lhs.style == rhs.style
            && lhs.textMaxWidth == rhs.textMaxWidth
    }

    internal mutating func setKind(_ newKind: AnnotationKind, precomputedPolylineBounds: CGRect?) {
        _kind = newKind
        cachedPolylineBounds = precomputedPolylineBounds
    }

    /// Appends `point` in-place to a `.pen` or `.highlighter` item while preserving unique CoW
    /// array ownership and updating `cachedPolylineBounds` in O(1).
    internal mutating func appendFreehandPointInPlace(
        _ point: CGPoint,
        minDistance: CGFloat
    ) -> (appended: Bool, prevPrev: CGPoint?, prevTail: CGPoint?, strokeWidth: CGFloat)? {
        switch _kind {
        case var .pen(points):
            let prevBounds = cachedPolylineBounds
            let wasEmpty = points.isEmpty
            _kind = .pen([])
            let prevTail = points.last
            let prevPrev = points.count >= 2 ? points[points.count - 2] : prevTail
            let appended = Self.appendPointInPlace(point, to: &points, minDistance: minDistance)
            let nextBounds: CGRect?
            if !appended {
                nextBounds = prevBounds
            } else if wasEmpty {
                nextBounds = CGRect(origin: point, size: .zero)
            } else if let prevBounds {
                nextBounds = Self.expandedPolylineBounds(prevBounds, with: point)
            } else {
                nextBounds = Self.computePolylineBounds(for: .pen(points))
            }
            _kind = .pen(points)
            cachedPolylineBounds = nextBounds
            return (appended, prevPrev, prevTail, style.size.lineWidth)

        case var .highlighter(points):
            let prevBounds = cachedPolylineBounds
            let wasEmpty = points.isEmpty
            _kind = .highlighter([])
            let prevTail = points.last
            let prevPrev = points.count >= 2 ? points[points.count - 2] : prevTail
            let appended = Self.appendPointInPlace(point, to: &points, minDistance: minDistance)
            let nextBounds: CGRect?
            if !appended {
                nextBounds = prevBounds
            } else if wasEmpty {
                nextBounds = CGRect(origin: point, size: .zero)
            } else if let prevBounds {
                nextBounds = Self.expandedPolylineBounds(prevBounds, with: point)
            } else {
                nextBounds = Self.computePolylineBounds(for: .highlighter(points))
            }
            _kind = .highlighter(points)
            cachedPolylineBounds = nextBounds
            return (appended, prevPrev, prevTail, style.size.highlighterWidth)

        case .rectangle, .ellipse, .arrow, .mosaic, .text, .counter:
            return nil
        }
    }
}
