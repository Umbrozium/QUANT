import SwiftUI

struct UtilityPanel: View {
    let id: String

    var body: some View {
        switch id {
        case "units": UtilityCalculator(converting: true)
        case "percent": UtilityCalculator(converting: false)
        case "watch": UtilityClockPanel(clock: .watch)
        case "countdown": UtilityClockPanel(clock: .countdown)
        case "draw": UtilityDrawPanel()
        case "symbols":
            if UtilitySymbol.groups.isEmpty { Text(UtilitySymbol.loadError.localizedDescription) }
            else { UtilitySymbolPanel() }
        case "qr": UtilityQRPanel()
        default: EmptyView()
        }
    }
}

private struct UtilityCalculator: View {
    @Environment(\.locale) private var locale
    let converting: Bool
    @State private var input: String
    @State private var unit = 2
    @State private var rate = "10"

    init(converting: Bool) {
        self.converting = converting
        _input = State(initialValue: converting ? "1024" : "200")
    }

    private var rows: [UtilityNumbers.Row]? {
        let values = converting ? UtilityNumbers.sizes(input, from: unit) : UtilityNumbers.percentages(input, rate: rate)
        return values?.map { $0.localized(in: locale) }
    }

    private var invalidInput: String {
        if converting { return String(localized: "Enter a nonnegative data size with up to 38 significant digits.") }
        guard UtilityNumbers.parse(input) != nil, let percent = UtilityNumbers.parse(rate, rate: true),
              UtilityNumbers.rates.contains(percent) else {
            return String(localized: "Check both numbers. The percentage must be between −10000 and 10000.")
        }
        return String(localized: "The result exceeds decimal precision. Try fewer significant digits or a smaller number.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    if converting {
                        Picker("Input unit", selection: $unit) {
                            ForEach(UtilityNumbers.units.indices, id: \.self) { i in
                                Text(UtilityNumbers.units[i]).tag(i)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    HStack(spacing: 16) {
                        VStack(alignment: .leading) {
                            let title = converting
                                ? String(localized: "Value in \(UtilityNumbers.units[unit])")
                                : String(localized: "Base value")
                            Text(title).font(.headline)
                            TextField(title, text: $input)
                        }
                        if !converting {
                            VStack(alignment: .leading) {
                                Text("Percentage").font(.headline)
                                HStack {
                                    TextField("Percentage", text: $rate)
                                    if !rate.contains("%") { Text("%").foregroundStyle(MacInk.hint) }
                                }
                            }
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    Text(converting ? "1 KB = 1000 bytes. A single dot or comma marks decimals." :
                            "A single dot or comma marks decimals. Use spaces to group thousands.")
                        .foregroundStyle(MacInk.hint)
                }
                .padding(10)
            }
            if let rows {
                GroupBox {
                    VStack(spacing: 10) {
                        ForEach(rows) { row in
                            if row.id != rows.first?.id { Divider() }
                            HStack(spacing: 10) {
                                Text(row.label).foregroundStyle(MacInk.hint)
                                Spacer()
                                Text(row.value).font(.title3.monospacedDigit()).textSelection(.enabled)
                                if !row.unit.isEmpty {
                                    Text(row.unit).foregroundStyle(MacInk.hint).frame(width: 24, alignment: .leading)
                                }
                                QCopyButton(text: row.value, title: String(localized: "Copy \(row.label) value")).labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                                    .tint(.primary)
                            }
                        }
                    }
                    .padding(10)
                }
                HStack {
                    QCopyButton(text: rows.map(\.line).joined(separator: "\n"), title: String(localized: "Copy all"))
                        .buttonStyle(.borderedProminent)
                    Button("Clear") { input = "" }
                }
                .controlSize(.large)
            } else if !input.isEmpty {
                Label(invalidInput, systemImage: "exclamationmark.triangle").foregroundStyle(MacInk.hint)
                Button("Clear") { input = "" }
            }
        }
    }
}

private struct UtilityClockPanel: View {
    @Bindable var clock: UtilityClock

    private var status: String {
        if !clock.valid { return String(localized: "Set a duration") }
        if clock.finished { return String(localized: "Time’s up") }
        if clock.running { return String(localized: "Running") }
        return clock.paused ? String(localized: "Paused") : String(localized: "Ready")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if clock.countsDown { settings.disabled(clock.running) }
            GroupBox {
                VStack(spacing: 12) {
                    Text(status)
                        .font(.headline)
                        .foregroundStyle(clock.finished ? MacInk.accent : .hint)
                    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !clock.running)) { _ in
                        let elapsed = clock.elapsed()
                        let display = clock.limit.map { $0 - elapsed } ?? elapsed
                        let time = UtilityClock.format(display, roundingUp: clock.countsDown)
                        let progress = clock.limit.map { elapsed / $0 } ?? (elapsed / .seconds(60)).truncatingRemainder(dividingBy: 1)
                        VStack(spacing: 16) {
                            Text(clock.valid ? time : "--:--:--.--")
                                .font(.system(size: 74, weight: .semibold, design: .rounded).monospacedDigit())
                                .lineLimit(1)
                                .minimumScaleFactor(0.45)
                                .accessibilityLabel(clock.countsDown ? "Time remaining" : "Elapsed time")
                                .accessibilityValue(clock.valid ? time : String(localized: "Invalid duration"))
                            ProgressView(value: progress)
                                .accessibilityHidden(true)
                        }
                        .onChange(of: clock.limit == elapsed, initial: true) { _, expired in
                            if expired { clock.finishIfDue() }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(28)
            }
            HStack(spacing: 12) {
                Button {
                    clock.toggle()
                } label: {
                    let title = clock.running ? "Pause" : clock.paused ? "Resume" : clock.finished ? "Start again" : "Start"
                    Label(QLanguage.label(title), systemImage: clock.running ? "pause.fill" : "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!clock.valid)
                if !clock.countsDown {
                    Button {
                        clock.lap()
                    } label: {
                        Label("Lap", systemImage: "flag").frame(maxWidth: .infinity)
                    }
                    .disabled(!clock.running && clock.elapsed() == (clock.laps.last ?? .zero))
                }
                Button {
                    clock.reset()
                } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity)
                }
            }
            .controlSize(.large)
            if !clock.laps.isEmpty {
                lapTable
            } else {
                Text(clock.countsDown ? "The countdown keeps running silently when you switch tools." :
                        "Use Lap to save a split. The stopwatch keeps running when you switch tools.")
                    .foregroundStyle(MacInk.hint)
            }
        }
    }

    private var settings: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ForEach([1, 5, 10, 25], id: \.self) { minutes in
                        let selected = clock.limit == .seconds(minutes * 60)
                        Button {
                            clock.minutes = String(minutes)
                            clock.seconds = "0"
                            clock.reset()
                        } label: {
                            HStack {
                                if selected { Image(systemName: "checkmark") }
                                Text("\(minutes) min")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .tint(selected ? .accentColor : nil)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                HStack(spacing: 16) {
                    LabeledContent("Minutes") { TextField("Minutes", text: $clock.minutes) }
                    LabeledContent("Seconds") { TextField("Seconds", text: $clock.seconds) }
                }
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                if !clock.valid {
                    Text("Set a duration from 1 second to 24 hours. Seconds must be between 0 and 59.")
                        .foregroundStyle(MacInk.hint)
                }
            }
            .padding(10)
        }
    }

    private var lapTable: some View {
        let rows = clock.laps.indices.map { i in
            (number: i + 1, split: UtilityClock.format(clock.displayedSplit(i)), elapsed: UtilityClock.format(clock.laps[i]))
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Laps").font(.headline)
                Spacer()
                let lines = rows.map { "\($0.number)\t\($0.split)\t\($0.elapsed)" }
                let headers = ["Lap", "Split", "Elapsed"].map(QLanguage.label).joined(separator: "\t")
                QCopyButton(text: ([headers] + lines).joined(separator: "\n"), title: String(localized: "Copy laps"))
            }
            GroupBox {
                LazyVStack(spacing: 10) {
                    HStack(spacing: 24) {
                        Text("Lap").frame(maxWidth: .infinity, alignment: .leading)
                        Text("Split").frame(width: 110, alignment: .trailing)
                        Text("Elapsed").frame(width: 110, alignment: .trailing)
                    }
                    .foregroundStyle(MacInk.hint)
                    ForEach(rows.reversed(), id: \.number) { row in
                        VStack(spacing: 10) {
                            Divider()
                            HStack(spacing: 24) {
                                Text("\(row.number)").frame(maxWidth: .infinity, alignment: .leading)
                                Text(row.split).frame(width: 110, alignment: .trailing)
                                Text(row.elapsed).frame(width: 110, alignment: .trailing)
                            }
                        }
                    }
                }
                .monospacedDigit()
                .textSelection(.enabled)
                .padding(10)
            }
        }
    }
}

private struct UtilityEditor: View {
    let title: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            QPlainEditor(title: title, text: $text)
                .padding(6)
                .frame(height: 148)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        }
    }
}

