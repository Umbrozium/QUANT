import SwiftUI

private func qfSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private func qfCount(_ count: Int, group: Bool = false) -> String {
    if group {
        return count == 1 ? String(localized: "\(count) group") : String(localized: "\(count) groups")
    }
    return count == 1 ? String(localized: "\(count) file") : String(localized: "\(count) files")
}

// MARK: - Panel lifecycle

private struct QFConfirmation: Identifiable {
    let batch: QFBatch
    let undo: Bool
    var id: UUID { batch.id }
}

private enum QFOutput {
    case map(QFTree)
    case copies(QFDuplicates)
    case preview(QFPreview)
    case report(QFMoveReport)
}

private enum QFRequest {
    case map(URL, Bool, Bool)
    case copies(URL, Bool, Bool)
    case preview(URL, [QFRule])
    case apply(QFConfirmation)

    func run(_ progress: QFProgress) async throws -> QFOutput {
        try Task.checkCancellation()
        switch self {
        case let .map(root, hidden, onDisk):
            return .map(try QFTree.scan(root, hidden: hidden, onDisk: onDisk, progress: progress))
        case let .copies(root, hidden, similar):
            return .copies(try await QFDuplicates.scan(root, hidden: hidden, similar: similar, progress: progress))
        case let .preview(root, rules):
            return .preview(try QFSorter.preview(root, rules: rules, progress: progress))
        case .apply(let action):
            return .report(try await QFHistory.shared.apply(action.batch, undo: action.undo, progress: progress))
        }
    }
}

@MainActor private final class QFWorker: ObservableObject {
    @Published var output: QFOutput?
    @Published var error: String?
    @Published var status: String?
    @Published var history = [QFBatch]()
    @Published private(set) var forgetting = false
    private var running: Task<Void, Never>?
    private var token: UUID?
    private(set) var moving = false

    func refreshHistory() async {
        do { history = try await QFHistory.shared.load() }
        catch { self.error = error.localizedDescription }
    }

    func clear() {
        output = nil
        error = nil
    }

    func forgetHistory(_ confirmed: [QFBatch]) {
        guard running == nil, !forgetting else { return }
        forgetting = true
        error = nil
        Task {
            defer { forgetting = false }
            do {
                try await QFHistory.shared.forget(confirmed)
                history = try await QFHistory.shared.load()
            } catch {
                self.error = error.localizedDescription
                await refreshHistory()
            }
        }
    }

    func start(_ request: QFRequest) {
        guard running == nil, !forgetting else { return }
        clear()
        if case .apply = request { moving = true }
        let current = UUID()
        token = current
        status = String(localized: "Preparing…")
        let gate = QFProgressGate()
        let progress: QFProgress = { [weak self] text in
            guard gate.accepts(text) else { return }
            Task { @MainActor in
                guard let self, self.token == current, self.running?.isCancelled == false else { return }
                self.status = text
            }
        }
        running = QFileJobs.start { [weak self] in
            do {
                let output = try await request.run(progress)
                await self?.finish(output, error: nil)
            } catch is CancellationError {
                await self?.finish(nil, error: nil)
            } catch {
                await self?.finish(nil, error: error.localizedDescription)
            }
        }
    }

    private func finish(_ result: QFOutput?, error message: String?) async {
        token = nil
        // A result may already be queued on the main actor when Cancel is
        // clicked. Discard stale scans, but always show any completed moves.
        if case .report = result {
            output = result
            await refreshHistory()
        } else if running?.isCancelled != true {
            output = result
            error = message
        }
        moving = false
        status = nil
        running = nil
    }

    func stop() {
        guard let running else { return }
        moving = false
        running.cancel()
        status = String(localized: "Stopping…")
    }
}

struct FilesPanel: View {
    let id: String
    @StateObject private var worker = QFWorker()
    @State private var folder: URL?
    @State private var hidden = false
    @State private var onDisk = false
    @State private var similar = false
    @State private var book = QFRuleBook()
    @State private var showRules = false
    @State private var unreadableBook = false
    @State private var resetProfiles = false
    @State private var pending: QFConfirmation?
    @AppStorage("sorterRules") private var ruleData = Data()
    @AppStorage("sorterProfiles") private var profileData = Data()

    private var action: String {
        switch id {
        case "disk": return String(localized: "Scan folder")
        case "duplicate": return String(localized: "Compare files")
        default: return String(localized: "Preview moves")
        }
    }

