import Carbon.HIToolbox
@testable import CCXCore
import Foundation
import XCTest

final class DelayedSnipTests: XCTestCase {
    func testDurationPresetsValuesAndCodableRoundTrip() throws {
        XCTAssertEqual(DelayedSnipDuration.allCases, [.threeSeconds, .fiveSeconds, .tenSeconds])
        XCTAssertEqual(DelayedSnipDuration.userDefaultsKey, "CCXDelayedSnipDurationSeconds")

        XCTAssertEqual(DelayedSnipDuration.threeSeconds.seconds, 3)
        XCTAssertEqual(DelayedSnipDuration.fiveSeconds.seconds, 5)
        XCTAssertEqual(DelayedSnipDuration.tenSeconds.seconds, 10)

        XCTAssertEqual(DelayedSnipDuration.threeSeconds.shortBadge, "3s")
        XCTAssertEqual(DelayedSnipDuration.fiveSeconds.shortBadge, "5s")
        XCTAssertEqual(DelayedSnipDuration.tenSeconds.shortBadge, "10s")

        for duration in DelayedSnipDuration.allCases {
            let encoded = try JSONEncoder().encode(duration)
            let decoded = try JSONDecoder().decode(DelayedSnipDuration.self, from: encoded)
            XCTAssertEqual(decoded, duration)
        }
    }

    func testDurationLocalizedLabelsInEnglishAndSimplifiedChinese() {
        CCXL10n.withLanguageForTesting(.en) {
            XCTAssertEqual(DelayedSnipDuration.threeSeconds.localizedShortLabel, "3s")
            XCTAssertEqual(DelayedSnipDuration.fiveSeconds.localizedShortLabel, "5s")
            XCTAssertEqual(DelayedSnipDuration.tenSeconds.localizedShortLabel, "10s")

            XCTAssertEqual(DelayedSnipDuration.threeSeconds.localizedDurationTitle, "3 Seconds")
            XCTAssertEqual(DelayedSnipDuration.fiveSeconds.localizedDurationTitle, "5 Seconds")
            XCTAssertEqual(DelayedSnipDuration.tenSeconds.localizedDurationTitle, "10 Seconds")

            XCTAssertEqual(DelayedSnipDuration.threeSeconds.localizedMenuTitle, "Delayed Snip (3s)")
            XCTAssertEqual(DelayedSnipDuration.fiveSeconds.localizedMenuTitle, "Delayed Snip (5s)")
            XCTAssertEqual(DelayedSnipDuration.tenSeconds.localizedMenuTitle, "Delayed Snip (10s)")
        }

        CCXL10n.withLanguageForTesting(.zhHans) {
            XCTAssertEqual(DelayedSnipDuration.threeSeconds.localizedShortLabel, "3 秒")
            XCTAssertEqual(DelayedSnipDuration.fiveSeconds.localizedShortLabel, "5 秒")
            XCTAssertEqual(DelayedSnipDuration.tenSeconds.localizedShortLabel, "10 秒")

            XCTAssertEqual(DelayedSnipDuration.threeSeconds.localizedDurationTitle, "3 秒")
            XCTAssertEqual(DelayedSnipDuration.fiveSeconds.localizedDurationTitle, "5 秒")
            XCTAssertEqual(DelayedSnipDuration.tenSeconds.localizedDurationTitle, "10 秒")

            XCTAssertEqual(DelayedSnipDuration.threeSeconds.localizedMenuTitle, "延迟截屏 (3 秒)")
            XCTAssertEqual(DelayedSnipDuration.fiveSeconds.localizedMenuTitle, "延迟截屏 (5 秒)")
            XCTAssertEqual(DelayedSnipDuration.tenSeconds.localizedMenuTitle, "延迟截屏 (10 秒)")
        }
    }

