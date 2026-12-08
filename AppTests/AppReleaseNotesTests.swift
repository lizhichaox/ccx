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
}
