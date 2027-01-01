import AppKit
import ScreenCaptureKit
import SwiftUI
import Translation
import UniformTypeIdentifiers

struct ScreenPanel: View {
    let id: String

    var body: some View {
        if id == "screenshot" {
            QScreenshotView()
        } else {
            QReaderView(translates: id == "translate")
        }
    }
}

private struct QScreenshotView: View {
    @State private var autoSave = true
    @State private var saving = false
    @State private var autoCopy = false
    @State private var delay = 0
    @State private var png: Data?
    @State private var preview: CGImage?
    @State private var file: URL?
    @State private var swatch: NSColor?
    @State private var hex = ""
    @State private var message = ""
    @State private var problem = ""
    @State private var job: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Button { shoot(interactive: true) } label: {
                            Label("Select area or window", systemImage: "viewfinder")
                        }.buttonStyle(.borderedProminent)
                        Button { shoot(interactive: false) } label: {
                            Label("Main display", systemImage: "display")
                        }
                        Button { sample() } label: { Label("Pick colour", systemImage: "eyedropper") }
                    }
                    Text("Drag to capture an area. Press Space to switch to a window or Esc to cancel.")
                        .foregroundStyle(MacInk.hint)
                    Divider()
                    HStack(spacing: 18) {
                        Toggle("Save PNG", isOn: $autoSave)
                        Toggle("Copy to clipboard", isOn: $autoCopy)
                        Spacer()
                        Stepper("Delay \(delay) s", value: $delay, in: 0...10)
                            .fixedSize()
                    }
                    if !autoCopy && !autoSave {
                        Text("Preview only. You can save or copy the image afterwards.").foregroundStyle(MacInk.hint)
                    }
                }.padding(8)
            }.disabled(job != nil)
            if job != nil || !message.isEmpty {
                HStack {
                    if job != nil { ProgressView().controlSize(.small) }
                    Text(message).foregroundStyle(MacInk.hint)
                    if job != nil {
                        Spacer()
                        Button("Cancel") { job?.cancel() }
                    }
                }
            }
            if !problem.isEmpty {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(MacInk.problem)
            }
            if let swatch {
                HStack {
                    RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: swatch)).frame(width: 38, height: 30)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.5)))
                    Text(hex).monospaced().textSelection(.enabled)
                    Spacer()
                    Button("Copy hex") { message = Q.copy(hex) ? String(localized: "Colour copied.") : Q.copyIssue }
                }
            }
            if let preview, let png {
                Image(preview, scale: 1, label: Text("Screenshot preview"))
                    .resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 250)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                HStack {
                    Button("Copy image") { copy(png) }
                    if file == nil {
                        Button("Save PNG") { start { try await save(png) } }
                    }
                }.disabled(job != nil)
                if let file { ResultFile(url: file) }
            }
        }
        .fileOperation(.exporting, task: $job, confirm: saving)
    }

    private func start(_ operation: @escaping @MainActor () async throws -> Void) {
        guard job == nil else { return }
        problem = ""
        message = ""
        job = QFileJobs.start {
            defer { job = nil }
            do { try await operation() }
            catch {
                message = ""
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private func shoot(interactive: Bool) {
        let window = NSApp.keyWindow
        start {
            for second in stride(from: delay, to: 0, by: -1) {
                message = String(localized: "Starting capture in \(second) s…")
                try await Task.sleep(for: .seconds(1))
            }
            message = String(localized: "Taking screenshot…")
            let (data, image) = try await QScreenImage.take(interactive: interactive, window: window)
            try Task.checkCancellation()
            png = data
            preview = image
            file = nil
            message = String(localized: "Screenshot ready.")
            if autoSave {
                do { try await save(data) }
                catch { problem = error.localizedDescription }
            }
            try Task.checkCancellation()
            if autoCopy { copy(data) }
        }
    }

    private func save(_ data: Data) async throws {
        saving = true
        defer { saving = false }
        file = try await QScreenImage.save(data, name: "Screenshot", ext: "png")
        message = String(localized: "Screenshot saved.")
    }

    private func copy(_ data: Data) {
        let board = NSPasteboard.general
        board.clearContents()
        if board.setData(data, forType: .png) {
            message = String(localized: "Screenshot copied.")
        } else {
            problem = String(localized: "Could not copy the screenshot. Save the PNG or try again.")
        }
    }

    private func sample() {
        start {
            guard let colour = await NSColorSampler().sample(), let value = QScreenImage.hex(colour) else { return }
            try Task.checkCancellation()
            swatch = colour
            hex = value
            message = String(localized: "Colour ready.")
            if autoCopy { message = Q.copy(hex) ? String(localized: "Colour copied.") : Q.copyIssue }
        }
    }
}

// A user-enabled caption remains click-through and never takes key focus from
// the app being read. Put it at the opposite edge from the selected text.
private final class QScreenCaptions: NSPanel {
    init(screen: NSScreen, region: QScreenRegion?) {
        let visible = screen.visibleFrame
        let width = min(780, visible.width * 0.85)
        let above = region.map { $0.rect.midY > $0.size.height / 2 } ?? false
        let y = above ? visible.maxY - 134 : visible.minY + 28
        let frame = CGRect(x: visible.midX - width / 2, y: y, width: width, height: 106)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        hasShadow = false
        backgroundColor = .clear
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    func show(_ text: String) {
        let label = Text(text).font(.system(size: 21, weight: .medium))
            .lineLimit(3).truncationMode(.head).multilineTextAlignment(.center)
            .foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 10)
            .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        contentView = NSHostingView(rootView: label)
        orderFrontRegardless()
    }
}

private struct QReaderView: View {
    let translates: Bool
    @State private var choices: [QReaderLanguage] = []
    @State private var source = ""
    @State private var target = ""
    @State private var languagesLoaded = false
    @State private var text = ""
    @State private var preview: CGImage?
    @State private var file: URL?
    @State private var live = false
    @State private var preparingLive = false
    @State private var copyChanges = false
    @State private var showCaptions = false
    @State private var captions: QScreenCaptions?
    @State private var hideCaption: Task<Void, Never>?
    @State private var message = ""
    @State private var problem = ""
    @State private var job: Task<Void, Never>?
    @State private var picker: QScreenRegionPanel?
    @State private var windowPicker: QSourcePicker?
    @State private var saving = false
    @State private var translation = QReaderTranslationState()

    private var pending: QReaderTranslation? { translation.pending }
    private var output: String { translation.response?.targetText ?? "" }
    private var detected: String {
        guard let language = translation.response?.sourceLanguage else { return "" }
        return QReaderLanguage.match(language, in: choices.map(\.id)) ?? ""
    }
    private var picking: Bool { picker != nil || windowPicker != nil }
    private var busy: Bool { job != nil || picking || pending != nil }
    private var badPair: Bool { translates && (target.isEmpty || target == source) }
    private var result: String { translates ? output : text }
    private var reverseCode: String { source.isEmpty ? detected : source }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    languageControls
                    HStack {
                        Button { capture() } label: { Label("Select area", systemImage: "viewfinder") }
                            .buttonStyle(.borderedProminent)
                        Menu {
                            Button("One window…", systemImage: "macwindow") { selectWindow() }
                            Button("Screen area…", systemImage: "viewfinder") { selectLive() }
                        } label: {
                            Label("Live", systemImage: "livephoto")
                        }.fixedSize()
                        Button("Open image…") { chooseFile() }
                        Button("Paste image") { paste() }
                    }.disabled(badPair)
                    Text("For one scan, drag over text or press Space to select a window. Live reads one window or a screen area up to \(QScreenLiveReader.rate) times per second.")
                        .font(.callout).foregroundStyle(MacInk.hint)
                    if QVisionText.translated {
                        Text(QVisionText.translationHint).font(.callout).foregroundStyle(MacInk.hint)
                    }
                    if translates {
                        Toggle("Show live subtitles over other windows on this display", isOn: $showCaptions)
                    } else {
                        Toggle("Copy new text to the clipboard during live reading", isOn: $copyChanges)
                    }
                }.padding(8)
            }.disabled(busy)
            status
            if translates || !text.isEmpty || preview != nil { sourceEditor }
            if !output.isEmpty {
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Translation").font(.headline)
                            Spacer()
                            Button("Copy translation") { copyResult() }
                            Button("Save text") { export() }.disabled(busy)
                        }
                        Text(output).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.padding(6)
                }
            }
            if let file { ResultFile(url: file) }
            if translates {
                Text("Apple Translation works on this Mac. macOS may ask to download language packs.")
                    .font(.callout).foregroundStyle(MacInk.hint)
            }
        }
        .background {
            if let current = pending {
                Color.clear
                    .translationTask(source: current.from, target: current.to) { session in
                        await translate(current, session: session)
                    }
                    .id(current.id)
            }
        }
        .task {
            let languages = await QReaderLanguage.choices(translates: translates)
            guard !Task.isCancelled else { return }
            choices = languages
            languagesLoaded = true
            if translates {
                target = QReaderLanguage.match(Locale.current.language, in: languages.map(\.id))
                    ?? languages.first(where: { $0.id == "en" })?.id ?? languages.first?.id ?? ""
                if languages.isEmpty { problem = String(localized: "No translation languages are available on this Mac.") }
            }
        }
        .activeWork(.exporting, when: saving && job?.isCancelled == false)
        .onDisappear { if busy { stop() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            if live || picking { stop() }
        }
        .onReceive(QSession.interruptionsPublisher) { _ in
            if live || picking { stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in
            if live || picking { stop() }
        }
    }

    @ViewBuilder private var languageControls: some View {
        HStack {
            Picker(translates ? "From" : "Text language", selection: $source) {
                Text("Auto-detect").tag("")
                ForEach(choices) { Text($0.name).tag($0.id) }
            }.onChange(of: source) { resetOutput() }
            if translates {
                Button {
                    let previous = target
                    target = reverseCode
                    source = previous
                    if !output.isEmpty { text = output; preview = nil }
                    resetOutput()
                } label: { Image(systemName: "arrow.left.arrow.right") }
                .help("Swap languages").accessibilityLabel("Swap languages")
                .disabled(reverseCode.isEmpty || target.isEmpty)
                Picker("To", selection: $target) {
                    if choices.isEmpty { Text(languagesLoaded ? "Unavailable" : "Loading…").tag("") }
                    ForEach(choices) { Text($0.name).tag($0.id) }
                }.onChange(of: target) { resetOutput() }
            }
        }
        if translates && !target.isEmpty && target == source {
            Text("Choose two different languages.").foregroundStyle(MacInk.hint)
        }
    }

    @ViewBuilder private var status: some View {
        if busy || !message.isEmpty {
            HStack {
                if live {
                    Label("Live", systemImage: "record.circle.fill").foregroundStyle(MacInk.problem)
                    if preparingLive || pending != nil { ProgressView().controlSize(.small) }
                } else if busy { ProgressView().controlSize(.small) }
                Text(message).foregroundStyle(MacInk.hint)
                if busy {
                    Spacer()
                    Button(live ? "Stop live" : "Cancel") { stop() }
                }
            }
        }
        if !problem.isEmpty {
            Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(MacInk.problem)
        }
    }

    private var sourceEditor: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(translates ? "Text or reply" : "Recognized text").font(.headline)
                    if source.isEmpty, let language = choices.first(where: { $0.id == detected }) {
                        Text(language.name).foregroundStyle(MacInk.hint)
                    }
                    Spacer()
                    if translates {
                        Button("Translate") { requestTranslation() }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.return, modifiers: .command)
                            .disabled(busy || badPair || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Button("Copy text") { copyResult() }.disabled(text.isEmpty)
                        Button("Save text") { export() }.disabled(busy || text.isEmpty)
                    }
                    Button("Clear") {
                        preview = nil
                        text = ""
                        resetOutput()
                    }.disabled(busy || (text.isEmpty && preview == nil))
                }
                TextEditor(text: Binding(get: { text }, set: { text = $0; resetOutput() }))
                    .scrollContentBackground(.hidden).padding(5).frame(height: translates ? 90 : 135)
                    .background(.background, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.25)))
                    .accessibilityLabel(translates ? Text("Text to translate") : Text("Recognized text"))
                    .disabled(busy)
                if let preview {
                    DisclosureGroup("Source image") {
                        Image(preview, scale: 1, label: Text("Image used for recognition")).resizable().scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 180)
                        HStack {
                            Text("\(preview.width) × \(preview.height) px").foregroundStyle(MacInk.hint)
                            Spacer()
                            Button("Read again") { start { try await read(preview) } }.disabled(badPair)
                            Button("Save preview PNG") {
                                start(saving: true) {
                                    let data = try await QScreenImage.png(preview)
                                    file = try await QScreenImage.save(data, name: "OCR", ext: "png")
                                    message = String(localized: "Image saved.")
                                }
                            }
                        }.disabled(busy)
                    }
                }
            }.padding(6)
        }
    }

    private func resetOutput() {
        hideCaption?.cancel()
        captions?.orderOut(nil)
        translation = QReaderTranslationState()
        file = nil
        message = ""
        problem = ""
    }

    private func copyResult() {
        message = Q.copy(result) ? String(localized: "Text copied.") : Q.copyIssue
    }

    private func export() {
        let data = Data(result.utf8)
        start(saving: true) {
            file = try await QScreenImage.save(data, name: translates ? "Translation" : "OCR", ext: "txt")
            message = String(localized: "Text saved.")
        }
    }

    private func start(liveMode: Bool = false, saving isExport: Bool = false, _ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        saving = isExport
        live = liveMode
        preparingLive = liveMode
        problem = ""
        message = ""
        let run: @MainActor () async -> Void = {
            defer {
                if liveMode { translation.cancel() }
                live = false
                preparingLive = false
                saving = false
                job = nil
            }
            do { try await action() }
            catch {
                if !Task.isCancelled {
                    message = ""
                    problem = error.localizedDescription
                }
            }
        }
        if isExport { job = QFileJobs.start(run) }
        else { job = Task { await run() } }
    }

    private func stop() {
        picker?.finish()
        windowPicker?.close()
        windowPicker = nil
        hideCaption?.cancel()
        captions?.orderOut(nil)
        translation.cancel()
        job?.cancel()
        message = live ? String(localized: "Live reading stopped.") : String(localized: "Cancelled.")
        live = false
    }

    private func capture() {
        let window = NSApp.keyWindow
        start {
            let capture = try await QScreenImage.take(interactive: true, window: window)
            try await read(capture.preview)
        }
    }

    private func chooseFile() {
        Q.pickFile([.image]) { file in
            start { try await read(QScreenImage.load(file)) }
        }
    }

    private func paste() {
        let board = NSPasteboard.general
        guard let data = board.data(forType: .png) ?? board.data(forType: .tiff) else {
            problem = String(localized: "Copy an image first, or choose Open image.")
            return
        }
        start { try await read(QScreenImage.load(data)) }
    }

    private func selectWindow() {
        guard !busy else { return }
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        problem = ""
        message = ""
        do {
            windowPicker = try QSourcePicker(.window, excludingBundleID: Bundle.main.bundleIdentifier) { result in
                guard let request = windowPicker else { return }
                windowPicker = nil
                switch result {
                case .failure(let error):
                    request.close()
                    problem = error.localizedDescription
                case .success(nil):
                    request.close()
                case .success(let filter?):
                    guard !busy else { request.close(); return }
                    start(liveMode: true) {
                        defer { request.close() }
                        try await readLive(QScreenLiveReader(window: filter), on: screen)
                    }
                }
            }
        } catch { problem = error.localizedDescription }
    }

    private func selectLive() {
        guard let screen = NSApp.keyWindow?.screen ?? NSScreen.main,
              let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            problem = String(localized: "Could not identify this display.")
            return
        }
        picker = QScreenRegionPanel(screen: screen, display: display.uint32Value) { region in
            picker = nil
            guard let region else { return }
            start(liveMode: true) {
                message = String(localized: "Preparing live reading…")
                try await readLive(QScreenLiveReader(region), on: screen)
            }
        }
        picker?.present()
    }

    private func readLive(_ reader: QScreenLiveReader, on screen: NSScreen?) async throws {
        try Task.checkCancellation()
        if translates && showCaptions, let screen {
            captions = QScreenCaptions(screen: screen, region: reader.region)
        }
        defer { hideCaption?.cancel(); captions?.orderOut(nil); captions = nil }
        message = String(localized: "Starting Apple Vision. The first run may take a little longer…")
        try await reader.read(language: source) { image, value, changed in
            if preparingLive { resetOutput(); preparingLive = false }
            if changed {
                preview = image
                publish(value)
            }
        }
    }

    private func read(_ image: CGImage) async throws {
        message = String(localized: "Reading text…")
        let recognized = try await QScreenImage.recognize(image, language: source)
        try Task.checkCancellation()
        preview = image
        publish(recognized)
    }

    private func publish(_ recognized: String) {
        text = recognized
        if live && translates {
            hideCaption?.cancel()
            if let request = QReaderTranslation(text: recognized, source: source, target: target, choices: choices) {
                translation.enqueue(request)
                message = String(localized: "Translating…")
            } else if pending == nil {
                clearCaptionAfterPause()
            }
            return
        }
        resetOutput()
        if text.isEmpty {
            message = live ? String(localized: "Waiting for text…") : String(localized: "No text found. Try a closer view or a different language.")
        } else if translates {
            requestTranslation()
        } else {
            if live && copyChanges && !Q.copy(text) {
                copyChanges = false
                problem = Q.copyIssue
            }
            message = live ? String(localized: "Watching for changes.") : String(localized: "Text ready to copy or edit.")
        }
    }

    private func requestTranslation() {
        guard let request = QReaderTranslation(text: text, source: source, target: target, choices: choices) else { return }
        resetOutput()
        message = String(localized: "Translating…")
        translation.begin(request)
    }

    private func clearCaptionAfterPause() {
        message = String(localized: "Waiting for text…")
        hideCaption?.cancel()
        hideCaption = Task {
            do { try await Task.sleep(for: .milliseconds(1300)) } catch { return }
            captions?.orderOut(nil)
        }
    }

    private func translate(_ request: QReaderTranslation, session: sending TranslationSession) async {
        guard pending?.id == request.id else { return }
        do {
            let response = try await request.perform(using: session, previous: live ? translation.response : nil)
            try Task.checkCancellation()
            guard translation.finish(request, with: response) else { return }
            if live {
                captions?.show(response.targetText.split(whereSeparator: \.isNewline).joined(separator: "\n"))
                message = pending == nil ? String(localized: "Watching for changes.") : String(localized: "Translating…")
                if pending == nil && text.isEmpty { clearCaptionAfterPause() }
            } else { message = String(localized: "Translation ready.") }
        } catch {
            guard translation.finish(request) else { return }
            if error is CancellationError || Task.isCancelled {
                translation.cancel()
                job?.cancel()
                message = String(localized: "Translation cancelled.")
                return
            }
            if live && request.waitForNewText(after: error) {
                if pending == nil { clearCaptionAfterPause() }
                return
            }
            translation.cancel()
            job?.cancel()
            message = ""
            if case TranslationError.unsupportedLanguagePairing = error {
                problem = request.from == nil
                    ? String(localized: "The text may already be in the target language. Choose the source language or a different target.")
                    : String(localized: "This language pair isn't supported. Choose a different source or target language.")
            } else if case TranslationError.unableToIdentifyLanguage = error {
                problem = String(localized: "Choose the source language or enter a longer passage.")
            } else {
                problem = String(localized: "Translation stopped. Check the installed language packs. \(error.localizedDescription)")
            }
        }
    }
}
