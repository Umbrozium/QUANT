import CoreText
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

// MARK: - Data size and percentages

enum UtilityNumbers {
    static let units = ["B", "KB", "MB", "GB", "TB"]
    static let names = ["Bytes", "Kilobytes", "Megabytes", "Gigabytes", "Terabytes"]
    static let rates: ClosedRange<Decimal> = -10000...10000

    struct Row: Identifiable {
        let label: String
        let value: String
        var unit = ""
        var id: String { label }
        var line: String { unit.isEmpty ? "\(label) → \(value)" : "\(value) \(unit)" }

        // Keep all significant digits, including tiny fractions that would
        // otherwise round to zero when formatted with a fixed precision.
        func localized(in locale: Locale) -> Row {
            func decimal(_ raw: String) -> String {
                raw.replacingOccurrences(of: ".", with: locale.decimalSeparator ?? ".")
            }
            let title: String
            if !unit.isEmpty { title = QLanguage.label(label) }
            else {
                switch label {
                case "Discounted": title = String(localized: "Discounted")
                case "Increased": title = String(localized: "Increased")
                default: title = decimal(label)
                }
            }
            return Row(label: title, value: decimal(value), unit: unit)
        }
    }

    // Keep a lone comma or dot decimal. Accept grouped amounts from invoices
    // only when the grouping pattern is unambiguous and every group is valid.
    private static func normalized(_ raw: String, rate: Bool) -> String? {
        // Avoid scanning a pasted document several times on the UI thread.
        guard raw.utf8.count <= 640 else { return nil }
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if rate && value.last == "%" {
            value.removeLast()
            value = value.trimmingCharacters(in: .whitespaces)
        }
        guard value.utf8.count <= 160 else { return nil }
        if value.first == "−" { value = "-" + value.dropFirst() }
        let marks = value.filter { $0 == "." || $0 == "," }
        let spaced = value.contains { $0 == " " || $0 == "\u{00a0}" || $0 == "\u{202f}" }
        if !spaced && marks.count < 2 { return value.replacingOccurrences(of: ",", with: ".") }

        let sign = value.first == "-" || value.first == "+" ? String(value.removeFirst()) : ""
        if spaced {
            value = value.replacingOccurrences(of: "\u{00a0}", with: " ")
                .replacingOccurrences(of: "\u{202f}", with: " ")
        }
        let grouping: Character = spaced ? " " : (marks.first ?? " ")
        let decimal = marks.first { $0 != grouping }
        let parts = decimal.map { value.split(separator: $0, omittingEmptySubsequences: false) } ?? [value[...]]
        guard let whole = parts.first, parts.count <= 2 else { return nil }
        let groups = whole.split(separator: grouping, omittingEmptySubsequences: false)
        guard let first = groups.first, groups.count >= 2, (1...3).contains(first.count), first.first != "0",
              first.allSatisfy(\.isNumber), groups.dropFirst().allSatisfy({ $0.count == 3 && $0.allSatisfy(\.isNumber) })
        else { return nil }
        let integer = sign + groups.joined()
        guard parts.count == 2 else { return integer }
        guard !parts[1].isEmpty && parts[1].allSatisfy(\.isNumber) else { return nil }
        return integer + "." + parts[1]
    }

    // Decimal(string:) accepts a valid prefix, so validate the whole field first.
    static func parse(_ raw: String, rate: Bool = false) -> Decimal? {
        guard let text = normalized(raw, rate: rate) else { return nil }
        let digits = text.prefix { $0 != "e" && $0 != "E" }.filter(\.isNumber)
            .trimmingCharacters(in: CharacterSet(charactersIn: "0"))
        guard digits.count <= 38, text.allSatisfy({ "0123456789+-.eE".contains($0) }),
              Double(text)?.isFinite == true, let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")),
              !value.isNaN else { return nil }
        return value
    }

    private static func shift(_ input: Decimal, by power: Int) -> Decimal? {
        var value = input
        var scaled = Decimal()
        guard NSDecimalMultiplyByPowerOf10(&scaled, &value, Int16(power), .plain) == .noError else { return nil }
        return scaled
    }

