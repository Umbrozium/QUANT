import Foundation

// MARK: - Local transformations

enum QTextMode: String, Sendable {
    case upper = "UPPERCASE", lower = "lowercase", title = "Title Case"
    case unique = "Unique", trim = "Trim", sort = "Sort"
    case format = "Format", minify = "Minify"
    case encode = "Encode", decode = "Decode"
    case symbols = "With symbols", plain = "No symbols"
    case auto = "Auto", seconds = "Seconds", milliseconds = "Milliseconds"
}

/// The enum registers the editor's tools with the catalog. A new transform
/// needs an exhaustive conversion case, but no view or router change.
enum QTextOperation: String, Sendable, CaseIterable {
    case count, letterCase = "case", lines, json, b64, urlencode, password, uuid, epoch

    var modes: [QTextMode] {
        switch self {
        case .letterCase: [.upper, .lower, .title]
        case .lines: [.unique, .trim, .sort]
        case .json: [.format, .minify]
        case .b64, .urlencode: [.encode, .decode]
        case .password: [.symbols, .plain]
        case .epoch: [.auto, .seconds, .milliseconds]
        default: []
        }
    }
}

enum QTextResult: Sendable {
    case text(String)
    case count(characters: Int, words: Int, lines: Int)
    case time(local: String, utc: String, seconds: Int64, milliseconds: Int64)

    var string: String {
        switch self {
        case let .text(value): return value
        case let .count(characters, words, lines):
            // The same summary goes to the clipboard in the app's language.
            let chars = characters == 1 ? String(localized: "1 character") : String(localized: "\(String(characters)) characters")
            let tokens = words == 1 ? String(localized: "1 word") : String(localized: "\(String(words)) words")
            let rows = lines == 1 ? String(localized: "1 line") : String(localized: "\(String(lines)) lines")
            return [chars, tokens, rows].joined(separator: " · ")
        case let .time(local, utc, seconds, _):
            return "\(local) · \(seconds) s\n\(utc)"
        }
    }
}

struct QTextRequest: Equatable, Sendable {
    let id: String
    let operation: QTextOperation?
    var input: String
    var mode: QTextMode { didSet { generation = 0 } }
    var amount: Int { didSet { generation = 0 } }
    var generation = 0

    init(_ id: String, _ input: String = "", mode: QTextMode? = nil, amount: Int? = nil) {
        self.id = id
        operation = QTextOperation(rawValue: id)
        self.input = input
        self.mode = mode ?? operation?.modes.first ?? .auto
        self.amount = amount ?? (operation == .password ? 20 : 1)
    }

    var generator: Bool { operation == .password || operation == .uuid }
    var range: ClosedRange<Int> { operation == .password ? 8...256 : 1...100 }