private struct UtilityDrawPanel: View {
    @State private var input = UtilityChoices()
    @State private var choices: [String] = []
    @State private var count = 1
    @State private var results: [String] = []

    private var maximum: Int { max(1, min(100, choices.count)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            UtilityEditor(title: String(localized: "Enter one choice per line"), text: $input.text)
            HStack {
                Toggle("Ignore duplicate choices", isOn: $input.unique)
                Spacer()
                Text(choices.count == 1 ? "1 choice" : "\(choices.count) choices")
                    .foregroundStyle(MacInk.hint)
            }
            GroupBox {
                HStack(spacing: 16) {
                    Text("Draw count")
                    Slider(value: Binding(get: { Double(min(count, maximum)) }, set: { count = Int($0) }),
                           in: 1...Double(max(2, maximum)), step: 1)
                        .accessibilityLabel("Draw count")
                    Stepper("\(count)", value: $count, in: 1...maximum)
                        .monospacedDigit()
                        .accessibilityLabel("Draw count")
                        .accessibilityValue(String(count))
                }
                .disabled(maximum < 2)
                .padding(10)
            }
            HStack {
                Button(results.isEmpty ? "Draw" : "Draw again", systemImage: "shuffle") {
                    results = UtilityChoices.draw(count, from: choices)
                }
                .buttonStyle(.borderedProminent)
                .disabled(choices.isEmpty)
                Button("Clear") { input.text = "" }.disabled(input.text.isEmpty)
            }
            .controlSize(.large)
            if !results.isEmpty {
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(results.count == 1 ? "Selected choice" : "Selected choices").font(.headline)
                            Spacer()
                            QCopyButton(text: results.joined(separator: "\n"))
                        }
                        ForEach(Array(results.enumerated()), id: \.offset) { i, result in
                            Divider()
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                if results.count > 1 {
                                    Text("\(i + 1)").foregroundStyle(MacInk.hint).monospacedDigit()
                                }
                                Text(result).font(.title3).textSelection(.enabled)
                            }
                        }
                    }
                    .padding(10)
                }
            }
        }
        .onChange(of: count) { results = [] }
        .task(id: input) {
            results = []
            choices = []
            guard let lines = try? await input.options(), !Task.isCancelled else { return }
            choices = lines
            count = min(maximum, count)
        }
    }
}

