import Foundation

/// Supported countdown duration presets for Delayed Snip.
public enum DelayedSnipDuration: Int, CaseIterable, Equatable, Hashable, Sendable, Codable {
    case threeSeconds = 3
    case fiveSeconds = 5
    case tenSeconds = 10

    public static let userDefaultsKey = "CCXDelayedSnipDurationSeconds"

    public var seconds: Int { rawValue }
    public var shortBadge: String { "\(rawValue)s" }
    public var localizedShortLabel: String { CCXL10n.text("\(rawValue)s", zh: "\(rawValue) 秒") }
    public var localizedDurationTitle: String { CCXL10n.text("\(rawValue) Seconds", zh: "\(rawValue) 秒") }
    public var localizedMenuTitle: String { CCXL10n.text("Delayed Snip (\(rawValue)s)", zh: "延迟截屏 (\(rawValue) 秒)") }

    /// Loads the persisted duration from `userDefaults`, falling back to `.threeSeconds`
    /// when unset or invalid.
    public static func load(from userDefaults: UserDefaults = .standard) -> DelayedSnipDuration {
        guard let number = userDefaults.object(forKey: userDefaultsKey) as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number),
              let rawValue = Int(exactly: number),
              let duration = DelayedSnipDuration(rawValue: rawValue)
        else {
            return .threeSeconds
        }
        return duration
    }

    /// Persists this duration preset to `userDefaults`.
    public func save(to userDefaults: UserDefaults = .standard) {
        userDefaults.set(rawValue, forKey: Self.userDefaultsKey)
    }
}