    private var explanation: String {
        switch id {
        case "disk":
            if onDisk {
                return String(localized: "Size on disk uses allocated file size when available and falls back to logical size. Scans may take longer. APFS clones and hard links can share storage, so totals may count shared blocks more than once.")
            }
            return String(localized: "Explore logical file sizes, including subfolders. The scan skips symbolic links, cloud placeholders and other volumes.")
        case "duplicate":
            return String(localized: "Exact copies have matching sizes and SHA-256 hashes. The scan skips empty files, packages, links and cloud placeholders.")
        default:
            return String(localized: "Preview where visible files will go. Sorting leaves subfolders, links and unfinished downloads alone.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Button("Choose folder…", systemImage: "folder") {
                        Q.pickFolder { url in
                            folder = url
                            worker.clear()
                        }
                    }
                    if let folder {
                        Text(folder.path).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(MacInk.hint).textSelection(.enabled).help(folder.path)
                    }
                    Spacer(minLength: 0)
                    Button(action) { scan() }
                        .buttonStyle(.borderedProminent).disabled(folder == nil || (id == "sorter" && unreadableBook))
                }
                Text(explanation).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
                if id == "sorter" {
                    if unreadableBook {
                        Label("Could not read the saved sorting profiles.", systemImage: "exclamationmark.triangle")
                        Button("Reset profiles…") { resetProfiles = true }
                            .confirmationDialog("Replace saved sorting profiles with the defaults?",
                                                isPresented: $resetProfiles) {
                                Button("Reset profiles", role: .destructive) { saveBook(QFRuleBook()) }
                            }
                    } else {
                        QFRuleEditor(book: Binding(get: { book }, set: { saveBook($0) }), expanded: $showRules)
                    }
                } else {
                    HStack(spacing: 22) {
                        Toggle("Include hidden items", isOn: $hidden)
                        if id == "disk" {
                            Toggle("Size on disk", isOn: $onDisk)
                        }
                        if id == "duplicate" {
                            Toggle("Find similar photos and videos", isOn: $similar)
                        }
                    }
                    if id == "duplicate" && similar {
                        Text("Visual matches are approximate. QUANT compares thumbnails or three video frames. MKV, AVI and WebM may need FFmpeg.")
                            .font(.callout).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .disabled(worker.status != nil || worker.forgetting)

            if let status = worker.status {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(status).monospacedDigit()
                    Spacer()
                    Button("Cancel") { worker.stop() }
                }
            }
            if let error = worker.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(MacInk.warning).textSelection(.enabled)
            }
            switch worker.output {
            case .map(let tree): QFMapView(tree: tree).id(tree.id)
            case .copies(let result): QFCopyResults(result: result).id(result.id)
            case .preview(let preview):
                QFSelectionView(preview: preview) { pending = QFConfirmation(batch: $0, undo: false) }
                    .id(preview.batch.id)
            case .report(let report): QFReportView(report: report)
            case nil: EmptyView()
            }
            if id == "sorter", !worker.history.isEmpty, worker.status == nil {
                QFHistoryView(batches: worker.history,
                              confirm: { pending = QFConfirmation(batch: $0, undo: true) },
                              forget: { worker.forgetHistory($0) })
                    .disabled(worker.forgetting)
            }
        }
        .onChange(of: hidden) { worker.clear() }
        .onChange(of: onDisk) { worker.clear() }
        .onChange(of: similar) { worker.clear() }
        .task {
            if id == "sorter" {
                do {
                    book = try QFRuleBook.load(profileData, legacy: ruleData)
                    unreadableBook = false
                } catch { unreadableBook = true }
                await worker.refreshHistory()
            }
        }
        .activeWork(.moving, when: worker.moving)
        .onDisappear { worker.stop() }
        .alert(item: $pending) { operation in
            let count = operation.batch.moves.count
            let verb = operation.undo ? String(localized: "Restore") : String(localized: "Move")
            let title: String
            if operation.undo {
                title = count == 1 ? String(localized: "Restore \(count) file?") : String(localized: "Restore \(count) files?")
            } else {
                title = count == 1 ? String(localized: "Move \(count) file?") : String(localized: "Move \(count) files?")
            }
            let detail = operation.undo
                ? String(localized: "Restore files to their original folder. Empty folders will remain. Changed files and occupied destinations will be skipped.")
                : String(localized: "Create missing subfolders and save an undo record on this Mac. Changed files and occupied destinations will be skipped.")
            return Alert(
                title: Text(verbatim: title),
                message: Text(verbatim: "\(operation.batch.root.path)\n\n\(detail)"),
                primaryButton: .default(Text(verbatim: verb)) { worker.start(.apply(operation)) },
                secondaryButton: .cancel()
            )
        }
    }

    private func saveBook(_ update: QFRuleBook) {
        guard let data = try? JSONEncoder().encode(update) else {
            worker.error = String(localized: "Could not save your sorting profiles.")
            return
        }
        worker.clear()
        profileData = data
        book = update
        unreadableBook = false
    }

    private func scan() {
        guard let folder else { return }
        switch id {
        case "disk": worker.start(.map(folder, hidden, onDisk))
        case "duplicate": worker.start(.copies(folder, hidden, similar))
        default:
            guard !unreadableBook else { return }
            // Keep the new result just below the action, even after editing
            // a long profile. Reopening its rules keeps the selection intact.
            showRules = false
            worker.start(.preview(folder, book.rules))
        }
    }
}