private struct UtilitySymbolPanel: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var query = ""
    @State private var group = ""
    @State private var matches: [UtilitySymbol]?
    @State private var copied: UtilitySymbol?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                TextField("Search by symbol, name or U+ code", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                Picker("Category", selection: $group) {
                    Text("All categories").tag("")
                    ForEach(UtilitySymbol.groups.map(\.name), id: \.self) { name in
                        Text(QLanguage.label(name)).tag(name)
                    }
                }
                .labelsHidden()
                .frame(width: 158)
                Button("Clear") {
                    query = ""
                    group = ""
                }
                .disabled(query.isEmpty && group.isEmpty)
            }
            .controlSize(.large)
            if let matches {
                HStack {
                    Text(matches.count == 1 ? "1 symbol" : "\(matches.count) symbols")
                        .foregroundStyle(MacInk.hint)
                    Spacer()
                    if let copied {
                        Label("Copied \(copied.glyph)   \(copied.name) · \(copied.code)", systemImage: "checkmark")
                            .lineLimit(1)
                    }
                }
                if matches.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 40), spacing: 6)], spacing: 6) {
                        ForEach(matches) { symbol in
                            Button {
                                copied = Q.copy(symbol.glyph) ? symbol : nil
                            } label: {
                                Group {
                                    if copied?.id == symbol.id {
                                        Image(systemName: "checkmark").foregroundStyle(.tint)
                                    } else {
                                        Text(symbol.glyph).font(.system(size: 21)).lineLimit(1).minimumScaleFactor(0.6)
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: 34)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background(.primary.opacity(contrast == .increased ? 0.16 : 0.055),
                                        in: RoundedRectangle(cornerRadius: 7))
                            .help("\(symbol.name) · \(symbol.code)")
                            .accessibilityLabel("Copy \(symbol.name)")
                        }
                    }
                }
            } else {
                ProgressView("Loading symbols…")
            }
        }
        .task(id: [query, group]) {
            let results = await UtilitySymbol.search(query, group: group)
            if !Task.isCancelled { matches = results }
        }
        .task(id: copied?.id) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = nil }
        }
    }
}

