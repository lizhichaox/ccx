import CoreGraphics
import CCXCore

/// A frozen, full-resolution image of a single display taken at the start of a snip session.
public struct DisplaySnapshot: Sendable {
    /// The Quartz display identifier (matches `NSScreen.deviceDescription["NSScreenNumber"]`).
    public let displayID: CGDirectDisplayID
    /// The display frame in AppKit global coordinates (points, bottom-left origin).
    public let screenFrame: CGRect
    /// The backing scale factor of the display (pixels per point).
    public let backingScaleFactor: CGFloat
    /// The captured display image in backing pixels.
    public let image: CGImage

    public init(displayID: CGDirectDisplayID, screenFrame: CGRect, backingScaleFactor: CGFloat, image: CGImage) {
        self.displayID = displayID
        self.screenFrame = screenFrame
        self.backingScaleFactor = backingScaleFactor
        self.image = image
    }
}

/// The cropped result of a completed snip selection.
public struct SnipResult: Sendable {
    /// The cropped image in backing pixels.
    public let image: CGImage
    /// Pixels per point of `image` (e.g. `2.0` on Retina displays).
    public let scale: CGFloat
    /// The selected rectangle in AppKit global coordinates (points).
    public let screenRect: CGRect

    public init(image: CGImage, scale: CGFloat, screenRect: CGRect) {
        self.image = image
        self.scale = scale
        self.screenRect = screenRect
    }
}

/// Selection workflow mode for a snip overlay session.
public enum SnipSelectionMode: Equatable, Sendable {
    case snip
    case ocr
    case record
}

/// Region selected via the overlay overlay to begin a screen recording session.
public struct RecordRegionRequest: Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    public let displayFrame: CGRect
    public let localRect: CGRect
    public let screenRect: CGRect
    public let scale: CGFloat

    public init(
        displayID: CGDirectDisplayID,
        displayFrame: CGRect,
        localRect: CGRect,
        screenRect: CGRect,
        scale: CGFloat
    ) {
        self.displayID = displayID
        self.displayFrame = displayFrame
        self.localRect = localRect
        self.screenRect = screenRect
        self.scale = scale
    }
}

/// Region selected via the snip overlay to recapture after a delayed countdown.
public struct DelayedSnipRegionRequest: Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    public let localRect: CGRect
    public let duration: DelayedSnipDuration

    public init(
        displayID: CGDirectDisplayID,
        localRect: CGRect,
        duration: DelayedSnipDuration
    ) {
        self.displayID = displayID
        self.localRect = localRect
        self.duration = duration
    }
}

/// The final outcome of a snip session.
public enum SnipOutcome: Sendable {
    case pin(SnipResult)
    case copy(SnipResult)
    case save(SnipResult)
    case quickSave(SnipResult)
    case ocr(SnipResult)
    case record(RecordRegionRequest)
    case delayedSnip(DelayedSnipRegionRequest)
    case copiedColor(CCXColorSample, ColorFormat)
    case permissionDenied
    case failed(String)
    case cancelled
}