// MARK: - Shared result controls

private struct QFPage<Content: View>: View {
    let count: Int
    var size = 12
    @ViewBuilder let content: (Int) -> Content
    @State private var page = 1

    var body: some View {
        let window = QFPageWindow(count: count, size: size, page: page)
        VStack(alignment: .leading, spacing: 8) {
            if count > size {
                HStack(spacing: 10) {
                    Text("\(window.range.lowerBound + 1)–\(window.range.upperBound) of \(count)")
                        .monospacedDigit().foregroundStyle(MacInk.hint)
                    Spacer()
                    Button("First page", systemImage: "chevron.left.2") { page = 1 }
                        .disabled(window.page == 1).help("First page")
                    Button("Previous page", systemImage: "chevron.left") { page = window.page - 1 }
                        .disabled(window.page == 1).help("Previous page")
                    TextField("Page", value: Binding(get: { window.page }, set: {
                        page = min(max(1, $0), window.pages)
                    }), format: .number.grouping(.never))
                    .frame(width: 50).multilineTextAlignment(.center).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Go to page").help("Enter a page number")
                    Text("of \(window.pages)").monospacedDigit().foregroundStyle(MacInk.hint)
                    Button("Next page", systemImage: "chevron.right") { page = window.page + 1 }
                        .disabled(window.page == window.pages).help("Next page")
                    Button("Last page", systemImage: "chevron.right.2") { page = window.pages }
                        .disabled(window.page == window.pages).help("Last page")
                }
                .labelStyle(.iconOnly)
                .controlSize(.small)
            }
            ForEach(window.range, id: \.self) { index in content(index) }
        }
    }
}

private struct QFPathRow: View {
    let url: URL
    let bytes: Int64
    var showParent = true
    var enter: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Button {
                if let enter { enter() } else { Q.reveal(url) }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: enter == nil ? "doc" : "folder.fill")
                        .foregroundStyle(enter == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                        .frame(width: 19)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        if showParent {
                            Text(url.deletingLastPathComponent().path).lineLimit(1)
                                .truncationMode(.middle).font(.caption).foregroundStyle(MacInk.hint)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(url.path)
            Text(qfSize(bytes)).foregroundStyle(MacInk.hint).monospacedDigit().fixedSize()
            QCopyButton(text: url.path, title: String(localized: "Copy path"))
                .labelStyle(.iconOnly).help("Copy path")
            Button("Show in Finder", systemImage: "folder") { Q.reveal(url) }
                .labelStyle(.iconOnly).help("Show in Finder")
        }
        .controlSize(.small)
    }
}

// MARK: - Interactive disk map

private struct QFMapView: View {
    let tree: QFTree
    @State private var folder = 0
    @State private var largest = false

