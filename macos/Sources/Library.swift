import SwiftUI
import QuickLook
import UniformTypeIdentifiers

private extension MacResult {
    var symbol: String {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        return "doc"
    }
}

struct MacLibrary: View {
    @ObservedObject var model: MacWorkspace
    @State private var results: [MacResult] = []
    @State private var query = ""
    @State private var loading = true
    @State private var truncated = false
    @State private var alert: String?
    @State private var refresh = UUID()
    @State private var preview: URL?
    @State private var trim: MacResult?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MacPageBar(title: "Library") {
                MacSearchField(prompt: "Filter files", query: $query).frame(width: 188)
                Button { refresh = UUID() } label: {
                    Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                        .frame(width: 34, height: 34).contentShape(Circle())
                }
                .buttonStyle(MacBarButtonStyle()).help("Refresh")
                Button { model.showOutput() } label: {
                    Text("Open folder").padding(.horizontal, 12).frame(height: 34).contentShape(Capsule())
                }
                .buttonStyle(MacBarButtonStyle())
            }
            VStack(alignment: .leading, spacing: 4) {
                let path = Q.outputDirectory.path
                Label(path, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(path)
                Text(truncated
                     ? "Only some files are shown. Open the folder to see all files."
                     : "This list can include files created by other apps.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(MacInk.hint).font(.callout)
            .padding(.horizontal, 24).padding(.vertical, 12)
            if loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if let alert {
                ContentUnavailableView("Cannot read this folder", systemImage: "folder.badge.questionmark", description: Text(alert))
            } else if results.isEmpty {
                ContentUnavailableView("No files to show", systemImage: "tray",
                                       description: Text("Files saved to the output folder will appear here."))
            } else {
                let shown = results.filter { query.isEmpty || $0.url.lastPathComponent.localizedStandardContains(query) }
                if shown.isEmpty { ContentUnavailableView.search(text: query) }
                else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(shown) { result in
                                fileRow(result)
                                if result.id != shown.last?.id { Divider().padding(.leading, 40) }
                            }
                        }.padding(.horizontal, 24)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .quickLookPreview($preview)
        .sheet(item: $trim) { item in
            LibraryTrim(source: item.url) { refresh = UUID() }
        }
        .task(id: refresh) {
            loading = true
            alert = nil
            let folder = Q.outputDirectory
            let scan = Task.detached(priority: .userInitiated) { try MacResult.scan(folder) }
            do {
                let list = try await withTaskCancellationHandler(operation: { try await scan.value }, onCancel: { scan.cancel() })
                if Task.isCancelled { return }
                (results, truncated) = list
            } catch {
                if Task.isCancelled { return }
                alert = error.localizedDescription
            }
            loading = false
        }
    }

    private func fileRow(_ result: MacResult) -> some View {
        HStack(spacing: 12) {
            Image(systemName: result.symbol).font(.title2).foregroundStyle(MacInk.hint)
                .frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(result.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(result.modified.formatted(date: .abbreviated, time: .shortened) + "  ·  " +
                     ByteCountFormatter.string(fromByteCount: Int64(result.bytes), countStyle: .file))
                    .font(.callout).foregroundStyle(MacInk.hint)
            }
            .accessibilityElement(children: .combine).help(result.url.path)
            Spacer()
            if MediaCut.supports(result.url) {
                Button { trim = result } label: { Label("Trim video…", systemImage: "scissors") }
                    .labelStyle(.iconOnly).help("Trim video…")
                    .accessibilityLabel("Trim \(result.url.lastPathComponent)")
            }
            if ResultFile.canOpen(result.url) {
                Button { preview = result.url } label: { Label("Quick Look", systemImage: "eye") }
                    .labelStyle(.iconOnly).help("Quick Look")
                    .accessibilityLabel("Quick Look for \(result.url.lastPathComponent)")
            }
            Button("Show in Finder") { Q.reveal(result.url) }
                .accessibilityLabel("Show \(result.url.lastPathComponent) in Finder")
        }
        .padding(.vertical, 13)
    }
}
