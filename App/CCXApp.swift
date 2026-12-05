import AppKit
import Foundation

/// Process entry point. CCX is a menu bar (accessory) app without a main window,
/// so it boots `NSApplication` manually instead of using a SwiftUI `App` scene.
@main
@MainActor
enum CCXApp {
    static func main() {
        let app = NSApplication.shared
        // Accessory policy keeps CCX out of the Dock and lets floating panels
        // appear above other apps' full-screen Spaces.
        app.setActivationPolicy(.accessory)

        // When launched as the XCTest host for CCXTests, keep the run loop clean
        // without registering global hotkeys or presenting onboarding UI.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            app.run()
            return
        }

        let delegate = AppDelegate()
        app.delegate = delegate
        // `NSApplication.delegate` is weak; keep the delegate alive for the
        // lifetime of the run loop.
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