    var body: some View {
        let node = tree.nodes[folder]
        let indices = largest ? tree.largest : node.children
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(qfSize(tree.stats.bytes)) · \(qfCount(tree.stats.files))").font(.headline)
                    Group {
                        if tree.onDisk {
                            Text("Size on disk · \(tree.stats.skipped.formatted()) skipped")
                        } else {
                            Text("Logical size · \(tree.stats.skipped.formatted()) skipped")
                        }
                    }
                        .font(.caption).foregroundStyle(MacInk.hint)
                }
                Spacer()
                Picker("View", selection: $largest) {
                    Text("Map").tag(false)
                    Text("Largest files").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 205)
            }
            if largest {
                Text("Up to 200 largest files in the scan").foregroundStyle(MacInk.hint)
            } else {
                HStack(spacing: 10) {
                    Button("Up one level", systemImage: "arrow.up") { folder = node.parent }
                        .labelStyle(.iconOnly).help("Up one level").disabled(folder == 0)
                    Button("Scan root", systemImage: "house") { folder = 0 }
                        .labelStyle(.iconOnly).help("Return to the scanned folder").disabled(folder == 0)
                    Text(tree.url(folder).path).lineLimit(1).truncationMode(.middle)
                        .help(tree.url(folder).path).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Text(qfSize(node.bytes)).monospacedDigit()
                }
                if node.bytes > 0 {
                    GeometryReader { proxy in
                        ZStack(alignment: .topLeading) {
                            ForEach(tree.tiles(in: CGRect(origin: .zero, size: proxy.size), at: folder)) { tile in
                                QFMapTile(tile: tile, tree: tree) { index in
                                    if tree.nodes[index].folder { folder = index }
                                    else { Q.reveal(tree.url(index)) }
                                }
                            }
                        }
                    }
                    .frame(height: 210)
                    Text("Select a folder to explore it. Select a file to show it in Finder.")
                        .font(.caption).foregroundStyle(MacInk.hint)
                }
            }
            if indices.isEmpty {
                Text(QLanguage.label(largest ? "No files found." : "This folder has no visible entries.")).foregroundStyle(MacInk.hint)
            }
            QFPage(count: indices.count) { i in
                let index = indices[i]
                let item = tree.nodes[index]
                QFPathRow(url: tree.url(index), bytes: item.bytes, showParent: largest,
                          enter: item.folder ? { folder = index } : nil)
            }
            .id(largest ? -1 : folder)
        }
    }
}

private struct QFMapTile: View {
    let tile: QFTree.Tile
    let tree: QFTree
    let open: (Int) -> Void
    private static let palette: [Color] = [.mint, .blue, .orange, .purple, .teal, .pink, .indigo]

    var body: some View {
        let rect = tile.rect
        let color = tile.index == nil ? Color.secondary : Self.palette[tile.id % Self.palette.count]
        let label = tile.index.map { tree.nodes[$0].name } ?? String(localized: "Other items")
        let isFolder = tile.index.map { tree.nodes[$0].folder } ?? false
        if rect.width > 3 && rect.height > 3 {
            Button {
                if let index = tile.index { open(index) }
            } label: {
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 5).fill(color.opacity(0.27))
                    if rect.width >= 53 && rect.height >= 31 {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                if isFolder && rect.width > 110 { Image(systemName: "folder.fill") }
                                Text(label).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            }
                            .font(rect.width > 110 ? .body : .caption)
                            if rect.height > 49 && rect.width > 65 {
                                Text(qfSize(tile.size)).font(.caption).lineLimit(1)
                            }
                        }
                        .padding(7)
                    }
                }
                .frame(width: rect.width - 3, height: rect.height - 3)
                .clipped()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(tile.index == nil)
            .accessibilityLabel("\(label), \(qfSize(tile.size))")
            .help("\(label) · \(qfSize(tile.size))")
            .position(x: rect.midX, y: rect.midY)
        }
    }
}

// MARK: - Comparison groups

private struct QFCopyResults: View {
    let result: QFDuplicates
    @State private var query = ""
    @State private var filtered: [QFDuplicates.Group] = []
    @State private var completedQuery = ""