    static func sizes(_ text: String, from index: Int) -> [Row]? {
        guard units.indices.contains(index), let input = parse(text), input >= 0 else { return nil }
        var result: [Row] = []
        for i in units.indices {
            guard let scaled = shift(input, by: 3 * (index - i)) else { return nil }
            result.append(Row(label: names[i], value: scaled.description, unit: units[i]))
        }
        return result
    }

    static func percentages(_ text: String, rate: String) -> [Row]? {
        // Check the combined exponent explicitly. Foundation can otherwise
        // wrap a negative exponent below -128 into a very large positive one.
        guard var input = parse(text), let percent = parse(rate, rate: true), rates.contains(percent),
              var fraction = shift(percent, by: -2), (-128...127).contains(input.exponent + fraction.exponent)
        else { return nil }
        var amount = Decimal(), discounted = Decimal(), increased = Decimal()
        guard NSDecimalMultiply(&amount, &input, &fraction, .plain) == .noError,
              NSDecimalSubtract(&discounted, &input, &amount, .plain) == .noError,
              NSDecimalAdd(&increased, &input, &amount, .plain) == .noError,
              input - discounted == amount, increased - input == amount else { return nil }
        // Foundation sometimes returns .noError after dropping significant
        // digits. An exponent shift may also mean harmless trailing zeros.
        if amount != .zero, amount.exponent > input.exponent + fraction.exponent {
            var recovered = Decimal()
            guard NSDecimalDivide(&recovered, &amount, &fraction, .plain) == .noError,
                  recovered == input else { return nil }
        }
        let labels = ["\(percent) %", "Discounted", "Increased"]
        return zip(labels, [amount, discounted, increased]).map { Row(label: $0, value: $1.description) }
    }
}

// MARK: - Stopwatch and quiet countdown

// The two clocks survive navigation. Only the visible display requests refreshes.
// A monotonic instant also avoids drift across sleep or wall-clock adjustments.
@MainActor @Observable final class UtilityClock {
    static let watch = UtilityClock(countsDown: false)
    static let countdown = UtilityClock(countsDown: true)

    let countsDown: Bool
    var minutes = "5" { didSet { if minutes != oldValue { reset() } } }
    var seconds = "0" { didSet { if seconds != oldValue { reset() } } }
    private var started: ContinuousClock.Instant?
    private var accumulated = Duration.zero
    private(set) var laps: [Duration] = []

    init(countsDown: Bool) { self.countsDown = countsDown }

    var limit: Duration? {
        guard countsDown, let m = Int(minutes.trimmingCharacters(in: .whitespacesAndNewlines)),
              let s = Int(seconds.trimmingCharacters(in: .whitespacesAndNewlines)),
              (0...1440).contains(m), (0...59).contains(s),
              (1...86400).contains(m * 60 + s) else { return nil }
        return .seconds(m * 60 + s)
    }

    var valid: Bool { !countsDown || limit != nil }
    var running: Bool { started != nil && !finished }
    var finished: Bool { countsDown && limit == elapsed() }
    var paused: Bool { !running && !finished && accumulated > .zero }

    func elapsed(at now: ContinuousClock.Instant = .now) -> Duration {
        let value = accumulated + max(.zero, started?.duration(to: now) ?? .zero)
        return min(value, limit ?? value)
    }

    // A hidden countdown gets no display ticks. Its state still reflects the
    // deadline, and a delayed refresh must never pause a newly started timer.
    func finishIfDue(at now: ContinuousClock.Instant = .now) {
        guard started != nil, let limit, elapsed(at: now) == limit else { return }
        accumulated = limit
        started = nil
    }

    func toggle(at now: ContinuousClock.Instant = .now) {
        guard valid else { return }
        finishIfDue(at: now)
        if started != nil {
            accumulated = elapsed(at: now)
            started = nil
        } else {
            if limit == accumulated { reset() }
            started = now
        }
    }

