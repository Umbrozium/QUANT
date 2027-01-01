import SwiftUI
import UniformTypeIdentifiers

struct RecoveryPanel: View {
    let id: String

    var body: some View {
        switch id {
        case "uninstall": RecoveryInspector()
        case "restore": RecoveryCopies()
        default: EmptyView()
        }
    }
}

private struct RecoveryInspector: View {
    @State private var report: RecoveryDisk.Report?
    @State private var job: Task<Void, Never>?
    @State private var confirm = false
    @State private var moved = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Button("Choose App…", systemImage: "app") {
                    let panel = NSOpenPanel()
                    panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
                    panel.allowedContentTypes = [.applicationBundle]
                    panel.resolvesAliases = false
                    panel.prompt = String(localized: "Inspect")
                    Q.presentChooser(panel) { files in
                        if let url = files.first { inspect(url) }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(job != nil)
                if job != nil {
                    ProgressView().controlSize(.small)
                    Text(QLanguage.label(report == nil ? "Checking files…" : "Moving app…")).foregroundStyle(MacInk.hint)
                    if report == nil { Button("Cancel") { job?.cancel() } }
                }
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(MacInk.problem).textSelection(.enabled)
            }
            if let report {
                if moved {
                    Label("Moved \(report.app.url.lastPathComponent) to the Trash. Related files were left in place.",
                          systemImage: "checkmark.circle")
                } else {
                    appDetails(report)
                }
                relatedFiles(report)
            } else if job == nil {
                Text("Choose a macOS app to see its size, bundle identifier and possible matches in your Mac’s ~/Library folder.")
                Text("Only the selected app can be moved to the Trash, after confirmation. Use the developer’s uninstaller for apps with drivers or system extensions.")
                    .foregroundStyle(MacInk.hint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fileOperation(.trashing, task: $job, confirm: report != nil)
        .alert("Move \(report?.app.url.lastPathComponent ?? String(localized: "this app")) to the Trash?",
               isPresented: $confirm, presenting: report?.app) { app in
            Button("Move to Trash", role: .destructive) { trash(app) }
            Button("Cancel", role: .cancel) {}
        } message: { app in
            Text("QUANT will move this app and its contents to the Trash. Related files in ~/Library will stay in place.\n\n\(app.url.path)")
        }
    }

    private func appDetails(_ report: RecoveryDisk.Report) -> some View {
        let app = report.app
        return GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text(app.url.path).foregroundStyle(MacInk.hint).textSelection(.enabled)
                LabeledContent("Bundle ID", value: app.bundleID.isEmpty ? String(localized: "Unknown") : String(app.bundleID.prefix(220)))
                    .textSelection(.enabled)
                LabeledContent("Version", value: String(app.version.prefix(80)))
                LabeledContent("App size", value: report.size)
                Divider()
                if let reason = report.restriction {
                    Label(reason, systemImage: "lock").foregroundStyle(MacInk.hint)
                }
                HStack {
                    Button("Show in Finder") { Q.reveal(app.url) }
                    Button("Refresh") { inspect(app.url) }
                    Spacer()
                    Button("Move App to Trash…", role: .destructive) { confirm = true }
                        .disabled(report.restriction != nil)
                }
                .disabled(job != nil)
            }
            .padding(6)
        } label: {
            Text(app.url.lastPathComponent).font(.headline)
        }
    }