    var body: some View {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let groups = key.isEmpty ? result.groups : filtered
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text("\(qfCount(result.groups.count, group: true)) · \(qfCount(result.stats.files)) scanned · \(result.stats.skipped.formatted()) skipped")
                .font(.headline)
            if result.extraBytes > 0 {
                Text("\(qfSize(result.extraBytes)) in extra exact copies, measured by logical size.")
                    .foregroundStyle(MacInk.hint)
            }
            if result.unreadableMedia > 0 {
                Text("\(result.unreadableMedia) media previews could not be read.")
                    .foregroundStyle(MacInk.hint)
            }
            if result.groups.isEmpty {
                Text("No matching files found.").foregroundStyle(MacInk.hint)
            } else {
                HStack {
                    TextField("Find a file by name", text: $query).textFieldStyle(.roundedBorder)
                    if !query.isEmpty {
                        Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
                            .labelStyle(.iconOnly).buttonStyle(.plain).help("Clear search")
                    }
                }
                if !key.isEmpty && key != completedQuery {
                    ProgressView("Searching results…").controlSize(.small)
                } else if groups.isEmpty {
                    Text("No filenames match your search.").foregroundStyle(MacInk.hint)
                } else {
                    if !key.isEmpty {
                        Text("\(qfCount(groups.count, group: true)) · Matching filenames shown first")
                            .font(.caption).foregroundStyle(MacInk.hint)
                    }
                    QFPage(count: groups.count, size: 4) { i in
                        let group = groups[i]
                        GroupBox {
                            QFPage(count: group.files.count, size: 6) { j in
                                let file = group.files[j]
                                QFPathRow(url: file.url, bytes: file.stamp.size)
                            }
                            .padding(5)
                        } label: {
                            Label("\(QLanguage.label(group.exact ? "Exact copies" : "Similar media")) · \(qfCount(group.files.count))",
                                  systemImage: group.exact ? "doc.on.doc" : "photo.on.rectangle")
                        }
                    }
                    .id(key)
                }
            }
        }
        .task(id: key) {
            guard !key.isEmpty else { filtered = []; completedQuery = ""; return }
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
                let matches = try await result.matchingGroups(key)
                try Task.checkCancellation()
                filtered = matches
                completedQuery = key
            } catch { /* The query changed or the view closed. */ }
        }
    }
}

// MARK: - Sort rules and move review

private struct QFSelectionView: View {
    let preview: QFPreview
    let confirm: (QFBatch) -> Void
    @State private var selected: Set<String>
    @State private var blockedOnly = false
    @State private var showPaths = false
    @AccessibilityFocusState private var readingSummary: Bool

    init(preview: QFPreview, confirm: @escaping (QFBatch) -> Void) {
        self.preview = preview
        self.confirm = confirm
        _selected = State(initialValue: preview.availableNames)
    }

    var body: some View {
        let moves = blockedOnly ? preview.conflicts : preview.batch.moves
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack {
                Group {
                    if blockedOnly {
                        Text("Blocked files · \(preview.blocked.count)")
                    } else {
                        Text("\(selected.count) selected · \(preview.blocked.count) blocked · \(preview.skipped) ignored")
                    }
                }
                    .font(.headline).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader).accessibilityFocused($readingSummary)
                    .onAppear { readingSummary = true }
                Spacer()
                if !blockedOnly {
                    Button("Move selected…") { confirm(preview.selection(selected)) }
                        .buttonStyle(.borderedProminent).disabled(selected.isEmpty)
                }
            }
            if moves.isEmpty {
                Text("No files match the enabled rules.").foregroundStyle(MacInk.hint)
            } else {
                HStack {
                    if blockedOnly {
                        Text("Blocked files will stay in place.").foregroundStyle(MacInk.hint)
                    } else {
                        Button("Select all") { selected = preview.availableNames }
                        Button("Deselect all") { selected.removeAll() }
                    }
                    Spacer()
                    if !preview.conflicts.isEmpty {
                        Button(QLanguage.label(blockedOnly ? "Show all files" : "Review blocked files")) { blockedOnly.toggle() }
                    } else {
                        Text("Existing files will be kept.").foregroundStyle(MacInk.hint)
                    }
                }
                .controlSize(.small)
                Toggle("Show full paths", isOn: $showPaths).toggleStyle(.checkbox)
                QFPage(count: moves.count) { i in
                    let move = moves[i]
                    let reason = preview.blocked[move.name]
                    HStack(spacing: 8) {
                        if reason != nil {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(MacInk.warning).accessibilityHidden(true)
                            Text(move.name).lineLimit(1).truncationMode(.middle).help(move.name)
                                .textSelection(.enabled)
                        } else {
                            Toggle(isOn: Binding(get: { selected.contains(move.name) }, set: { value in
                                if value { selected.insert(move.name) } else { selected.remove(move.name) }
                            })) {
                                Text(move.name).lineLimit(1).truncationMode(.middle)
                            }
                            .help(move.name)
                        }
                        Spacer(minLength: 0)
                        if let reason {
                            Text(reason).foregroundStyle(MacInk.warning).font(.caption)
                        }
                        if !showPaths {
                            Image(systemName: "arrow.right").foregroundStyle(MacInk.hint)
                            Label(move.folder, systemImage: "folder").lineLimit(1)
                                .frame(width: 150, alignment: .leading).help(move.folder)
                        }
                    }
                    if showPaths {
                        let root = preview.batch.root
                        let folder = root.appendingPathComponent(move.folder, isDirectory: true)
                        VStack(alignment: .leading, spacing: 6) {
                            path("Source", root.appendingPathComponent(move.name, isDirectory: false),
                                 copy: String(localized: "Copy source path"))
                            path("Destination", folder.appendingPathComponent(move.name, isDirectory: false),
                                 copy: String(localized: "Copy destination path"))
                        }.padding(.leading, 22)
                        Divider()
                    }
                }
                .id(blockedOnly)
            }
        }
    }

    private func path(_ label: LocalizedStringKey, _ url: URL, copy: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(label).font(.caption).foregroundStyle(MacInk.hint)
                QCopyButton(text: url.path, title: copy).labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            Text(verbatim: QFDisplayPath.format(url.path)).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(Text(verbatim: url.path))
        }
    }
}