    // Canonically equivalent strings can have different UTF-8 bytes and scalar counts.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.mode == rhs.mode && lhs.amount == rhs.amount &&
            lhs.generation == rhs.generation && QEditorBuffer.sameBytes(lhs.input, rhs.input)
    }

    // Split only after a complete line, so cancellation of a large paste
    // can release the serial worker without changing Unicode case context.
    private func uppercase() throws -> String {
        let span = 128 * 1_024
        guard input.utf8.count > span else { return input.uppercased() }
        var result = ""
        result.reserveCapacity(input.utf8.count)
        var start = input.startIndex
        while start < input.endIndex {
            try Task.checkCancellation()
            var end = input.endIndex
            if let limit = input.utf8.index(start, offsetBy: span, limitedBy: end),
               let lineFeed = input.utf8[limit...].firstIndex(of: 10) {
                end = input.utf8.index(after: lineFeed)
            }
            result += input[start..<end].uppercased()
            start = end
        }
        try Task.checkCancellation()
        return result
    }

    func convert(localTimeZone: TimeZone? = nil) throws -> QTextResult {
        try Task.checkCancellation()
        guard let operation else { throw QError("Choose a text tool.") }
        let choices = operation.modes
        guard choices.isEmpty ? mode == .auto : choices.contains(mode) else {
            throw QError("Choose a valid setting.")
        }
        switch operation {
        case .count:
            var characters = 0, words = 0, lines = input.isEmpty ? 0 : 1
            let lineBreaks = CharacterSet.newlines
            var betweenWords = true, previousCR = false
            for scalar in input.unicodeScalars {
                characters += 1
                if characters.isMultiple(of: 16_384) { try Task.checkCancellation() }
                let space = scalar.properties.isWhitespace
                // Count all the separators recognized by Clean lines. CRLF is one break.
                if space && lineBreaks.contains(scalar) && !(previousCR && scalar == "\n") { lines += 1 }
                previousCR = scalar == "\r"
                if !space && betweenWords { words += 1 }
                betweenWords = space
            }
            return .count(characters: characters, words: words, lines: lines)
        case .letterCase:
            if mode == .upper { return .text(try uppercase()) }
            // ICU handles context-sensitive mappings such as Greek final sigma.
            // Foundation stops at embedded NULs, so handle each run independently.
            let locale = Locale(identifier: "en_US_POSIX")
            let lowercase = input.utf8.contains(0)
                ? input.split(separator: "\0", omittingEmptySubsequences: false)
                    .map { String($0).lowercased(with: locale) }.joined(separator: "\0")
                : input.lowercased(with: locale)
            if mode == .lower { return .text(lowercase) }
            var first = true, result = ""
            for (index, character) in lowercase.enumerated() {
                if index.isMultiple(of: 16_384) { try Task.checkCancellation() }
                if first && character.isLetter { result += String(character).capitalized }
                else { result.append(character) }
                if character != "'" && character != "’" {
                    first = !character.isLetter && !character.isNumber
                }
            }
            return .text(result)
        case .lines:
            var seen = Set<Data>()
            var lines: [String] = []
            for (index, part) in input.split(whereSeparator: \.isNewline).enumerated() {
                if index.isMultiple(of: 4_096) { try Task.checkCancellation() }
                // Use the same Unicode whitespace property as Word count. Foundation's
                // .whitespacesAndNewlines also strips the U+200B format character.
                let scalars = part.unicodeScalars.drop { $0.properties.isWhitespace }
                guard let last = scalars.lastIndex(where: { !$0.properties.isWhitespace }) else { continue }
                let line = String(scalars[...last])
                if mode != .unique || seen.insert(Data(line.utf8)).inserted { lines.append(line) }
            }
            if mode == .sort {
                var comparisons = 0
                try lines.sort {
                    comparisons += 1
                    if comparisons.isMultiple(of: 4_096) { try Task.checkCancellation() }
                    return $0.utf8.lexicographicallyPrecedes($1.utf8)
                }
            }
            return .text(lines.joined(separator: "\n"))
        case .json:
            return .text(try json(pretty: mode == .format))
        case .b64:
            if mode == .encode { return .text(Data(input.utf8).base64EncodedString()) }
            // Wrapped Base64 normally consists entirely of ASCII. Strip its
            // whitespace bytes directly. For Unicode, ignore only whitespace
            // scalars so a combining mark on a space still fails validation.
            let source: Data
            if input.utf8.contains(where: { $0 >= 128 }) {
                source = Data(String(input.unicodeScalars.filter { !$0.properties.isWhitespace }).utf8)
            } else {
                source = Data(input.utf8.filter { $0 != 32 && !(9...13).contains($0) })
            }
            try Task.checkCancellation()
            // Foundation accepts some invalid padding. Match standard, canonical Base64.
            guard let data = Data(base64Encoded: source),
                  data.base64EncodedData() == source else {
                throw QError("Invalid Base64. Check the characters and the final = padding.")
            }
            // Do not discard an initial U+FEFF. Re-encoding must restore every byte.
            guard let text = String(validating: data, as: UTF8.self) else {
                throw QError("The decoded data is not UTF-8 text.")
            }
            return .text(text)
        case .urlencode:
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
            let result = mode == .decode ? input.removingPercentEncoding :
                input.addingPercentEncoding(withAllowedCharacters: allowed)
            guard let result else { throw QError("Check that each % has two hexadecimal digits and the data is UTF-8.") }
            return .text(result)
        case .password:
            guard range.contains(amount) else { throw QError("Choose a length from 8 to 256.") }
            var groups = ["abcdefghijkmnopqrstuvwxyz", "ABCDEFGHJKLMNPQRSTUVWXYZ", "23456789"]
            if mode == .symbols { groups.append("!@#$%&*-_+=?") }
            let alphabet = Array(groups.joined())
            var random = SystemRandomNumberGenerator()
            // Include every selected character class, then randomize all positions.
            var result = groups.compactMap { $0.randomElement(using: &random) }
            while result.count < amount {
                result.append(alphabet[Int.random(in: alphabet.indices, using: &random)])
            }
            result.shuffle(using: &random)
            return .text(String(result))
        case .uuid:
            guard range.contains(amount) else { throw QError("Choose a count from 1 to 100.") }
            return .text((0..<amount).map { _ in UUID().uuidString.lowercased() }.joined(separator: "\n"))
        case .epoch:
            return try time(in: localTimeZone ?? .current)
        }
    }

    // Validate with Foundation but change only whitespace in the original text.
    // Re-serializing a dictionary could reorder keys, drop duplicates or round numbers.
    private func json(pretty: Bool) throws -> String {
        let invalid = QError("Invalid JSON. Check the quotes, commas and brackets.")
        guard !input.utf8.contains(0) else { throw invalid }
        var result = String()
        result.reserveCapacity(input.utf8.count)
        var depth = 0, quoted = false, escaped = false
        var previous: Unicode.Scalar?
        var validation = "", number = ""
        // Foundation rejects some syntactically valid numbers beyond Double's range.
        // Validate those tokens separately and use a small number in its parser.
        let numberPattern = #/-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/#
        func finishNumber() throws {
            guard !number.isEmpty else { return }
            if number.utf8.count > 300 || number.contains("e") || number.contains("E") {
                guard number.wholeMatch(of: numberPattern) != nil else { throw invalid }
                validation.append("0")
            } else {
                validation += number
            }
            number.removeAll(keepingCapacity: true)
        }
        for (index, scalar) in input.unicodeScalars.enumerated() {
            if index.isMultiple(of: 16_384) { try Task.checkCancellation() }
            if quoted {
                result.unicodeScalars.append(scalar)
                validation.unicodeScalars.append(scalar)
                if escaped { escaped = false }
                else if scalar == "\\" { escaped = true }
                else if scalar == "\"" { quoted = false }
                continue
            }
            let numberPart = scalar == "e" || scalar == "E" || scalar == "." || scalar == "+"
            if ("0"..."9").contains(scalar) || scalar == "-" || (numberPart && !number.isEmpty) {
                number.unicodeScalars.append(scalar)
            } else {
                try finishNumber()
                validation.unicodeScalars.append(scalar)
            }
            if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" { continue }
            let opening = previous == "{" || previous == "["
            let closing = scalar == "}" || scalar == "]"
            if closing {
                // JSONSerialization also accepts a comma before a closing delimiter.
                guard depth > 0 else { throw invalid }
                if previous == "," { throw QError("Remove the trailing comma before the closing bracket or brace.") }
                depth -= 1
            }
            if pretty && ((closing && !opening) || (!closing && (opening || previous == ","))) {
                if result.utf8.count > 32 * 1_024 * 1_024 {
                    throw QError("The formatted result is too large. Try a smaller section or choose Minify.")
                }
                result.append("\n")
                result += String(repeating: "  ", count: depth)
            }
            result.unicodeScalars.append(scalar)
            if scalar == "{" || scalar == "[" {
                depth += 1
                guard depth <= 512 else { throw QError("This JSON is nested more than 512 levels deep.") }
            }
            if scalar == "\"" { quoted = true }
            if scalar == ":" && pretty { result.append(" ") }
            previous = scalar
        }
        try finishNumber()
        try Task.checkCancellation()
        do {
            _ = try JSONSerialization.jsonObject(with: Data(validation.utf8), options: [.fragmentsAllowed])
        } catch {
            throw invalid
        }
        return result
    }

    private func time(in localTimeZone: TimeZone) throws -> QTextResult {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.calendar = Calendar(identifier: .gregorian)
        // ISO 8601 uses the Gregorian calendar even before the 1582 transition.
        clock.gregorianStartDate = Date(timeIntervalSince1970: -100_000_000_000)
        clock.timeZone = TimeZone(secondsFromGMT: 0)
        clock.isLenient = false
        let seconds: Int64
        var fraction = ""
        if let number = text.wholeMatch(of: #/([+-]?)([0-9]+)(?:\.([0-9]+))?/#) {
            var whole = number.2
            fraction = String(number.3 ?? "")
            if mode == .milliseconds || (mode == .auto && whole.count > 10) {
                let ms = whole.suffix(3)
                fraction = String(repeating: "0", count: 3 - ms.count) + ms + fraction
                whole = whole.dropLast(ms.count)
            }
            guard let magnitude = Int64(whole.isEmpty ? "0" : whole) else {
                throw QError("This timestamp is out of range.")
            }
            if number.1 == "-" {
                // Floor instead of truncating towards zero, e.g. -0.125 = -1 + 0.875.
                // Compute the decimal complement without rounding through a Double.
                var digits = Array(fraction.utf8)
                let zero = UInt8(ascii: "0")
                if let last = digits.lastIndex(where: { $0 != zero }) {
                    seconds = -magnitude - 1
                    for i in 0...last {
                        digits[i] = zero + (i == last ? 10 : 9) - (digits[i] - zero)
                    }
                    fraction = String(decoding: digits, as: UTF8.self)
                } else {
                    seconds = -magnitude
                }
            } else {
                seconds = magnitude
            }
        } else if let value = text.wholeMatch(of: #/([0-9]{4}-[0-9]{2}-[0-9]{2})[Tt ]([0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]+))?([Zz]|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])/#) {
            clock.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
            guard let date = clock.date(from: "\(value.1)T\(value.2)\(value.4.uppercased())") else {
                throw QError("Check the calendar date, time and time zone.")
            }
            seconds = Int64(date.timeIntervalSince1970)
            fraction = String(value.3 ?? "")
        } else {
            throw QError("Enter a Unix timestamp or an ISO 8601 date with a time zone, such as 2026-01-01T12:00:00Z.")
        }
        guard (-62_135_596_800...253_402_300_799).contains(seconds) else {
            throw QError("Choose a date between years 0001 and 9999. Check the timestamp unit.")
        }
        let milliseconds = seconds * 1_000 + (Int64((fraction.prefix(3) + "000").prefix(3)) ?? 0)
        // Use the existing millisecond, microsecond and nanosecond display widths for
        // short fractions. Keep every input digit at higher precision.
        if fraction.utf8.count <= 9 {
            fraction += String(repeating: "0", count: 9 - fraction.utf8.count)
            while fraction.hasSuffix("000") { fraction.removeLast(3) }
        }
        let suffix = fraction.isEmpty ? "" : "." + fraction
        let date = Date(timeIntervalSince1970: Double(seconds))
        clock.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let utc = clock.string(from: date) + suffix + "+00:00"
        clock.timeZone = localTimeZone
        clock.dateFormat = "dd.MM.yyyy HH:mm:ss"
        return .time(local: clock.string(from: date) + suffix, utc: utc, seconds: seconds, milliseconds: milliseconds)
    }
}

