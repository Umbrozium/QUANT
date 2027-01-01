import AppKit
import SwiftUI

enum MacPanel: String, CaseIterable {
    case media, images, text, colors, utilities, paper, files, screen, recording, mic
    case online, phone, bridge, network, clicker, display, mixer, recovery, privacy

    static func forID(_ id: String) -> MacPanel? {
        if BridgeMode(rawValue: id) != nil { return .bridge }
        if QTextOperation(rawValue: id) != nil { return .text }
        return switch id {
        case "imageinfo": .images
        case "finder", "palette", "contrast", "shades", "gradient", "color": .colors
        case "units", "percent", "watch", "countdown", "draw", "symbols", "qr": .utilities
        case "paper": .paper
        case "disk", "duplicate", "sorter": .files
        case "screenshot", "ocr", "translate": .screen
        case "capture", "clipping": .recording
        case "microphone", "narration", "voice": .mic
        case "phone", "filelink", "clipboard": .phone
        case "netcheck": .network
        case "clicker": .clicker
        case "display": .display
        case "mixer": .mixer
        case "uninstall", "restore": .recovery
        case "limiter", "antiscreenshare": .privacy
        default: nil
        }
    }
}

extension MacTool {
    var panel: MacPanel? {
        if isMediaExport { return .media }
        if pictureOperation != nil { return .images }
        if type == "url" { return OnlineTool(self) == nil ? nil : .online }
        return MacPanel.forID(id)
    }

    var info: String? { guidance.map(QLanguage.catalog) }
    var guidance: String? { Self.differences[id] }

    /// Translations apply to a presentation copy only. Engine keys, option
    /// order, defaults, search IDs and the decoded catalog stay unchanged.
    mutating func localize(using lookup: (String) -> String) {
        title = lookup(title)
        sub = lookup(sub)
        label = label.map(lookup)
        hint = hint.map(lookup)
        action = action.map(lookup)
        options = options?.mapValues(lookup)
    }

    private static let differences: [String: String] = [
        "display": "Apply colour changes temporarily to compatible displays.",
        "filelink": "Share a temporary link on a trusted local network. No relay server is used.",
        "clipboard": "Transfer text manually. The app does not monitor the clipboard in the background.",
        "voice": "Effects run on this Mac. AI processing requires your own local w-okada server.",
        "uninstall": "Inspect apps and their associated files. Protected apps cannot be removed.",
        "restore": "Use Finder to put items back or copy files from a readable backup.",
        "limiter": "Direct downloads work without setup. App and Mac limits depend on your build and require approval.",
        "antiscreenshare": "A visible cover hides this display locally as well. A window shared separately may remain visible."
    ]

    mutating func adapt() {
        switch id {
        case "mega": sub = "Convert files in batches"
        case "clicker": sub = "Repeat clicks or key presses"
        case "voice": title = "Voice Changer"; sub = "Effects and optional local AI"
        case "wifimic": title = "Phone Microphone"; sub = "Play phone audio on your Mac"
        case "wificam": sub = "Phone camera for OBS or LemurCam"
        case "second": title = "Mirror Display"; sub = "Mirror a window or screen on your phone"
        case "speaker": sub = "Play Mac audio on your phone"
        case "touchpad": sub = "Control your Mac from your phone"
        case "clipboard": title = "Shared Clipboard"; sub = "Exchange text on your network"
        case "filelink": sub = "One-time local download link"
        case "translate": sub = "Translate with Apple Translation"
        case "disk": sub = "Map space used by a folder"
        case "uninstall": title = "App Inspector"; sub = "Inspect apps and related files"
        case "restore": title = "Restore files"; sub = "Use the Trash or a backup"
        case "display": title = "Display colour"; sub = "Preview and apply display colours"
        case "antiscreenshare": title = "Display Cover"; sub = "Shared windows may stay visible"
        case "mono": hint = "Mix combines the channels. Left and Right keep only the chosen channel."
        case "limiter": title = "Download Limiter"; sub = "Limit downloads by file, app or Mac"
        case "paper": sub = "Export, merge, scan and shrink"
        case "netcheck": sub = "Download, upload and latency"
        case "capture": sub = "Screen, window and audio"
        case "clipping": sub = "Save the last seconds of a replay"
        default: break
        }
    }