enum QFDisplayPath {
    // Keep slashes between their original neighbours in mixed-direction paths.
    // The copy button and assistive technologies always receive the actual path.
    static func format(_ path: String) -> String {
        path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map { part in
            guard !part.isEmpty else { return "" }
            var value = ""
            for scalar in part {
                if scalar.properties.isBidiControl || CharacterSet.newlines.contains(scalar) {
                    value += "\\u{\(String(scalar.value, radix: 16))}"
                } else {
                    value.unicodeScalars.append(scalar)
                }
            }
            return "\u{2068}" + value + "\u{2069}"
        }.joined(separator: "/")
    }
}

private struct QFReportView: View {
    let report: QFMoveReport

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                Text(report.undo ? String(localized: "Restored \(report.completed) · \(report.failed) skipped") : String(localized: "Moved \(report.completed) · \(report.failed) skipped"))
                    .font(.headline)
                Spacer()
                Button("Show in Finder", systemImage: "folder") { Q.reveal(report.root) }
            }
            if report.cancelled { Text("Stopped before completing the batch.").foregroundStyle(MacInk.hint) }
            if report.alreadyInPlace > 0 {
                Text("Already in the original folder · \(qfCount(report.alreadyInPlace))")
                    .foregroundStyle(MacInk.hint)
            }
            if let warning = report.warning { Text(warning).foregroundStyle(MacInk.warning) }
            if !report.details.isEmpty {
                DisclosureGroup("Skipped files · first \(report.details.count)") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(report.details.indices, id: \.self) { i in
                            Text(report.details[i]).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
                }
            }
        }
    }
}

private struct QFHistoryView: View {
    let batches: [QFBatch]
    let confirm: (QFBatch) -> Void
    let forget: ([QFBatch]) -> Void
    @State private var chosen: UUID?
    @State private var confirmForget = false
    @State private var forgetBatches = [QFBatch]()

    var body: some View {
        if let batch = batches.first(where: { $0.id == chosen }) ?? batches.first {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker("Previous moves", selection: Binding(get: { batch.id }, set: { chosen = $0 })) {
                            ForEach(batches) { entry in
                                Text("\(entry.date.formatted(date: .abbreviated, time: .shortened)) · \(qfCount(entry.moves.count))")
                                    .tag(entry.id)
                            }
                        }
                        .frame(maxWidth: 380)
                        Spacer()
                        Button("Undo…", systemImage: "arrow.uturn.backward") { confirm(batch) }
                        Button("Forget all history…", systemImage: "trash") {
                            forgetBatches = batches
                            confirmForget = true
                        }
                    }
                    Text(batch.root.path).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(MacInk.hint).help(batch.root.path)
                    DisclosureGroup("Review files") {
                        QFPage(count: batch.moves.count) { i in
                            let move = batch.moves[i]
                            Text("\(move.folder)/\(move.name)").lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .help("\(move.folder)/\(move.name)")
                        }
                        .id(batch.id).padding(.top, 6)
                    }
                }
                .padding(5)
            }
            .confirmationDialog("Forget sorter history?", isPresented: $confirmForget) {
                Button("Forget history", role: .destructive) { forget(forgetBatches) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Files stay where they are. You can no longer undo the saved moves.")
            }
        }
    }
}
