import AppKit
import CCXCore
import SwiftUI

/// Lazily loaded view model for the in-app Release Notes window.
/// Releases parsed entries when the window closes to preserve zero idle memory overhead.
@MainActor
final class ReleaseNotesViewModel: ObservableObject {
    static let defaultExpandedCount = 3

    @Published private(set) var entries: [ReleaseNoteEntry] = []
    @Published private(set) var expandedVersions: Set<String> = []
    @Published private(set) var languageRevision: UInt64 = 0
    let currentVersion: String

    func bumpLanguageRevision() {
        languageRevision &+= 1
    }

    init(currentVersion: String = AppVersion.marketingVersion) {
        self.currentVersion = currentVersion
    }

    var recentEntries: ArraySlice<ReleaseNoteEntry> {
        entries.prefix(Self.defaultExpandedCount)
    }

    var earlierEntries: ArraySlice<ReleaseNoteEntry> {
        entries.dropFirst(Self.defaultExpandedCount)
    }

    func load(from bundle: Bundle = .main) {
        let catalog = ReleaseNotesCatalog.load(from: bundle)
        entries = catalog.entries
        expandedVersions = Set(catalog.entries.prefix(Self.defaultExpandedCount).map(\.version))
    }

    func unload() {
        entries = []
        expandedVersions = []
    }

    func isExpanded(_ version: String) -> Bool {
        expandedVersions.contains(version)
    }

    func toggleExpanded(_ version: String) {
        if expandedVersions.contains(version) {
            expandedVersions.remove(version)
        } else {
            expandedVersions.insert(version)
        }
    }
}

/// Hosts the dedicated bilingual Release Notes reading window (`DismissibleWindow`)
/// matching the visual family of Settings and Setup Guide.
@MainActor
final class ReleaseNotesWindowController: NSObject, NSWindowDelegate {
    static let windowSize = NSSize(width: 464, height: 480)
    static let minWindowSize = NSSize(width: 464, height: 360)
    static let maxWindowSize = NSSize(width: 560, height: 860)

    private let model = ReleaseNotesViewModel()
    private let updateManager: AppUpdateManager
    private let onCopyVersion: (String) -> Void
    private var window: NSWindow?

    var onWindowVisibilityChanged: ((Bool) -> Void)?
    private(set) var isWindowVisible = false

    init(
        updateManager: AppUpdateManager,
        onCopyVersion: @escaping (String) -> Void = { _ in }
    ) {
        self.updateManager = updateManager
        self.onCopyVersion = onCopyVersion
        super.init()
    }

    func show(anchoredToWindowFrame parentFrame: NSRect? = nil) {
        if model.entries.isEmpty {
            model.load()
        }

        let window = self.window ?? makeWindow()
        self.window = window

        let targetScreen = parentFrame.flatMap { WindowScreenLocator.screen(for: $0) }
            ?? WindowScreenLocator.activeCursorScreen()
        let currentScreen = window.screen ?? WindowScreenLocator.screen(for: window.frame)
        let isOnDifferentScreen = targetScreen != nil
            && !WindowScreenLocator.isSameScreen(currentScreen, targetScreen)

        if !window.isVisible || isOnDifferentScreen {
            fitInitialHeightIfNeeded(for: window, on: targetScreen)
            position(window: window, parentFrame: parentFrame, targetScreen: targetScreen)
        }

        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(nil)

        if !isWindowVisible {
            isWindowVisible = true
            onWindowVisibilityChanged?(true)
        }
    }

    func handleLanguageChanged() {
        model.bumpLanguageRevision()
        window?.title = ReleaseNotesCopy.windowTitle
    }

    private func makeWindow() -> NSWindow {
        let view = ReleaseNotesView(
            model: model,
            updateManager: updateManager,
            onCopyVersion: onCopyVersion,
            onClose: { [weak self] in
                self?.window?.close()
            }
        )
        let hosting = NSHostingController(rootView: view)
        hosting.safeAreaRegions = []
        let window = DismissibleWindow(contentViewController: hosting)
        window.title = ReleaseNotesCopy.windowTitle
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        window.isReleasedWhenClosed = false
        window.minSize = Self.minWindowSize
        window.maxSize = Self.maxWindowSize
        window.delegate = self
        window.setContentSize(Self.windowSize)
        return window
    }

    private func fitInitialHeightIfNeeded(for window: NSWindow, on screen: NSScreen?) {
        guard let visibleFrame = screen?.visibleFrame else { return }
        let maxHeight = max(Self.minWindowSize.height, floor(visibleFrame.height - 32))
        let targetHeight = min(Self.windowSize.height, maxHeight)
        if abs(window.frame.height - targetHeight) > 1 || window.frame.width < Self.minWindowSize.width {
            window.setContentSize(NSSize(width: Self.windowSize.width, height: targetHeight))
        }
    }

    private func position(window: NSWindow, parentFrame: NSRect?, targetScreen: NSScreen?) {
        let size = window.frame.size
        let screen = targetScreen
            ?? parentFrame.flatMap { WindowScreenLocator.screen(for: $0) }
            ?? WindowScreenLocator.activeCursorScreen()

        var origin: NSPoint
        if let parentFrame {
            origin = NSPoint(
                x: (parentFrame.midX - size.width / 2).rounded(),
                y: (parentFrame.midY - size.height / 2).rounded()
            )
        } else if let visibleFrame = screen?.visibleFrame {
            origin = NSPoint(
                x: (visibleFrame.midX - size.width / 2).rounded(),
                y: (visibleFrame.midY - size.height / 2).rounded()
            )
        } else {
            window.center()
            return
        }

        if let visibleFrame = screen?.visibleFrame {
            origin = WindowScreenLocator.clampOrigin(origin, windowSize: size, to: visibleFrame)
        }

        window.setFrame(NSRect(origin: origin, size: size), display: window.isVisible)
    }

    func windowWillClose(_ notification: Notification) {
        model.unload()
        if isWindowVisible {
            isWindowVisible = false
            onWindowVisibilityChanged?(false)
        }
    }
}
