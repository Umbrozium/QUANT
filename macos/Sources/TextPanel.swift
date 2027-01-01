import AppKit
import SwiftUI

private actor QTextWorker {
    func sections(_ text: String) throws -> QTextOutput? { try QTextOutput.sectionsForEditing(text) }
    func apply(_ pages: QTextOutput, _ edits: [Int: String]) throws -> String { try pages.applying(edits) }

    func run(_ request: QTextRequest) throws -> QTextOutput { try QTextOutput(request.convert()) }
}

struct TextPanel: View {
    private var operation: QTextOperation? { request.operation }
    @State private var request: QTextRequest
    @State private var worker = QTextWorker()
    @State private var result: QTextOutput?
    @State private var page = 0
    @State private var error: String?
    @State private var busy = false
    @State private var pasteError: String?
    @State private var fullInput = false
    @State private var preparingEdit = false
    @State private var draft: QTextOutput?
    @State private var revealPassword = false

    init(id: String) {
        let input = QTextOperation(rawValue: id) == .epoch ? String(Int(Date().timeIntervalSince1970)) : ""
        _request = State(initialValue: QTextRequest(id, input))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    if let draft {
                        QTextSectionEditor(document: draft, worker: worker) { updated in
                            if let updated { replaceInput(updated) }
                            self.draft = nil
                        }
                    } else {
                        let modes = operation?.modes ?? []
                        if !modes.isEmpty {
                            Picker(operation == .epoch ? "Timestamp unit" : "Operation", selection: $request.mode) {
                                ForEach(modes, id: \.self) { mode in
                                    Text(mode == .format ? String(localized: "Pretty print") : QLanguage.label(mode.rawValue)).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                        }
                        if request.generator { generator } else { editor }
                    }
                }
                .padding(10)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(MacInk.problem)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let result {
                resultBox(result).disabled(busy || draft != nil)
            } else if busy {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: preparingEdit) { [input = request.input] in
            guard preparingEdit else { return }
            defer { preparingEdit = false }
            do {
                let sections = try await worker.sections(input)
                try Task.checkCancellation()
                guard QEditorBuffer.sameBytes(input, request.input) else { return }
                draft = sections
                fullInput = sections == nil
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
        .task(id: request) { [request] in
            pasteError = nil
            revealPassword = false
            error = nil
            guard request.generator ? request.generation > 0 : (operation == .count || !request.input.isEmpty) else {
                result = nil
                busy = false
                return
            }
            let coalesceEdits = busy && request.input.utf8.count > 16_384
            busy = true
            do {
                if coalesceEdits { try await Task.sleep(for: .milliseconds(75)) }
                let value = try await worker.run(request)
                try Task.checkCancellation()
                page = 0
                result = value
            } catch {
                if Task.isCancelled { return }
                result = nil
                self.error = error.localizedDescription
            }
            busy = false
        }
    }

    private func replaceInput(_ text: String) {
        fullInput = false
        pasteError = nil
        request.input = text
    }

    @ViewBuilder private var editor: some View {
        let largeInput = operation != .epoch && QTextOutput.needsPreview(request.input)
        let preview = largeInput && !fullInput
        HStack {
            Text(operation == .epoch ? "Timestamp or date" : (preview ? "Input preview" : "Input")).font(.headline)
            Spacer()
            if largeInput {
                Button(fullInput ? "Show preview" : "Edit input…", systemImage: fullInput ? "eye" : "pencil") {
                    if fullInput { fullInput = false } else { preparingEdit = true }
                }
                .disabled(preparingEdit)
            }
            if operation == .epoch {
                Button("Now", systemImage: "clock") {
                    let scale = request.mode == .milliseconds ? 1_000.0 : 1.0
                    replaceInput(String(Int64(Date().timeIntervalSince1970 * scale)))
                }
            }
            Button("Paste", systemImage: "doc.on.clipboard") {
                do {
                    let data = NSPasteboard.general.data(forType: .string)
                    replaceInput(try QEditorBuffer.clipboardText(from: data))
                } catch { pasteError = error.localizedDescription }
            }
            .help("Replace the input with text from the clipboard")
            Button("Clear") { replaceInput("") }
            .disabled(request.input.isEmpty && pasteError == nil)
        }
        if operation == .epoch {
            TextField("Unix time or 2026-01-01T12:00:00Z", text: $request.input)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .controlSize(.large)
        } else {
            QTextEditor(text: Binding(get: { request.input }, set: { text in
                // Keep the live editor open during incremental typing.
                fullInput = abs(text.utf8.count - request.input.utf8.count) < 4_096
                request.input = text
            }), editable: true, preview: preview)
                .frame(height: operation == .count ? 205 : 135)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                .overlay(alignment: .topLeading) {
                    if request.input.isEmpty {
                        Text(operation == .json ? "Type or paste JSON…" : "Type or paste text…")
                            .foregroundStyle(MacInk.hint)
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .allowsHitTesting(false)
                    }
                }
            if preview {
                Text("Showing the beginning of the text. All \(request.input.utf8.count) bytes are included.")
                    .foregroundStyle(MacInk.hint)
            }
        }
        if let pasteError {
            Text(pasteError).foregroundStyle(MacInk.hint)
        } else if let hint {
            Text(hint).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var hint: String? {
        switch operation {
        case .count:
            String(localized: "Characters count Unicode code points, including spaces and line endings.")
        case .epoch where request.mode == .auto:
            String(localized: "Auto uses milliseconds for more than 10 digits before the decimal point. Include a time zone with ISO 8601 dates.")
        case .epoch:
            String(localized: "Use a decimal point for fractions. Include a time zone with ISO 8601 dates.")
        case .lines:
            String(localized: "All modes trim whitespace and remove blank lines. Unique keeps the first copy.")
        case .urlencode:
            String(localized: "Enter a URL component. Spaces use %20. Decoding keeps plus signs intact.")
        case .b64 where request.mode == .decode:
            String(localized: "Line breaks and whitespace in Base64 are ignored.")
        case .json:
            String(localized: "Formatting preserves key order and number precision.")
        default: nil
        }
    }

    @ViewBuilder private var generator: some View {
        let title = QLanguage.label(operation == .password ? "Length" : "Count")
        HStack(spacing: 12) {
            Text(title).font(.headline)
            Slider(value: Binding(get: { Double(request.amount) }, set: { request.amount = Int($0.rounded()) }),
                   in: Double(request.range.lowerBound)...Double(request.range.upperBound), step: 1)
                .accessibilityLabel(title)
                .accessibilityValue(String(request.amount))
            Text(String(request.amount)).monospacedDigit().frame(minWidth: 30, alignment: .trailing)
            Stepper(title, value: $request.amount, in: request.range).labelsHidden()
        }
        Text(operation == .password ? "Uses upper and lower case letters and digits 2–9. Omits easily confused characters."
                              : "Generates random version 4 UUIDs, one per line.")
            .foregroundStyle(MacInk.hint)
        HStack {
            Button("Generate", systemImage: "arrow.triangle.2.circlepath") { request.generation += 1 }
                .buttonStyle(.borderedProminent)
            Button("Clear") { request.generation = 0 }
                .disabled(request.generation == 0)
            Spacer()
        }
    }

    private func resultBox(_ output: QTextOutput) -> some View {
        let value = output.value
        return GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Result").font(.headline)
                    if busy { ProgressView().controlSize(.small) }
                    Spacer()
                    if operation == .password {
                        Button(revealPassword ? "Hide" : "Show", systemImage: revealPassword ? "eye.slash" : "eye") {
                            revealPassword.toggle()
                        }
                    } else if operation == .urlencode || operation == .b64 {
                        Button("Reverse", systemImage: "arrow.up.arrow.down") {
                            replaceInput(value.string)
                            request.mode = request.mode == .decode ? .encode : .decode
                        }
                        .help("Use the result as input and switch direction")
                        .disabled(value.string.isEmpty)
                    } else if case .text = value, !request.generator {
                        Button("Use as input", systemImage: "arrow.up") { replaceInput(value.string) }
                            .disabled(value.string.isEmpty)
                    }
                    let full = output.pageCount > 1 || output.shortened(on: page)
                    QCopyButton(text: value.string, title: full ? String(localized: "Copy all") : String(localized: "Copy"),
                                hint: full ? String(localized: "Copy full result") : String(localized: "Copy result"))
                        .buttonStyle(.borderedProminent)
                }
                switch value {
                case let .count(characters, words, lines):
                    HStack {
                        metric("Characters", characters)
                        Divider()
                        metric("Words", words)
                        Divider()
                        metric("Lines", lines)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                case let .time(local, utc, seconds, milliseconds):
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                        timeRow("Local time", local)
                        timeRow("UTC", utc)
                        timeRow("Whole seconds", String(seconds))
                        timeRow("Whole milliseconds", String(milliseconds))
                    }
                case let .text(text):
                    if operation == .password {
                        if revealPassword {
                            Text(verbatim: text).font(.title3.monospaced()).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true).privacySensitive()
                        } else {
                            Text("••••••••••••••••").font(.title3.monospaced()).accessibilityLabel("Password hidden")
                        }
                    } else if text.isEmpty {
                        Text("The result is empty.").foregroundStyle(MacInk.hint)
                    } else {
                        QTextEditor(text: .constant(output.text(on: page)), editable: false)
                            .id(page)
                            .frame(height: operation == .uuid && request.amount == 1 ? 36 : 160)
                            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                        if output.shortened(on: page) {
                            Text("Some characters are too large to preview. Copy all includes the entire result.")
                                .foregroundStyle(MacInk.hint)
                        }
                        if output.pageCount > 1 {
                            HStack {
                                QTextPages(page: $page, count: output.pageCount, input: false)
                                Spacer()
                                Text("Actions use the full result.").foregroundStyle(MacInk.hint)
                            }
                            .labelStyle(.iconOnly)
                        }
                    }
                }
            }
            .padding(10)
        }
    }

    private func metric(_ name: String, _ amount: Int) -> some View {
        VStack(spacing: 4) {
            Text(amount, format: .number).font(.title.monospacedDigit().weight(.medium))
            Text(QLanguage.label(name)).foregroundStyle(MacInk.hint)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func timeRow(_ title: String, _ text: String) -> some View {
        let label = QLanguage.label(title)
        return GridRow {
            Text(label).foregroundStyle(MacInk.hint)
            Text(verbatim: text).font(.body.monospaced()).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            QCopyButton(text: text, title: String(localized: "Copy \(label)")).labelStyle(.iconOnly)
        }
    }
}

private struct QTextPages: View {
    @Binding var page: Int
    let count: Int
    let input: Bool

    var body: some View {
        Group {
            Text("Page \(page + 1) of \(count)").monospacedDigit()
            Button("Previous page", systemImage: "chevron.left") { page -= 1 }
                .disabled(page == 0)
            Slider(value: Binding(get: { Double(page) }, set: { page = Int($0.rounded()) }),
                   in: 0...Double(count - 1), step: 1)
                .accessibilityLabel(input ? "Input page" : "Result page")
                .accessibilityValue(String(page + 1))
                .frame(maxWidth: 140)
            Button("Next page", systemImage: "chevron.right") { page += 1 }
                .disabled(page + 1 >= count)
        }
        .labelStyle(.iconOnly)
    }
}

/// Isolate drafts from conversion until Apply. Returning to a page restores
/// its edits, and Cancel always returns to the original input.
private struct QTextSectionEditor: View {
    let document: QTextOutput
    let worker: QTextWorker
    let finish: (String?) -> Void
    @State private var page = 0
    @State private var edits: [Int: String] = [:]
    @State private var applying = false

    var body: some View {
        section.disabled(applying)
    }

    @ViewBuilder private var section: some View {
        let index = page
        let text = Binding(get: { edits[index] ?? document.text(on: index) }, set: { edits[index] = $0 })
        let hidden = document.shortened(on: index)
        let largeEdit = edits[index].map(QTextOutput.needsPreview) ?? false
        HStack {
            Text("Edit input").font(.headline)
            Spacer()
            if document.pageCount > 1 { QTextPages(page: $page, count: document.pageCount, input: true) }
        }
        QTextEditor(text: text, editable: true, preview: hidden || largeEdit)
            .id(index)
            .frame(height: 180)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        if hidden {
            Text("This character is too large to edit. It will be kept in the text.")
        } else if largeEdit {
            Text("This edit is too large to display. Apply to split it into pages.")
        } else {
            Text("Changes on all pages stay here until you apply them.").foregroundStyle(MacInk.hint)
        }
        HStack {
            Button("Restore page") { edits[index] = nil }.disabled(edits[index] == nil)
            Spacer()
            Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
            Button("Apply") { applying = true }.disabled(edits.isEmpty).buttonStyle(.borderedProminent)
        }
        .task(id: applying) {
            guard applying else { return }
            defer { applying = false }
            // The only throwing operation during assembly is cancellation.
            if let updated = try? await worker.apply(document, edits), !Task.isCancelled { finish(updated) }
        }
    }
}

private struct QTextEditor: View {
    @Binding var text: String
    let editable: Bool
    var preview = false

    var body: some View {
        QPlainEditor(title: QLanguage.label(editable ? "Input" : "Result"),
                     text: preview ? .constant(QTextOutput.preview(text)) : $text,
                     editable: editable && !preview, monospaced: true)
    }
}
