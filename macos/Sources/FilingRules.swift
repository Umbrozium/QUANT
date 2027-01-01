import Foundation

/// User rules are persisted independently of any selected source folder.
struct QFRule: Identifiable, Equatable, Codable {
    var id = UUID()
    var enabled = true
    var folder: String
    var extensions: String
    var contains = ""
    var exclude = ""
    var minimumMB = 0
    var days = 0
    var ignore = false
    var group: Group = .none

    enum Group: String, Codable, CaseIterable { case none, year, month, type }

    static let defaults: [QFRule] = [
        QFRule(folder: "Screenshots", extensions: "png jpg jpeg heic", contains: "screenshot, screen shot"),
        QFRule(folder: "Photos", extensions: "jpg jpeg heic heif png webp avif raw cr2 cr3 arw nef dng bmp tif tiff gif jxl"),
        QFRule(folder: "Videos", extensions: "mp4 mov avi mkv webm m4v wmv flv mpg mpeg"),
        QFRule(folder: "Music", extensions: "mp3 wav flac ogg aac opus m4a wma aiff"),
        QFRule(folder: "Documents", extensions: "doc docx pdf odt txt csv xls xlsx ppt pptx rtf md ods epub pages numbers key"),
        QFRule(folder: "Archives", extensions: "zip 7z rar tar gz bz2 xz iso"),
        QFRule(folder: "Installers", extensions: "dmg pkg mpkg"),
        QFRule(folder: "Design", extensions: "psd svg ai blend kra xcf fig sketch")
    ]

    /// Compile filters once per preview. Both this implementation and the Rust
    /// sorter run the same first-match examples from tests/fixtures/sorter.json.
    struct Matcher {
        private let folder: String
        private let group: Group
        private let extensions: Set<String>
        private let include, exclude: [String]
        private let minimumBytes: Int64
        private let days: Int
        let ignore: Bool

        init(_ rule: QFRule) throws {
            folder = rule.folder.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rule.ignore && folder.isEmpty { throw QError("Enter a destination subfolder.") }
            guard rule.ignore || QFSorter.validPath(folder, grouped: rule.group != .none) else {
                throw QError("Use up to eight visible folders separated by /, including grouping. Avoid apps, packages and colons.")
            }
            guard (0...1_000_000).contains(rule.minimumMB), (0...1_000_000).contains(rule.days) else {
                throw QError("Size and days must be whole numbers from 0 to 1,000,000.")
            }
            minimumBytes = Int64(rule.minimumMB) * 1_048_576
            days = rule.days
            ignore = rule.ignore
            group = rule.group
            let raw = rule.extensions.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            extensions = try Set(raw.split { $0.isWhitespace || $0 == "," || $0 == ";" }.map { token in
                if token == "*" || token == "*.*" { return "*" }
                let value = token.hasPrefix("*.") ? token.dropFirst(2) : token.drop(while: { $0 == "." })
                guard !value.isEmpty, !value.hasSuffix("."), !value.contains(where: { "*/\\".contains($0) }) else {
                    throw QError("Use extensions such as pdf or jpg, or * for all files.")
                }
                return String(value)
            })
            include = try Self.terms(rule.contains)
            exclude = try Self.terms(rule.exclude)
            guard (!extensions.isEmpty || raw.isEmpty),
                  !extensions.isEmpty || !include.isEmpty else {
                throw QError("Enter extensions or a filename filter. Use * to include every file.")
            }
        }

        private static func terms(_ value: String) throws -> [String] {
            let raw = value.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty { return [] }
            let terms = raw.split { $0 == "," || $0 == ";" }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !terms.isEmpty else { throw QError("Enter words separated by commas or leave the filter empty.") }
            return terms
        }

        func matches(_ name: String, _ ext: String, bytes: Int64, age: Int) -> Bool {
            bytes >= minimumBytes && age >= days
                && (extensions.isEmpty || extensions.contains("*") || extensions.contains(ext))
                && (include.isEmpty || include.contains(where: name.contains))
                && !exclude.contains(where: name.contains)
        }

        func destination(ext: String, month: @autoclosure () -> String) -> String {
            switch group {
            case .none: folder
            case .year: folder + "/" + month().prefix(4)
            case .month: folder + "/" + month()
            case .type: ext.isEmpty ? folder : folder + "/" + ext
            }
        }
    }
}

struct QFProfile: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var rules: [QFRule]
}

/// Only the profile book uses the new preference. The previous array is
/// imported in memory and remains untouched for a return to the older app.
struct QFRuleBook: Codable, Equatable {
    private var version = 1
    private(set) var profiles: [QFProfile]
    var selection: UUID

    init() {
        let first = QFProfile(name: String(localized: "Default"), rules: QFRule.defaults)
        profiles = [first]
        selection = first.id
    }

    private var index: Int { profiles.firstIndex { $0.id == selection } ?? 0 }
    var rules: [QFRule] {
        get { profiles[index].rules }
        set { profiles[index].rules = newValue }
    }
    var name: String {
        get { profiles[index].name }
        set {
            if canName(newValue, renaming: true) { profiles[index].name = newValue }
        }
    }

    func canName(_ candidate: String, renaming: Bool) -> Bool {
        !candidate.isEmpty && candidate == candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            && candidate.rangeOfCharacter(from: .controlCharacters) == nil
            && !profiles.contains { (!renaming || $0.id != selection) && $0.name.lowercased() == candidate.lowercased() }
    }

    mutating func add(_ name: String, copying: Bool) {
        guard canName(name, renaming: false) else { return }
        let profile = QFProfile(name: name, rules: copying ? rules : [])
        profiles.append(profile)
        selection = profile.id
    }

    mutating func removeCurrent() {
        guard profiles.count > 1 else { return }
        let removed = index
        profiles.remove(at: removed)
        selection = profiles[min(removed, profiles.count - 1)].id
    }

    static func load(_ data: Data, legacy: Data) throws -> Self {
        struct LegacyRule: Decodable {
            let id: UUID
            let enabled: Bool
            let folder, extensions, contains: String
        }
        var book: Self
        if data.isEmpty {
            book = Self()
            if !legacy.isEmpty {
                book.rules = try JSONDecoder().decode([LegacyRule].self, from: legacy).map {
                    QFRule(id: $0.id, enabled: $0.enabled, folder: $0.folder, extensions: $0.extensions, contains: $0.contains)
                }
            }
        } else {
            book = try JSONDecoder().decode(Self.self, from: data)
        }
        let profiles = book.profiles
        guard book.version == 1, profiles.contains(where: { $0.id == book.selection }),
              Set(profiles.map(\.id)).count == profiles.count,
              Set(profiles.map { $0.name.lowercased() }).count == profiles.count,
              profiles.allSatisfy({ !$0.name.isEmpty && Set($0.rules.map(\.id)).count == $0.rules.count }) else {
            throw QError("Could not read the saved sorting profiles.")
        }
        return book
    }
}