    func reset() {
        started = nil
        accumulated = .zero
        laps.removeAll()
    }

    func lap(at now: ContinuousClock.Instant = .now) {
        let value = elapsed(at: now)
        guard !countsDown, value > (laps.last ?? .zero) else { return }
        laps.append(value)
    }

    func split(_ index: Int) -> Duration {
        laps[index] - (index > 0 ? laps[index - 1] : .zero)
    }

    // The total and the splits share the same displayed boundaries. Truncating
    // each raw split separately loses up to a hundredth on every lap.
    private static let step: Int64 = 10_000_000_000_000_000

    private static func displayed(_ duration: Duration, roundingUp: Bool = false) -> Duration {
        let (seconds, attoseconds) = duration.components
        let extra: Int64 = roundingUp && attoseconds % step != 0 ? 1 : 0
        return Duration(secondsComponent: seconds, attosecondsComponent: (attoseconds / step + extra) * step)
    }

    func displayedSplit(_ index: Int) -> Duration {
        Self.displayed(laps[index]) - (index == 0 ? .zero : Self.displayed(laps[index - 1]))
    }

    static func format(_ duration: Duration, roundingUp: Bool = false) -> String {
        let (seconds, attoseconds) = (roundingUp ? displayed(duration, roundingUp: true) : duration).components
        return String(format: "%02lld:%02lld:%02lld.%02lld", seconds / 3600, seconds / 60 % 60,
                      seconds % 60, attoseconds / step)
    }
}

// MARK: - Random picker

struct UtilityChoices: Equatable {
    var text = ""
    var unique = false

    // A replacement may look identical but contain different Unicode bytes.
    // Refresh the draw so its copy action always uses the latest input.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.unique == rhs.unique && QEditorBuffer.sameBytes(lhs.text, rhs.text)
    }

    func options() async throws -> [String] {
        var lines: [String] = []
        var seen = Set<String>()
        text.enumerateLines { line, stop in
            if Task.isCancelled { stop = true; return }
            let choice = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !choice.isEmpty && (!unique || seen.insert(choice).inserted) {
                lines.append(choice)
            }
        }
        try Task.checkCancellation()
        return lines
    }

    // Sample row indices without replacement. Equal strings retain the weight
    // of their separate lines unless the user opts to ignore duplicates.
    static func draw(_ count: Int, from choices: [String]) -> [String] {
        let amount = max(0, min(count, choices.count, 100))
        var selected = Set<Int>()
        var result: [String] = []
        while result.count < amount {
            let index = Int.random(in: choices.indices)
            if selected.insert(index).inserted { result.append(choices[index]) }
        }
        return result
    }
}

// MARK: - Symbol library

struct UtilitySymbol: Identifiable {
    let glyph: String
    let name: String
    let code: String
    let group: String
    private let keywords: String
    var id: String { glyph }

    // Some Mac keys have Unicode names based on their shape. Let people
    // search for them by their everyday keyboard names as well.
    private static let keyNames = [
        "⌘": "command cmd", "⌥": "option alt", "⌃": "control ctrl",
        "⌫": "delete backspace", "⌦": "delete forward", "⎋": "escape esc", "⏎": "return enter"
    ]

    // The Rust build reads this same table. Reject canonically equivalent
    // Swift identifiers before filtering on the fonts available on this Mac.
    struct Group: Decodable {
        let name: String
        let alias: String
        let symbols: [String]
        enum CodingKeys: String, CodingKey { case name = "en", alias = "cs", symbols }
    }

    static var loadError: QError { QError("The symbol library is missing or damaged. Reinstall QUANT.") }

    static func decodeGroups(_ data: Data) throws -> [Group] {
        let groups = try JSONDecoder().decode([Group].self, from: data)
        var names = Set<String>(), seen = Set<String>()
        guard !groups.isEmpty else { throw loadError }
        for group in groups {
            guard !group.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !group.alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  names.insert(group.name).inserted, !group.symbols.isEmpty,
                  group.symbols.allSatisfy({ $0.unicodeScalars.count == 1 && seen.insert($0).inserted })
            else { throw loadError }
        }
        return groups
    }

