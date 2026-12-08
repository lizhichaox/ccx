import Foundation

/// Bilingual text pair resolved automatically through `CCXL10n`.
public struct LocalizedReleaseText: Codable, Equatable, Hashable, Sendable {
    public let en: String
    public let zhHans: String

    public init(en: String, zhHans: String) {
        self.en = en
        self.zhHans = zhHans
    }

    /// Returns the string matching the active `CCXL10n.currentLanguage`.
    public var localized: String {
        text(for: CCXL10n.currentLanguage)
    }

    /// Returns the string for a specific `CCXLanguage`.
    public func text(for language: CCXLanguage) -> String {
        switch language {
        case .en:
            return en
        case .zhHans:
            return zhHans
        }
    }
}

/// Semantic category for grouped release-note highlights.
public enum ReleaseNoteSectionKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case added
    case improved
    case fixed
    case security

    public var localizedTitle: String {
        switch self {
        case .added:
            CCXL10n.text("New", zh: "新增")
        case .improved:
            CCXL10n.text("Improved", zh: "优化")
        case .fixed:
            CCXL10n.text("Fixed", zh: "修复")
        case .security:
            CCXL10n.text("Security", zh: "安全")
        }
    }

    public var symbolName: String {
        switch self {
        case .added:
            "sparkles"
        case .improved:
            "arrow.up.circle.fill"
        case .fixed:
            "wrench.and.screwdriver.fill"
        case .security:
            "lock.shield.fill"
        }
    }
}

/// A single user-facing highlight item inside a release section.
public struct ReleaseNoteItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let title: LocalizedReleaseText
    public let detail: LocalizedReleaseText

    public var id: String {
        "\(title.en)|\(detail.en)"
    }

    public init(title: LocalizedReleaseText, detail: LocalizedReleaseText) {
        self.title = title
        self.detail = detail
    }
}

/// A categorized group of highlights for one release.
public struct ReleaseNoteSection: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let kind: ReleaseNoteSectionKind
    public let items: [ReleaseNoteItem]

    public var id: ReleaseNoteSectionKind { kind }

    public init(kind: ReleaseNoteSectionKind, items: [ReleaseNoteItem]) {
        self.kind = kind
        self.items = items
    }
}

/// Curated user-facing release notes for a single CCX version.
public struct ReleaseNoteEntry: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let version: String
    public let date: String
    public let summary: LocalizedReleaseText
    public let sections: [ReleaseNoteSection]

    public var id: String { version }

    public var semanticVersion: AppSemanticVersion? {
        AppSemanticVersion(parsing: version)
    }

    public var displayVersion: String {
        "v\(version)"
    }

    public init(
        version: String,
        date: String,
        summary: LocalizedReleaseText,
        sections: [ReleaseNoteSection]
    ) {
        self.version = version
        self.date = date
        self.summary = summary
        self.sections = sections
    }
}

/// Offline bundled catalog of curated bilingual CCX release notes.
public struct ReleaseNotesCatalog: Codable, Equatable, Sendable {
    public static let defaultResourceName = "ReleaseNotes"

    public let entries: [ReleaseNoteEntry]

    public init(entries: [ReleaseNoteEntry]) {
        self.entries = entries
    }

    public static let empty = ReleaseNotesCatalog(entries: [])

    /// Decodes a `ReleaseNotesCatalog` from UTF-8 JSON data.
    public static func decode(from data: Data) throws -> ReleaseNotesCatalog {
        try JSONDecoder().decode(ReleaseNotesCatalog.self, from: data)
    }

    /// Loads `ReleaseNotes.json` from `bundle`, returning `.empty` if the resource cannot be read or decoded.
    public static func load(
        from bundle: Bundle = .main,
        resourceName: String = defaultResourceName
    ) -> ReleaseNotesCatalog {
        guard let url = bundle.url(forResource: resourceName, withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? decode(from: data)
        else {
            return .empty
        }
        return catalog
    }

    /// Validates catalog ordering, date formatting, bilingual completeness, and optional current-version coverage.
    ///
    /// Returns an empty array when all invariants pass, or human-readable diagnostics for every violation.
    public static func validate(
        _ catalog: ReleaseNotesCatalog,
        expectedCurrentVersion: String? = nil
    ) -> [String] {
        var issues: [String] = []

        guard !catalog.entries.isEmpty else {
            return ["Release notes catalog must contain at least one entry."]
        }

        if let expectedCurrentVersion {
            let trimmedExpected = expectedCurrentVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            if catalog.entries.first?.version != trimmedExpected {
                let actual = catalog.entries.first?.version ?? "<none>"
                issues.append(
                    "First release notes entry must match current version '\(trimmedExpected)' (found '\(actual)')."
                )
            }
        }

        var seenVersions: Set<String> = []
        var previousSemVer: AppSemanticVersion?

        for (index, entry) in catalog.entries.enumerated() {
            let label = "entry[\(index)] (\(entry.version))"

            guard let semVer = entry.semanticVersion else {
                issues.append("\(label): invalid semantic version '\(entry.version)'.")
                continue
            }

            if entry.version != semVer.description {
                issues.append("\(label): version must use canonical X.Y.Z format ('\(semVer.description)').")
            }

            if !seenVersions.insert(entry.version).inserted {
                issues.append("\(label): duplicate version '\(entry.version)'.")
            }

            if let previousSemVer, semVer >= previousSemVer {
                issues.append(
                    "\(label): versions must be strictly descending (\(entry.version) is not older than \(previousSemVer))."
                )
            }
            previousSemVer = semVer

            if !isValidISODate(entry.date) {
                issues.append("\(label): invalid YYYY-MM-DD date '\(entry.date)'.")
            }

            validateLocalizedText(entry.summary, context: "\(label).summary", allowNewlines: false, issues: &issues)

            if entry.sections.isEmpty {
                issues.append("\(label): must include at least one section.")
            }

            var seenKinds: Set<ReleaseNoteSectionKind> = []
            for section in entry.sections {
                if !seenKinds.insert(section.kind).inserted {
                    issues.append("\(label): duplicate section kind '\(section.kind.rawValue)'.")
                }
                if section.items.isEmpty {
                    issues.append("\(label).\(section.kind.rawValue): section must contain at least one item.")
                }
                for (itemIndex, item) in section.items.enumerated() {
                    let itemContext = "\(label).\(section.kind.rawValue)[\(itemIndex)]"
                    validateLocalizedText(item.title, context: "\(itemContext).title", allowNewlines: false, issues: &issues)
                    validateLocalizedText(item.detail, context: "\(itemContext).detail", allowNewlines: false, issues: &issues)
                }
            }
        }

        return issues
    }

    private static func validateLocalizedText(
        _ text: LocalizedReleaseText,
        context: String,
        allowNewlines: Bool,
        issues: inout [String]
    ) {
        for (locale, value) in [("en", text.en), ("zhHans", text.zhHans)] {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                issues.append("\(context).\(locale): must not be empty.")
            } else if value != trimmed {
                issues.append("\(context).\(locale): must not have leading or trailing whitespace.")
            }
            if !allowNewlines, value.contains("\n") || value.contains("\r") {
                issues.append("\(context).\(locale): must not contain newlines.")
            }
        }
    }

    private static func isValidISODate(_ raw: String) -> Bool {
        let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4,
              parts[1].count == 2,
              parts[2].count == 2,
              parts.allSatisfy({ $0.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 } }),
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              year >= 2020 && year <= 2100,
              month >= 1 && month <= 12,
              day >= 1 && day <= 31
        else {
            return false
        }
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.year = year
        components.month = month
        components.day = day
        return components.isValidDate
    }
}