    func testDurationPersistenceRoundTripAndInvalidFallbacks() throws {
        let suiteName = "com.lizhichaox.ccx.tests.delayedSnip.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Default when unset.
        XCTAssertEqual(DelayedSnipDuration.load(from: defaults), .threeSeconds)

        // Round-trip every valid preset.
        for duration in DelayedSnipDuration.allCases {
            duration.save(to: defaults)
            XCTAssertEqual(defaults.object(forKey: DelayedSnipDuration.userDefaultsKey) as? Int, duration.rawValue)
            XCTAssertEqual(DelayedSnipDuration.load(from: defaults), duration)
        }

        // Invalid integers fall back to .threeSeconds.
        for invalidRaw in [-5, 0, 1, 2, 4, 7, 15, 60] {
            defaults.set(invalidRaw, forKey: DelayedSnipDuration.userDefaultsKey)
            XCTAssertEqual(DelayedSnipDuration.load(from: defaults), .threeSeconds)
        }

        // Corrupt / wrong types fall back to .threeSeconds.
        defaults.set("5", forKey: DelayedSnipDuration.userDefaultsKey)
        XCTAssertEqual(DelayedSnipDuration.load(from: defaults), .threeSeconds)

        defaults.set(5.0, forKey: DelayedSnipDuration.userDefaultsKey)
        XCTAssertEqual(DelayedSnipDuration.load(from: defaults), .threeSeconds)

        defaults.set(3.5, forKey: DelayedSnipDuration.userDefaultsKey)
        XCTAssertEqual(DelayedSnipDuration.load(from: defaults), .threeSeconds)

        defaults.set(true, forKey: DelayedSnipDuration.userDefaultsKey)
        XCTAssertEqual(DelayedSnipDuration.load(from: defaults), .threeSeconds)

        defaults.set(Data([0x05]), forKey: DelayedSnipDuration.userDefaultsKey)
        XCTAssertEqual(DelayedSnipDuration.load(from: defaults), .threeSeconds)
    }

    func testDelayedSnipHotKeyActionPreservesExistingCarbonIDsAndPersistence() throws {
        XCTAssertEqual(CCXHotKeyAction.snip.carbonID, 1)
        XCTAssertEqual(CCXHotKeyAction.quickOCR.carbonID, 2)
        XCTAssertEqual(CCXHotKeyAction.pinClipboard.carbonID, 3)
        XCTAssertEqual(CCXHotKeyAction.record.carbonID, 4)
        XCTAssertEqual(CCXHotKeyAction.togglePins.carbonID, 5)
        XCTAssertEqual(CCXHotKeyAction.unlockClickThrough.carbonID, 6)
        XCTAssertEqual(CCXHotKeyAction.delayedSnip.carbonID, 7)

        XCTAssertEqual(CCXHotKeyAction.allCases.last, .delayedSnip)
        XCTAssertEqual(CCXHotKeyAction.optionalActions.last, .delayedSnip)
        XCTAssertEqual(CCXHotKeyAction(carbonID: 7), .delayedSnip)
        XCTAssertNil(CCXHotKeyAction.delayedSnip.defaultCombo)

        CCXL10n.withLanguageForTesting(.en) {
            XCTAssertEqual(CCXHotKeyAction.delayedSnip.displayName, "Delayed Snip")
        }
        CCXL10n.withLanguageForTesting(.zhHans) {
            XCTAssertEqual(CCXHotKeyAction.delayedSnip.displayName, "延迟截屏")
        }

        let suiteName = "com.lizhichaox.ccx.tests.delayedSnipHotKey.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(HotKeyPreferences.storageKey(for: .delayedSnip), "CCXHotKeyCombo.delayedSnip")
        XCTAssertNil(HotKeyPreferences.loadBinding(for: .delayedSnip, from: defaults))

        let combo = HotKeyCombo(keyCode: UInt32(kVK_ANSI_D), carbonModifiers: UInt32(controlKey | optionKey | cmdKey))
        HotKeyPreferences.saveBinding(combo, for: .delayedSnip, to: defaults)
        XCTAssertEqual(HotKeyPreferences.loadBinding(for: .delayedSnip, from: defaults), combo)

        HotKeyPreferences.saveBinding(nil, for: .delayedSnip, to: defaults)
        XCTAssertNil(HotKeyPreferences.loadBinding(for: .delayedSnip, from: defaults))
    }
}