    private func relatedFiles(_ report: RecoveryDisk.Report) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text("These estimates cover readable files in common Library locations that match the bundle ID. Other apps may share these files.")
                    .font(.callout).foregroundStyle(MacInk.hint)
                if report.matches.isEmpty {
                    Text("No accessible matches found.")
                }
                ForEach(report.matches) { match in
                    Divider()
                    HStack {
                        Text((match.url.path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(2).truncationMode(.middle).help(match.url.path).textSelection(.enabled)
                        Spacer()
                        Text(match.size).monospacedDigit().foregroundStyle(MacInk.hint)
                        Button("Reveal") { Q.reveal(match.url) }
                            .accessibilityLabel("Reveal \(match.url.path) in Finder")
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text("Possible related files").font(.headline)
        }
    }

    private func inspect(_ url: URL) {
        moved = false
        problem = nil
        report = nil
        job = Task {
            defer { job = nil }
            do { report = try await RecoveryDisk().inspect(url) }
            catch is CancellationError {}
            catch { problem = error.localizedDescription }
        }
    }

    private func trash(_ app: RecoveryDisk.AppInfo) {
        guard job == nil else { return }
        problem = nil
        job = QFileJobs.start {
            defer { job = nil }
            do {
                try await RecoveryDisk().trash(app)
                moved = true
            } catch is CancellationError {}
            catch { problem = error.localizedDescription }
        }
    }
}

private struct RecoveryCopies: View {
    @State private var sources: [URL] = []
    @State private var destination = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    @State private var checkedDestination: RecoveryDisk.Destination?
    @State private var batch = RecoveryBatch()
    @State private var job: Task<Void, Never>?
    @State private var page = 0
    @State private var failuresOnly = false
    @State private var dropping: RecoveryDropTarget?
    @State private var verifyingFolder = false
    @State private var cancelled = false
    @State private var checking = false
    @State private var trashUnavailable = false
    @State private var destinationProblem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Button("Open Trash in Finder", systemImage: "trash", action: openTrash)
                    if trashUnavailable {
                        Label("Couldn’t open the Trash. Click the Trash icon in the Dock.", systemImage: "exclamationmark.triangle")
                    }
                    Text("Select the item and choose **File → Put Back** to restore it to its original folder.")
                    Text("If Put Back is unavailable, drag the item to a folder in Finder.")
                        .font(.callout).foregroundStyle(MacInk.hint)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            } label: {
                Text("Restore from the Trash").font(.headline)
            }
            selection
            if sources.isEmpty {
                Text("QUANT can’t recover permanently deleted files without a backup.")
                    .font(.callout).foregroundStyle(MacInk.hint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fileOperation(.restoring, task: $job, confirm: !verifyingFolder)
    }

    // Only ask Finder to open the Trash on explicit request. Never enumerate it.
    private func openTrash() {
        guard let folder = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first else {
            trashUnavailable = true
            return
        }
        trashUnavailable = !NSWorkspace.shared.open(folder)
    }

    private var selection: some View {
        let failures = job == nil ? batch.failures : []
        let complete = job == nil && !sources.isEmpty && batch.results.count == sources.count && failures.isEmpty
        let visible = RecoveryPage(count: sources.count, page: page, failures: failuresOnly ? failures : nil)
        return GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                dropArea(.sources) {
                    if sources.isEmpty {
                        Button("Choose Files or Folders…", systemImage: "folder", action: choose)
                            .buttonStyle(.borderedProminent)
                        Text("Or drop backup files and folders here.")
                            .font(.callout).foregroundStyle(MacInk.hint)
                    } else {
                        HStack {
                            Text(sources.count == 1 ? String(localized: "Source") : String(localized: "\(sources.count) items"))
                            Spacer()
                            Button("Change…", action: choose).accessibilityLabel("Change source items")
                            Button("Clear") { select([]) }
                        }
                        if sources.count == 1 { path(sources[0]) }
                    }
                }
                if !sources.isEmpty {
                    Text("Folder copies may differ if files change during copying. Use a stable backup when possible.")
                        .font(.callout).foregroundStyle(MacInk.hint)
                }
                Divider()
                dropArea(.destination) {
                    HStack {
                        Text(QLanguage.label(complete ? "Copied to" : "Copy to")).fixedSize()
                        if let destination { path(destination) }
                        Spacer()
                        Button(QLanguage.label(destination == nil ? "Choose Folder…" : "Change…")) {
                            Q.pickFolder { folder in chooseDestination(folder) }
                        }
                        .accessibilityLabel("Choose destination folder")
                    }
                    if job == nil {
                        Text("Drop a folder here to change the destination.")
                            .font(.callout).foregroundStyle(MacInk.hint)
                    }
                }
                if let destinationProblem {
                    Label(destinationProblem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(MacInk.problem).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if verifyingFolder {
                    HStack {
                        ProgressView("Checking destination…").controlSize(.small)
                        Spacer()
                        Button("Cancel", role: .cancel) { job?.cancel() }
                    }
                } else if !sources.isEmpty {
                    controls(failures: failures.count)
                    if sources.count > 1 || !batch.results.isEmpty {
                        ForEach(visible.indices, id: \.self) { i in
                            if sources.indices.contains(i) {
                                Divider()
                                sourceRow(sources[i], index: i)
                            }
                        }
                    }
                    if sources.count > RecoveryPage.size {
                        if !failures.isEmpty && failures.count < sources.count {
                            Button(failuresOnly ? String(localized: "Show all items") : String(localized: "Show failures (\(failures.count))")) {
                                failuresOnly.toggle()
                                page = 0
                            }
                        }
                        if visible.lastPage > 0 { pagination(visible) }
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text("Copy from a backup").font(.headline)
        }
    }

    // Keep Finder drops for the backup and its destination disjoint. A drop
    // only changes the selection. Copying always needs a separate action.
    private func dropArea<Content: View>(_ target: RecoveryDropTarget,
                                         @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6, content: content)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(6)
        .contentShape(Rectangle())
        .disabled(job != nil)
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(dropping == target ? Color.accentColor : .clear, lineWidth: 2)
                .allowsHitTesting(false)
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard job == nil else { return false }
            guard target.accepts(urls) else {
                if target == .destination { destinationProblem = String(localized: "Drop one local folder. The destination hasn’t changed.") }
                return false
            }
            switch target {
            case .sources: select(urls)
            case .destination: chooseDestination(urls[0])
            }
            return true
        } isTargeted: { active in
            if active && job == nil { dropping = target }
            else if dropping == target { dropping = nil }
        }
    }

    private func chooseDestination(_ folder: URL) {
        guard job == nil else { return }
        destinationProblem = nil
        verifyingFolder = true
        job = Task {
            defer { verifyingFolder = false; job = nil }
            do {
                let checked = try await RecoveryDisk().checkDestination(folder, for: sources)
                try Task.checkCancellation()
                guard destination != folder || checkedDestination != checked else { return }
                destination = folder
                checkedDestination = checked
                resetResults()
            } catch is CancellationError {
            } catch {
                destinationProblem = String(localized: "Destination unchanged. \(error.localizedDescription)")
            }
        }
    }

    private func path(_ url: URL) -> some View {
        Text((url.path as NSString).abbreviatingWithTildeInPath)
            .lineLimit(1).truncationMode(.middle).help(url.path)
            .textSelection(.enabled).foregroundStyle(MacInk.hint)
    }

    @ViewBuilder private func controls(failures: Int) -> some View {
        if let job, let current = batch.current, sources.indices.contains(current) {
            HStack {
                ProgressView().controlSize(.small)
                if checking {
                    Text("Checking destination…")
                } else {
                    Text("Copying \(batch.processed + 1) of \(batch.queue.count)").monospacedDigit()
                    Text(sources[current].lastPathComponent).lineLimit(1).truncationMode(.middle).foregroundStyle(MacInk.hint)
                }
                Spacer()
                Button("Cancel", role: .cancel) { job.cancel() }
            }
        } else if job == nil {
            let copied = batch.results.count - failures
            if copied == sources.count {
                if copied > 1 {
                    Label("\(copied) items copied", systemImage: "checkmark.circle.fill")
                }
            } else {
                if cancelled || !batch.results.isEmpty {
                    let summary = failures > 0
                        ? String(localized: "\(copied) of \(sources.count) copied · \(failures) failed")
                        : String(localized: "\(copied) of \(sources.count) copied")
                    Text(cancelled ? String(localized: "Cancelled. \(summary)") : summary)
                } else {
                    Text("QUANT keeps the originals and adds a number if a name is taken.")
                        .font(.callout).foregroundStyle(MacInk.hint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(copyTitle(failures: failures), systemImage: "doc.on.doc") {
                    if let destination { restore(to: destination) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(destination == nil)
            }
        }
    }

    private func copyTitle(failures: Int) -> String {
        if cancelled || (!batch.results.isEmpty && batch.results.count < sources.count) { return String(localized: "Resume Copy") }
        if failures > 0 { return failures == 1 ? String(localized: "Retry Failed Item") : String(localized: "Retry Failed Items") }
        return sources.count == 1 ? String(localized: "Copy 1 Item") : String(localized: "Copy \(sources.count) Items")
    }

    private func pagination(_ visible: RecoveryPage) -> some View {
        HStack(spacing: 4) {
            HStack(spacing: 4) {
                Button("First page", systemImage: "chevron.left.2") { page = 0 }.help("First page")
                Button("Previous page", systemImage: "chevron.left") { page -= 1 }.help("Previous page")
            }
            .disabled(visible.range.lowerBound == 0)
            Text("\(visible.range.lowerBound + 1)–\(visible.range.upperBound) of \(visible.total)")
                .monospacedDigit().foregroundStyle(MacInk.hint)
            HStack(spacing: 4) {
                Button("Next page", systemImage: "chevron.right") { page += 1 }.help("Next page")
                Button("Last page", systemImage: "chevron.right.2") { page = visible.lastPage }.help("Last page")
            }
            .disabled(visible.range.upperBound == visible.total)
        }
        .labelStyle(.iconOnly)
    }

    private func sourceRow(_ url: URL, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if sources.count > 1 { path(url) }
            if index < batch.results.count {
                switch batch.results[index] {
                case .success(let output):
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Label(output.url.lastPathComponent, systemImage: "checkmark.circle")
                                .lineLimit(1).truncationMode(.middle).help(output.url.path)
                            Spacer()
                            Button("Show in Finder") { Q.reveal(output.url) }
                                .accessibilityLabel("Show \(output.url.lastPathComponent) in Finder")
                        }
                        if let warning = output.warning {
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(MacInk.warning).textSelection(.enabled)
                        }
                    }
                case .failure(let error):
                    Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(MacInk.problem).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.message = String(localized: "Choose files or folders from a backup you can open in Finder.")
        panel.prompt = String(localized: "Choose")
        Q.presentChooser(panel) { select($0) }
    }

    private func select(_ urls: [URL]) {
        sources = urls
        resetResults()
    }

    private func resetResults() {
        batch = RecoveryBatch()
        destinationProblem = nil
        cancelled = false
        page = 0
        failuresOnly = false
    }

    private func restore(to folder: URL) {
        guard job == nil else { return }
        batch.prepare(count: sources.count)
        destinationProblem = nil
        checking = true
        page = 0
        failuresOnly = false
        job = QFileJobs.start {
            defer {
                job = nil
                checking = false
                let failed = batch.failures.count
                failuresOnly = sources.count > RecoveryPage.size && failed > 0 && failed < sources.count
                page = 0
            }
            let disk = RecoveryDisk()
            let checked: RecoveryDisk.Destination
            do {
                checked = try await disk.checkDestination(folder, for: sources, matching: checkedDestination)
                checkedDestination = checked
            } catch is CancellationError {
                cancelled = true
                return
            } catch {
                destinationProblem = error.localizedDescription
                return
            }
            cancelled = false
            checking = false
            while let row = batch.current {
                do {
                    let output = try await disk.recover(sources[row], to: folder, matching: checked)
                    batch.record(.success(output))
                } catch let error as RecoveryDisk.DestinationChanged {
                    destinationProblem = error.localizedDescription
                    break
                } catch is CancellationError {
                    cancelled = true
                    break
                } catch {
                    batch.record(.failure(error))
                }
            }
        }
    }
}