    var tint: Color {
        switch group {
        case "video": Color(red: 0.48, green: 0.72, blue: 1)
        case "audio": Color(red: 1, green: 0.69, blue: 0.39)
        case "photo": Color(red: 0.99, green: 0.56, blue: 0.73)
        case "utils": Color(red: 0.34, green: 0.9, blue: 0.66)
        default: Color(red: 0.72, green: 0.65, blue: 1)
        }
    }
}

struct MacCatalog {
    private static let preferred = [
        "capture", "clipping", "mega", "paper", "narration", "voice", "screenshot", "ocr", "phone", "clipboard",
        "wifimic", "wificam", "mixer", "translate", "touchpad", "second", "speaker", "microphone", "disk", "duplicate",
        "sorter", "filelink", "clicker", "display", "netcheck", "uninstall", "restore", "limiter", "antiscreenshare"
    ]
    let tools: [MacTool]
    let icons: [String: String]
    private let index: [String: SearchEntry]

    func tool(_ id: String) -> MacTool? { index[id]?.tool }

    // Keep normalization off the keystroke path. The searchable text is built
    // once, after adapting the names and descriptions for this platform.
    private struct SearchEntry {
        let tool: MacTool
        let name: String
        let originalName: String?
        let alias: String
        let metadata: String

        init(_ source: MacTool, lookup: (String) -> String) {
            var tool = source
            tool.adapt()
            let english = tool.title, subtitle = tool.sub
            tool.localize(using: lookup)
            self.tool = tool
            name = words(tool.title).joined(separator: " ")
            originalName = english == tool.title ? nil : words(english).joined(separator: " ")
            alias = folded(aliases[tool.id] ?? "")
            var related = [tool.id, tool.sub, tool.type, tool.tags ?? "", tool.group, tool.category]
            if let originalName { related.append(originalName) }
            if tool.sub != subtitle { related.append(subtitle) }
            metadata = name + " " + alias + " " + folded(related.joined(separator: " "))
        }
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func words(_ text: String) -> [Substring] {
        folded(text).replacingOccurrences(of: "→", with: " to ")
            .split { !$0.isLetter && !$0.isNumber }
    }

    func search(_ query: String, in tools: [MacTool]) -> [MacTool] {
        guard !query.allSatisfy(\.isWhitespace) else { return tools }
        guard query.contains(where: { $0.isLetter || $0.isNumber }) else { return [] }
        // Both sides are folded once. A locale-aware substring search would
        // redo that work for every token on every tool.
        let terms = Self.words(query).map(String.init)
        let phrase = terms.joined(separator: " ")
        let compact = terms.joined()

        // Return opens the first result. Keep the page order (including Recent) for ties.
        func rank(_ tool: MacTool) -> Int? {
            guard let entry = index[tool.id] else { return nil }
            if entry.name == phrase || entry.originalName == phrase { return 0 }
            if tool.id == compact { return 1 }
            if entry.name.hasPrefix(phrase) { return 2 }
            if terms.allSatisfy({ entry.name.range(of: $0, options: .literal) != nil }) { return 3 }
            if entry.alias.hasPrefix(phrase) { return 4 }
            return terms.allSatisfy { entry.metadata.range(of: $0, options: .literal) != nil } ? 5 : nil
        }
        return tools.compactMap { tool in rank(tool).map { (tool, $0) } }
            .sorted { $0.1 < $1.1 }.map { $0.0 }
    }

