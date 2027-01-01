import SwiftUI
import UniformTypeIdentifiers

struct PaperPanel: View {
    let id: String
    private typealias ReadingMode = PaperOptions.ReadingMode
    @State private var files = [URL]()
    @State private var expanded = false
    @State private var action: PaperAction = .convert
    @State private var options = PaperOptions()
    @State private var job: Task<Void, Never>?
    @State private var status = ""
    @State private var errors = [String]()
    @State private var outputs = [URL]()
    @State private var targeted = false

    private var canCombineImages: Bool {
        action == .convert && files.count > 1 && files.allSatisfy(PaperAction.isImage)
    }

    private var combinesFiles: Bool {
        action == .merge || (canCombineImages && options.combineImages)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Button {
                            Q.pickFiles(PaperAction.types, multiple: true) { add($0) }
                        } label: {
                            Label(QLanguage.label(files.isEmpty ? "Choose files…" : "Add files…"), systemImage: "plus")
                        }
                        if !files.isEmpty {
                            Text("\(files.count) selected").foregroundStyle(MacInk.hint)
                            Spacer()
                            Button("Clear") { replaceFiles([]) }
                        }
                    }
                    if files.isEmpty {
                        Text("Drop PDFs, images, Word, Excel, PowerPoint or OpenDocument files here.")
                            .foregroundStyle(MacInk.hint)
                    } else {
                        ForEach(files.prefix(expanded ? files.count : 5), id: \.self) { file in
                            sourceRow(file)
                        }
                        if files.count > 5 {
                            Button {
                                expanded.toggle()
                            } label: {
                                Text(expanded ? String(localized: "Show fewer") : String(localized: "Show all \(files.count) files"))
                            }
                            .buttonStyle(.link)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(targeted ? Color.accentColor : .clear, lineWidth: 2))
            .dropDestination(for: URL.self) { urls, _ in
                guard job == nil else { return false }
                add(urls)
                return urls.contains(where: PaperAction.accepts)
            } isTargeted: { targeted = $0 }
            .disabled(job != nil)

            VStack(alignment: .leading, spacing: 10) {
                Picker("Action", selection: $action) {
                    ForEach(PaperAction.available(files), id: \.self) { item in
                        Text(QLanguage.label(item.rawValue)).tag(item)
                    }
                }
                .onChange(of: action) {
                    options.readOnlyForms = false
                    options.combineImages = false
                    resetResults()
                }
                if (action == .convert || action == .merge), files.contains(where: PaperAction.isImage) {
                    if canCombineImages {
                        Toggle("Combine images into one PDF", isOn: $options.combineImages)
                    }
                    Picker("Page size", selection: $options.pageSize) {
                        ForEach(PaperOptions.PageSize.allCases, id: \.self) { size in
                            Text(QLanguage.label(size.rawValue)).tag(size)
                        }
                    }
                    Picker("Orientation", selection: $options.orientation) {
                        ForEach(PaperOptions.Orientation.allCases, id: \.self) { orientation in
                            Text(QLanguage.label(orientation.rawValue)).tag(orientation)
                        }
                    }
                    Text("Choose the page size and orientation for images. Existing PDF and document pages keep their size.")
                        .foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
                }
                if action == .compress {
                    HStack {
                        Text("Image resolution")
                        Slider(value: Binding(get: { Double(options.dpi) }, set: { options.dpi = Int($0.rounded()) }),
                               in: 72...300, step: 1)
                        Text(verbatim: "\(options.dpi) DPI").monospacedDigit()
                    }
                    Text("Lower DPI usually makes a smaller file with less image detail.")
                        .foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
                }
                if action == .pages {
                    Picker("Format", selection: $options.jpeg) {
                        Text("PNG").tag(false)
                        Text("JPEG").tag(true)
                    }
                    .pickerStyle(.segmented).frame(maxWidth: 240)
                }
                if action == .text {
                    Picker("Reading mode", selection: $options.reading) {
                        Text(QLanguage.label(ReadingMode.automatic.rawValue)).tag(ReadingMode.automatic)
                        if files.contains(where: { $0.pathExtension.lowercased() == "pdf" }) {
                            Text(QLanguage.label(ReadingMode.ocr.rawValue)).tag(ReadingMode.ocr)
                        }
                        Text(QLanguage.label(ReadingMode.table.rawValue)).tag(ReadingMode.table)
                    }
                }
                if action == .merge && files.contains(where: { $0.pathExtension.lowercased() == "pdf" }) {
                    Toggle("Make PDF forms read-only", isOn: $options.readOnlyForms)
                    if options.readOnlyForms {
                        Text("Fields and annotations in form documents become permanent in the merged copy.")
                            .foregroundStyle(MacInk.hint)
                    }
                }
                Text(action == .text ? options.reading.hint : action.hint)
                    .foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
                if action == .text && QVisionText.translated {
                    Text(QVisionText.translationHint).font(.callout).foregroundStyle(MacInk.hint)
                }
                if files.contains(where: { PaperAction.office.contains($0.pathExtension.lowercased()) }),
                   Q.executable("soffice") == nil {
                    if files.contains(where: { PaperAction.needsOffice.contains($0.pathExtension.lowercased()) }) {
                        Label("Spreadsheets and presentations require LibreOffice in Applications.",
                              systemImage: "exclamationmark.triangle").foregroundStyle(MacInk.warning)
                    }
                    if files.contains(where: { PaperAction.wordTypes[$0.pathExtension.lowercased()] != nil }) {
                        Label("Word, RTF and ODT use a simple text layout. Install LibreOffice for pictures, tables and complex formatting.",
                              systemImage: "info.circle").foregroundStyle(MacInk.hint)
                    }
                }
            }
            .disabled(job != nil)

            HStack(spacing: 12) {
                if let job {
                    ProgressView().controlSize(.small)
                    Text(status).lineLimit(1).truncationMode(.middle).foregroundStyle(MacInk.hint)
                    Spacer()
                    Button("Cancel") {
                        status = String(localized: "Cancelling…")
                        job.cancel()
                    }.disabled(job.isCancelled)
                } else {
                    Button { start() } label: { Text(QLanguage.label(action.rawValue)) }
                        .buttonStyle(.borderedProminent)
                        .disabled(files.isEmpty || (action == .merge && files.count < 2))
                    if !status.isEmpty { Text(status).foregroundStyle(MacInk.hint) }
                }
            }
            ForEach(errors.indices, id: \.self) { index in
                Label(errors[index], systemImage: "exclamationmark.triangle")
                    .foregroundStyle(MacInk.warning).textSelection(.enabled)
            }
            ForEach(outputs, id: \.self) { url in ResultFile(url: url) }
        }
        .onChange(of: options) { resetResults() }
        .fileOperation(.exporting, task: $job)
    }

    private func sourceRow(_ file: URL) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc").foregroundStyle(MacInk.hint)
            Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle).help(file.path)
            Spacer(minLength: 4)
            if combinesFiles, let i = files.firstIndex(of: file) {
                Button { move(i, by: -1) } label: { Image(systemName: "chevron.up") }
                    .disabled(i == 0).accessibilityLabel(String(localized: "Move \(file.lastPathComponent) up"))
                Button { move(i, by: 1) } label: { Image(systemName: "chevron.down") }
                    .disabled(i + 1 == files.count).accessibilityLabel(String(localized: "Move \(file.lastPathComponent) down"))
            }
            Button { replaceFiles(files.filter { $0 != file }) } label: { Image(systemName: "xmark.circle") }
                .accessibilityLabel(String(localized: "Remove \(file.lastPathComponent)"))
        }
        .buttonStyle(.borderless)
    }

    private func move(_ index: Int, by offset: Int) {
        guard files.indices.contains(index), files.indices.contains(index + offset) else { return }
        files.swapAt(index, index + offset)
        resetResults()
    }

    private func resetResults() {
        outputs.removeAll()
        errors.removeAll()
        status = ""
    }

    private func add(_ urls: [URL]) {
        guard job == nil, !urls.isEmpty else { return }
        var seen = Set(files)
        let accepted = urls.filter { PaperAction.accepts($0) && seen.insert($0).inserted }
        if !accepted.isEmpty { replaceFiles(files + accepted) }
        if urls.contains(where: { !PaperAction.accepts($0) }) {
            errors.append(String(localized: "Skipped unsupported items. Choose documents or images."))
        }
    }

    private func replaceFiles(_ newFiles: [URL]) {
        resetResults()
        options.readOnlyForms = false
        files = newFiles
        if newFiles.count < 2 || !newFiles.allSatisfy(PaperAction.isImage) {
            options.combineImages = false
        }
        if options.reading == .ocr && !files.contains(where: { $0.pathExtension.lowercased() == "pdf" }) {
            options.reading = .automatic
        }
        if files.count <= 5 { expanded = false }
        let choices = PaperAction.available(files)
        if files.isEmpty || !choices.contains(action) { action = choices.first ?? .convert }
    }

    private func start() {
        guard job == nil, !files.isEmpty else { return }
        resetResults()
        let batches = combinesFiles ? [files] : files.map { [$0] }
        let engine = PaperEngine()
        let settings = options
        job = QFileJobs.start {
            defer { job = nil }
            for (index, batch) in batches.enumerated() {
                guard let first = batch.first, !Task.isCancelled else { break }
                let prefix = batches.count > 1 ? String(localized: "\(index + 1) of \(batches.count)") + " · " : ""
                status = prefix + first.lastPathComponent
                do {
                    let result = try await engine.export(batch, action: action, options: settings) {
                        if !Task.isCancelled { status = prefix + $0 }
                    }
                    outputs.append(result)
                } catch {
                    if Task.isCancelled { break }
                    let name = combinesFiles ? "" : first.lastPathComponent + " — "
                    errors.append(name + error.localizedDescription)
                }
            }
            if Task.isCancelled && outputs.count < batches.count {
                status = outputs.isEmpty ? String(localized: "Cancelled")
                    : String(localized: "Cancelled · \(outputs.count) of \(batches.count) saved")
            }
            else if batches.count > 1 { status = String(localized: "\(outputs.count) of \(batches.count) saved") }
            else if action != .compress || outputs.isEmpty { status = "" }
        }
    }
}