// AppKit lays out a whole paragraph at a time. Page unusually long lines and
// large documents by grapheme boundaries, keeping the complete result for actions.
struct QTextOutput: Sendable {
    let value: QTextResult
    private static let pageBytes = 128 * 1_024
    private var pages: [Range<String.Index>] = []

    static func needsPreview(_ text: String) -> Bool {
        text.utf8.count > 512 * 1_024 || hasLongLine(text)
    }

    /// Character count alone does not bound layout. A single grapheme can
    /// contain millions of combining marks. Omit a possibly incomplete final cluster.
    static func preview(_ text: String) -> String {
        let head = text.unicodeScalars.prefix(2_048)
        if head.endIndex == text.endIndex { return text }
        return String(String(head).dropLast()) + "…"
    }

    static func hasLongLine(_ text: String) -> Bool {
        let lineLimit = 128 * 1_024
        guard text.utf8.count > lineLimit else { return false }
        var length = 0
        for byte in text.utf8 {
            length = (byte == 10 || byte == 13) ? 0 : length + 1
            if length > lineLimit { return true }
        }
        return false
    }

    init(_ value: QTextResult) throws {
        self.value = value
        try Task.checkCancellation()
        guard case let .text(text) = value, Self.needsPreview(text) else { return }
        var start = text.startIndex
        while start < text.endIndex {
            try Task.checkCancellation()
            var end = text.index(start, offsetBy: 16_384, limitedBy: text.endIndex) ?? text.endIndex
            if text.utf8.distance(from: start, to: end) > Self.pageBytes {
                // Compact pages of emoji without cutting a character in two.
                // A single oversized cluster gets its own placeholder page.
                end = text.index(after: start)
                while end < text.endIndex {
                    let next = text.index(after: end)
                    if text.utf8.distance(from: start, to: next) > Self.pageBytes { break }
                    end = next
                }
            }
            pages.append(start..<end)
            start = end
        }
    }