    // Put the primary search synonym first, ahead of related keywords.
    private static let aliases = [
        "capture":"bildschirmaufnahme aufnahme aufnehmen aufzeichnen recorder", "clipping":"clips aufnahme aufzeichnen",
        "paper":"dokumente drucken seiten zusammenfügen komprimieren scannen", "mixer":"lautstärke lautsprecher",
        "ocr":"texterkennung bildschirmtext", "translate":"übersetzer übersetzen übersetzung sprache",
        "cutout":"hintergrund entfernen freistellen", "phone":"handy dateien teilen", "disk":"speicherplatz festplatte",
        "screenshot":"bildschirmfoto aufnehmen", "microphone":"mikrofon",
        "narration":"sprache aufnehmen sprachaufnahme stimmenaufnahme", "clicker":"autoklicker auto klicker maus klicken klicks wiederholen taste tastatur tastendruck keyboard keypress",
        "sorter":"sortieren ordner", "duplicate":"doppelte dateien duplikate", "qr":"qr code erstellen",
        "limiter":"begrenzen", "watch":"stoppuhr", "countdown":"timer", "password":"passwort", "units":"größen umrechnen",
        "uninstall":"uninstaller deinstallieren", "antiscreenshare":"anti screen share privacy cover bildschirmschutz bildschirm schwärzen",
        "touchpad":"fernbedienung maus handy touchpad trackpad iphone fernsteuern",
        "speaker":"lautsprecher wifi speaker wlan handy iphone ton systemton audio",
        "display":"display color bildschirmfarben farben monitor einstellen gamma wärme",
        "restore":"wiederherstellen papierkorb gelöscht retten gelöschte dateien zurücklegen", "netcheck":"geschwindigkeit internet speedtest",
        "voice":"stimme ändern effekte stimmverzerrer", "wifimic":"virtual microphone wlan handy handymikrofon telefon iphone android smartphone",
        "wificam":"handykamera handy-kamera handy als webcam iphone android smartphone wlan-kamera lemurcam obs rtsp",
        "second":"virtual display spiegeln monitor bildschirm", "fps":"bildrate bildfrequenz bilder pro sekunde",
        "clipboard":"universal clipboard zwischenablage", "compress":"komprimieren dateigröße",
        "resize":"größe bildgröße kleiner verkleinern",
        "fit":"dateigröße komprimieren", "finder":"farbe finden", "shades":"farbtöne", "rotate":"drehen spiegeln",
        "convert":"bild konvertieren umwandeln", "mega":"konvertieren umwandeln", "count":"zeichen wörter zählen wortzähler wortanzahl"
    ].mapValues { keywords in
        let ascii = keywords.replacingOccurrences(of: "ä", with: "ae")
            .replacingOccurrences(of: "ö", with: "oe").replacingOccurrences(of: "ü", with: "ue")
            .replacingOccurrences(of: "ß", with: "ss")
        return ascii == keywords ? keywords : keywords + " " + ascii
    }

    static func prepare(_ active: [MacTool], icons: [String: String],
                        lookup: (String) -> String = QLanguage.catalog) -> MacCatalog {
        let order = Dictionary(uniqueKeysWithValues: preferred.enumerated().map { ($0.element, $0.offset) })
        let list = active.sorted { (order[$0.id] ?? Int.max) < (order[$1.id] ?? Int.max) }.map {
            SearchEntry($0, lookup: lookup)
        }
        let index = Dictionary(uniqueKeysWithValues: list.map { ($0.tool.id, $0) })
        return MacCatalog(tools: list.map(\.tool), icons: icons, index: index)
    }
    static let bundled: Result<Self, Error> = Result {
        guard let ui = Bundle.main.resourceURL?.appendingPathComponent("ui") else { throw QError("Missing app resources.") }
        let icons = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: ui.appendingPathComponent("icons.json")))
        return try prepare(ToolCatalog.bundled.get().tools, icons: icons)
    }
}

@MainActor
enum ToolArtwork {
    private static var icons: [String: NSImage] = [:]
    static func icon(_ id: String) -> NSImage? {
        if let art = icons[id] { return art }
        guard case let .success(catalog) = MacCatalog.bundled,
              let source = catalog.icons[id] else { return nil }
        let body = source.replacingOccurrences(of: "currentColor", with: "#000000")
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 24 24" fill="none" stroke="#000000" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">\(body)</svg>
        """
        guard let icon = NSImage(data: Data(svg.utf8)) else { return nil }
        icon.isTemplate = true
        icons[id] = icon
        return icon
    }
}