private struct UtilityQRPanel: View {
    @Environment(\.displayScale) private var displayScale
    // SwiftUI treats canonically equivalent String values as equal. Keep
    // exact byte identity in state so these edits invalidate the preview.
    @State private var input = QEditorBuffer()
    @State private var code: UtilityQR?
    @State private var error: String?
    @State private var copied = false
    @State private var saveJob: Task<Void, Never>?
    private var saving: Bool { saveJob != nil }
    @State private var saved: URL?
    @State private var enlarged = false

    private func preview(_ code: UtilityQR) -> some View {
        let image = Image(decorative: code.image, scale: 1)
            .interpolation(.none)
            .resizable()
            .scaledToFit()
        let side = code.previewSide(maximum: 188, displayScale: displayScale)
        let inset = floor((188 - side) * displayScale / 2) / displayScale
        return Button {
            enlarged = true
        } label: {
            VStack(spacing: 8) {
                image.frame(width: side, height: side)
                    .offset(x: inset, y: inset)
                    .frame(width: 188, height: 188, alignment: .topLeading)
                    .background(.white)
                Label("Enlarge", systemImage: "arrow.up.left.and.arrow.down.right")
                    .foregroundStyle(.tint)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Enlarge QR code")
        .popover(isPresented: $enlarged) {
            let side = code.previewSide(maximum: 555, displayScale: displayScale)
            VStack(spacing: 12) {
                image.frame(width: side, height: side)
                HStack {
                    Text(verbatim: "\(code.image.width) × \(code.image.height) px")
                        .foregroundStyle(MacInk.hint)
                    Spacer()
                    Button("Done") { enlarged = false }.keyboardShortcut(.cancelAction)
                }
                .frame(width: side)
            }
            .padding(14)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                HStack(alignment: .center, spacing: 20) {
                    VStack(alignment: .leading, spacing: 10) {
                        UtilityEditor(title: String(localized: "Link or text"), text: $input.text)
                        if code?.compactNeedsZoom(displayScale: displayScale) == true {
                            Label("Long text makes a dense code. Enlarge it to scan, or shorten the text.", systemImage: "viewfinder")
                                .font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                        Text("Your text stays on this Mac.").foregroundStyle(MacInk.hint)
                    }
                    .disabled(saving)
                    if let code {
                        preview(code)
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "qrcode")
                                .font(.system(size: 58))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                                .frame(width: 188, height: 188)
                                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                            Text("Preview").foregroundStyle(MacInk.hint)
                        }
                    }
                }
                .padding(10)
            }
            HStack {
                Button(saving ? "Saving…" : "Save PNG", systemImage: "square.and.arrow.down") {
                    guard let code, !saving else { return }
                    saveJob = QFileJobs.start {
                        defer { saveJob = nil }
                        saved = nil
                        error = nil
                        do { saved = try await code.save() }
                        catch { if !Task.isCancelled { self.error = error.localizedDescription } }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(code == nil)
                Button(copied ? "Copied" : "Copy image", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    guard let code else { return }
                    let board = NSPasteboard.general
                    board.clearContents()
                    copied = board.setData(code.png, forType: .png)
                    error = copied ? nil : String(localized: "Could not copy the image.")
                }
                .disabled(code == nil)
                Button("Clear") { input.text = "" }.disabled(input.text.isEmpty)
            }
            .disabled(saving)
            .controlSize(.large)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(MacInk.hint)
            }
            if let saved { ResultFile(url: saved) }
        }
        .task(id: input) {
            enlarged = false
            code = nil
            error = nil
            copied = false
            saved = nil
            guard !input.text.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(160))
                let result = try await UtilityQR.render(input.text)
                try Task.checkCancellation()
                code = result
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .fileOperation(.exporting, task: $saveJob)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
    }
}