    /// Small multiline text edits normally. Explicitly opening a single
    /// very long line in NSTextView can otherwise lay out the whole line.
    static func sectionsForEditing(_ input: String) throws -> QTextOutput? {
        guard input.utf8.count > 4 * 1_024 * 1_024 || hasLongLine(input) else { return nil }
        return try QTextOutput(.text(input))
    }

    /// Keep untouched ranges byte for byte, including oversized clusters
    /// represented by a placeholder and composed/decomposed accents.
    func applying(_ edits: [Int: String]) throws -> String {
        guard !edits.isEmpty else { return value.string }
        var result = ""
        result.reserveCapacity(value.string.utf8.count)
        for page in 0..<pageCount {
            try Task.checkCancellation()
            if let text = edits[page], !shortened(on: page) {
                result += text
            } else {
                result += slice(page)
            }
        }
        return result
    }

    var pageCount: Int { max(1, pages.count) }

    private func slice(_ page: Int) -> Substring {
        let text = value.string
        if pages.isEmpty { return text[...] }
        return text[pages[min(max(page, 0), pages.count - 1)]]
    }

    func shortened(on page: Int) -> Bool {
        !pages.isEmpty && slice(page).utf8.count > Self.pageBytes
    }

    func text(on page: Int) -> String {
        shortened(on: page) ? "…" : String(slice(page))
    }
}
