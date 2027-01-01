import Foundation

/// The contract with ui/en.json. The view and the processor must use the same
/// setting, including when upstream changes a default or a numeric bound.
struct MacTool: Identifiable, Decodable, Hashable {
    let id: String
    var title: String
    var sub: String
    let type: String
    let tags: String?
    let category: String
    let group: String
    let disabled: Bool?
    let opt: String?
    var action: String?
    var label: String?
    var options: [String: String]?
    let number: [Double]?
    var hint: String?

    // JSON objects have no ordering guarantee. Choose semantic order for
    // segmented controls and sort numeric choices by value everywhere else.
    var keys: [String] {
        switch id {
        case "extract": return ["mp3", "wav", "flac"]
        case "speed", "tempo":
            // The engine owns preset IDs. Sort their localized rates without
            // maintaining a second list of supported IDs in the front end.
            let choices = options ?? [:]
            func rate(_ key: String) -> Double {
                let text = (choices[key] ?? "").replacingOccurrences(of: ",", with: ".")
                    .trimmingCharacters(in: CharacterSet(charactersIn: " ×x"))
                guard let value = Double(text), value.isFinite else { return .infinity }
                return value
            }
            return choices.keys.sorted { (rate($0), $0) < (rate($1), $1) }
        case "turn", "rotate": return ["left", "right", "half", "mirror"]
        case "vcrop", "crop": return ["square", "wide", "tall", "post"]
        case "mono": return ["mix", "left", "right"]
        case "reframe": return ["auto", "center"]
        case "voicesplit": return ["two", "three"]
        case "convert": return ["jpg", "png", "webp"]
        case "effects": return ["gray", "warm", "negative"]
        default:
            return (options?.keys.map { $0 } ?? []).sorted {
                (Int($0) ?? Int.max, $0) < (Int($1) ?? Int.max, $1)
            }
        }
    }

    var range: ClosedRange<Double>? {
        guard let number, number.count >= 2, number[0] <= number[1] else { return nil }
        return number[0]...number[1]
    }

    var increment: Double {
        guard let number, number.count == 3 else { return 1 }
        return number[2]
    }

    /// Round slider positions on the same grid used by text validation.
    func nearestStep(_ value: Double) -> Double {
        guard let range, increment > 0 else { return value }
        // Division can put an exact endpoint just below an integer (7 / 0.07).
        let maxStep = ((range.upperBound - range.lowerBound) / increment + 0.000001).rounded(.down)
        let step = min(maxStep, max(0, ((value - range.lowerBound) / increment).rounded()))
        return min(range.upperBound, range.lowerBound + step * increment)
    }

    func accepts(_ value: String) -> Bool {
        if let options { return options[value] != nil }
        if let range, let n = Double(value), range.contains(n) {
            let count = (n - range.lowerBound) / increment
            return abs(count - count.rounded()) < 0.000001
        }
        return number == nil && value.isEmpty
    }
}

/// A single read per process, also used without SwiftUI in export fixtures.
struct ToolCatalog {
    /// Tools without a Mac page yet. The Mac app trims videos in Library.
    static let windowsOnly: Set<String> = ["cut", "isolate", "hash"]
    let tools: [MacTool]
    let byID: [String: MacTool]

    init(data: Data) throws {
        tools = try JSONDecoder().decode([MacTool].self, from: data).filter { $0.disabled != true && !Self.windowsOnly.contains($0.id) }
        guard !tools.isEmpty else { throw QError("The QUANT tool catalog is empty.") }
        var entries = [String: MacTool]()
        for tool in tools {
            guard !tool.id.isEmpty, entries.updateValue(tool, forKey: tool.id) == nil else {
                throw QError("Invalid or duplicate tool ID: \(tool.id)")
            }
            if let number = tool.number {
                // Frame seeking resolves milliseconds. Other file commands take whole units.
                let ticks = tool.increment * (tool.id == "frame" ? 1000 : 1)
                guard tool.options == nil, (2...3).contains(number.count), tool.range != nil,
                      Int(exactly: number[0]) != nil, Int(exactly: number[1]) != nil,
                      ticks >= 1, abs(ticks - ticks.rounded()) < 0.000001 else {
                    throw QError("Invalid control range for \(tool.id).")
                }
            }
            guard Set(tool.keys) == Set(tool.options?.keys.map { $0 } ?? []),
                  tool.options == nil && tool.number == nil || tool.accepts(tool.opt ?? "") else {
                throw QError("Check choices and default for \(tool.id) in the QUANT catalog.")
            }
        }
        byID = entries
    }

    static let bundled = Result {
        guard let root = Bundle.main.resourceURL else { throw QError("Missing app resources.") }
        return try Self(data: Data(contentsOf: root.appendingPathComponent("ui/en.json")))
    }

    static func tool(_ id: String) -> MacTool? { try? bundled.get().byID[id] }
}
