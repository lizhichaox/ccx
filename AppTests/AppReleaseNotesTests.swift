import AppKit
@testable import CCX
import CCXCore
import Foundation
import XCTest

@MainActor
final class AppReleaseNotesTests: XCTestCase {
    override func tearDown() {
        CCXL10n.setLanguageOverrideForTesting(nil)
        super.tearDown()
    }

    func testBundledReleaseNotesCatalogIsValidAndMatchesCurrentMarketingVersion() throws {
        let catalog = ReleaseNotesCatalog.load(from: .main)
        XCTAssertGreaterThanOrEqual(
            catalog.entries.count,
            27,
            "Bundled ReleaseNotes.json must include full CCX release history back to v0.2.0"
        )

        let issues = ReleaseNotesCatalog.validate(
            catalog,
            expectedCurrentVersion: AppVersion.marketingVersion
        )
        XCTAssertEqual(
            issues,
            [],
            "Bundled ReleaseNotes.json validation failed:\n\(issues.joined(separator: "\n"))"
        )
        XCTAssertEqual(catalog.entries.last?.version, "0.2.0")
    }

    func testReleaseNotesViewModelLazyLoadDefaultExpansionAndUnload() {
        let model = ReleaseNotesViewModel(currentVersion: AppVersion.marketingVersion)
        XCTAssertTrue(model.entries.isEmpty)
        XCTAssertTrue(model.expandedVersions.isEmpty)

        model.load(from: .main)
        XCTAssertFalse(model.entries.isEmpty)
        XCTAssertEqual(model.recentEntries.count, ReleaseNotesViewModel.defaultExpandedCount)
        XCTAssertEqual(model.expandedVersions.count, ReleaseNotesViewModel.defaultExpandedCount)

        for entry in model.recentEntries {
            XCTAssertTrue(model.isExpanded(entry.version))
        }
        if let firstEarlier = model.earlierEntries.first {
            XCTAssertFalse(model.isExpanded(firstEarlier.version))
            model.toggleExpanded(firstEarlier.version)
            XCTAssertTrue(model.isExpanded(firstEarlier.version))
            model.toggleExpanded(firstEarlier.version)
            XCTAssertFalse(model.isExpanded(firstEarlier.version))
        }

        model.unload()
        XCTAssertTrue(model.entries.isEmpty)
        XCTAssertTrue(model.expandedVersions.isEmpty)
    }

    func testEarlierReleaseSummariesFitSingleLineInBothLanguages() {
        let catalog = ReleaseNotesCatalog.load(from: .main)
        let earlier = catalog.entries.dropFirst(ReleaseNotesViewModel.defaultExpandedCount)
        XCTAssertFalse(earlier.isEmpty)

        let summaryFont = NSFont.systemFont(ofSize: 11.0)
        let maxSummaryWidth = ReleaseNotesCopy.cardInnerWidth // 408pt inside 464pt window

        for language in CCXLanguage.allCases {
            CCXL10n.withLanguageForTesting(language) {
                for entry in earlier {
                    let text = entry.summary.localized
                    let width = ceil(NSAttributedString(string: text, attributes: [.font: summaryFont]).size().width)
                    XCTAssertLessThanOrEqual(
                        width,
                        maxSummaryWidth,
                        "[\(language.rawValue)] Release \(entry.version) summary '\(text)' measured \(width)pt > \(maxSummaryWidth)pt"
                    )
                }
            }
        }
    }

    func testToastHUDWeightsCJKReadingDurationAndRecognizesWarningSymbols() {
        XCTAssertTrue(ToastHUD.isWarningSymbol("exclamationmark.triangle"))
        XCTAssertTrue(ToastHUD.isWarningSymbol("mic.slash"))
        XCTAssertTrue(ToastHUD.isWarningSymbol("display.trianglebadge.exclamationmark"))
        XCTAssertFalse(ToastHUD.isWarningSymbol("checkmark.circle.fill"))

        let zhClickThrough = "已开启穿透，可在菜单栏解除" // 13 CJK chars => readingLength 26 => medium (1.75s), not short (1.15s)
        XCTAssertEqual(ToastHUD.effectiveReadingLength(for: zhClickThrough), 26)
        XCTAssertGreaterThan(ToastHUD.holdDuration(for: zhClickThrough, isWarning: false), 1.5)

        let zhMicOff = "系统设置已禁用麦克风，将无麦录制" // 16 CJK chars => readingLength 32 => extended (2.30s)
        XCTAssertGreaterThanOrEqual(ToastHUD.holdDuration(for: zhMicOff, isWarning: false), 2.3)
        XCTAssertGreaterThanOrEqual(ToastHUD.holdDuration(for: "短提示", isWarning: true), 2.3)
    }

    func testDismissibleWindowHandlesCmdQUnlessSuppressed() throws {
        let window = DismissibleWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        var terminateCount = 0
        window.terminateHandler = { terminateCount += 1 }

        let cmdQ = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "q",
            charactersIgnoringModifiers: "q",
            isARepeat: false,
            keyCode: 12
        ))

        XCTAssertTrue(window.performKeyEquivalent(with: cmdQ))
        XCTAssertEqual(terminateCount, 1)

        window.suppressDismissKeyEquivalents = true
        XCTAssertFalse(window.performKeyEquivalent(with: cmdQ))
        XCTAssertEqual(terminateCount, 1)
    }
}