    static let groups: [Group] = {
        guard let url = Bundle.main.url(forResource: "symbols", withExtension: "json", subdirectory: "ui"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? decodeGroups(data)) ?? []
    }()

    private static let catalog: [UtilitySymbol] = {
        guard let font = CTFontCreateUIFontForLanguage(.system, 22, nil) else { return [] }
        return groups.flatMap { group in
            let title = QLanguage.label(group.name)
            return group.symbols.compactMap { glyph -> UtilitySymbol? in
                guard let scalar = glyph.unicodeScalars.first else { return nil }
                let face = CTFontCreateForString(font, glyph as CFString, CFRange(location: 0, length: glyph.utf16.count))
                let characters = Array(glyph.utf16)
                var ids = [CGGlyph](repeating: 0, count: characters.count)
                guard CTFontGetGlyphsForCharacters(face, characters, &ids, characters.count) else { return nil }
                let name = scalar.properties.name?.capitalized ?? glyph
                let terms = [group.name, title, group.alias, name, keyNames[glyph] ?? ""].joined(separator: " ")
                    .lowercased().replacingOccurrences(of: "-", with: " ")
                return UtilitySymbol(glyph: glyph, name: name, code: String(format: "U+%04X", scalar.value),
                                     group: group.name, keywords: " \(terms) ")
            }
        }
    }()

    static func search(_ query: String, group: String = "") async -> [UtilitySymbol] {
        // Pasted glyphs may carry a text or emoji presentation selector.
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let literal = String(clean.unicodeScalars.filter { $0 != "\u{FE0E}" && $0 != "\u{FE0F}" })
        let term = literal.lowercased()
        guard clean.isEmpty || !term.isEmpty else { return [] }
        let candidates = group.isEmpty ? catalog : catalog.filter { $0.group == group }
        if term.isEmpty { return candidates }
        if term.hasPrefix("u+") {
            let prefix = term.uppercased()
            return candidates.filter { $0.code.hasPrefix(prefix) }
        }
        let words = term.split { $0 == "-" || $0.isWhitespace }.map(String.init)
        let wholeWord = " \(term) "
        var exact: [Self] = [], named: [Self] = [], partial: [Self] = []
        for symbol in candidates {
            if symbol.glyph == literal { exact.append(symbol) }
            else if symbol.glyph.lowercased() == term || (words.count == 1 && symbol.keywords.contains(wholeWord)) {
                named.append(symbol)
            }
            else if !words.isEmpty && words.allSatisfy({ symbol.keywords.contains($0) }) { partial.append(symbol) }
        }
        return exact + named + partial
    }
}

// MARK: - QR generation and PNG export

struct UtilityQR {
    let image: CGImage
    let png: Data
    let modules: Int

    // Use whole display pixels per module in both previews, including
    // the small 188 pt image on a non-Retina screen.
    func previewSide(maximum: CGFloat, displayScale: CGFloat) -> CGFloat {
        let scale = max(1, displayScale)
        let pixels = min(image.width, Int(maximum * scale))
        return CGFloat((pixels / modules) * modules) / scale
    }

    func compactNeedsZoom(displayScale: CGFloat) -> Bool {
        // With fewer than three pixels per module some phone readers lose
        // dense codes, even when the PNG itself decodes successfully.
        188 * max(1, displayScale) < CGFloat(modules * 3)
    }

    static func render(_ input: String) async throws -> UtilityQR {
        try Task.checkCancellation()
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw QError("Enter a link or text.")
        }

        let rendered = try await QRCodeImage.render(input)
        let image = rendered.image
        try Task.checkCancellation()
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw QError("Could not encode the PNG.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw QError("Could not encode the PNG.") }
        return UtilityQR(image: image, png: data as Data, modules: rendered.modules)
    }

    func save() async throws -> URL {
        try Task.checkCancellation()
        return try Q.writeExport(png, to: Q.uniqueOutput("QR code", ext: "png"), access: .ownerOnly)
    }
}
