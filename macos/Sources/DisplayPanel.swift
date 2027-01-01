import SwiftUI
import UniformTypeIdentifiers

private extension SystemTonePreview {
    func colour(_ rgb: (Double, Double, Double)) -> Color {
        Color(.sRGB, red: channel(rgb.0, temperature: -1), green: channel(rgb.1, temperature: 0),
              blue: channel(rgb.2, temperature: 1))
    }
}

struct DisplayColourView: View {
    @State private var screens = [NSScreen]()
    @State private var selected = 0
    @State private var preview = SystemTonePreview()
    @State private var settingsError = false
    @AppStorage("display.tonePresets.v1") private var storedPresets = Data()
    @State private var library = SystemToneLibrary()
    @State private var presetName = ""
    @State private var presetStatus = ""
    @State private var confirmDelete = false
    @State private var unreadablePresets = false
    @State private var confirmReset = false
    @State private var photo: SystemPreviewPhoto?
    @State private var adjusted: CGImage?
    @State private var imageTask: Task<Void, Never>?
    @State private var renderer = SystemToneRenderer()
    @State private var imageError = ""
    @StateObject private var session = SystemPreviewSession()

    @ObservedObject private var adjustment = SystemDisplayAdjustment.shared

    private func displayID(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    private var selectedID: CGDirectDisplayID {
        screens.indices.contains(selected) ? displayID(screens[selected]) : 0
    }

    private var displayControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                if screens.indices.contains(selected) {
                    let screen = screens[selected]
                    if screens.count > 1 {
                        Picker("Display", selection: $selected) {
                            ForEach(screens.indices, id: \.self) { index in
                                Text("\(index + 1) · \(screens[index].localizedName)").tag(index)
                            }
                        }
                        .disabled(adjustment.active)
                    } else {
                        Label(screen.localizedName, systemImage: "display").font(.headline)
                    }
                    let space = screen.colorSpace?.localizedName ?? String(localized: "Unknown colour space")
                    Text("\(space) · \(Int(screen.frame.width)) × \(Int(screen.frame.height)) pt · up to \(screen.maximumFramesPerSecond) Hz")
                        .font(.callout).foregroundStyle(MacInk.hint)
                } else {
                    Text("No display information available.")
                }
                Divider()
                switch adjustment.phase {
                case .preview:
                    HStack {
                        Button("Apply to display") {
                            session.stop()
                            adjustment.apply(preview, to: selectedID)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!adjustment.canApply || preview == .init())
                        Spacer(minLength: 4)
                        openDisplays
                    }
                    if adjustment.unavailable.isEmpty {
                        Text("Adjust the preview, then apply it to all apps on this display. Colours revert after \(SystemDisplayAdjustment.testSeconds) seconds unless you choose Keep.")
                            .foregroundStyle(MacInk.hint)
                    } else {
                        Label(adjustment.unavailable, systemImage: "info.circle")
                    }
                case .testing(let remaining):
                    HStack {
                        Button("Keep") { adjustment.keep() }.buttonStyle(.borderedProminent)
                        Button("Restore colours") { adjustment.restore() }.keyboardShortcut(.cancelAction)
                        Spacer(minLength: 2)
                        Text("Reverts in \(remaining) s").monospacedDigit()
                    }
                    Text("Choose Keep to use these colours until you leave this tool. Your macOS profile stays unchanged.")
                        .foregroundStyle(MacInk.hint)
                case .kept:
                    HStack {
                        Label("Active on display", systemImage: "checkmark.circle.fill").font(.headline)
                        Spacer()
                        Button("Restore colours") { adjustment.restore() }
                    }
                    Text("Choose Restore colours to edit again. Leaving this tool also restores the original colours.")
                        .foregroundStyle(MacInk.hint)
                case .restoreNeeded:
                    HStack {
                        Button("Retry restore") { adjustment.restore() }.buttonStyle(.borderedProminent)
                        Spacer()
                        openDisplays
                    }
                }
                if !adjustment.message.isEmpty {
                    Text(adjustment.message).font(.callout).textSelection(.enabled)
                }
                if settingsError { Text("Open System Settings → Displays to choose a colour profile.") }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(6)
        }
    }

    private var openDisplays: some View {
        Button("Open Displays…") {
            guard let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") else { return }
            settingsError = !NSWorkspace.shared.open(url)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            displayControls
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Group {
                        HStack {
                            Text("Adjustments").font(.headline)
                            Spacer()
                            presets
                            Button("Reset") { apply(.init()) }
                                .disabled(preview == .init() && presetName.isEmpty)
                        }
                        control("Shadows", $preview.shadows)
                        control("Highlights", $preview.highlights)
                        control("Gamma", $preview.gamma, gamma: true)
                        control("Warmth", $preview.warmth)
                    }
                    .disabled(adjustment.active)
                    if !adjustment.active {
                        Divider()
                        ToneBoard(original: photo?.original, adjusted: adjusted, preview: preview, large: false)
                        photoControls
                    }
                    Divider()
                    if unreadablePresets {
                        HStack {
                            Text("The saved presets could not be read.")
                            Button("Clear saved presets…", role: .destructive) { confirmReset = true }
                                .confirmationDialog("Clear all unreadable presets?", isPresented: $confirmReset) {
                                    Button("Clear saved presets", role: .destructive) {
                                        storedPresets = Data()
                                        library = .init()
                                        unreadablePresets = false
                                    }
                                }
                        }
                    } else {
                        saveControls
                    }
                }.padding(6)
            }
        }
        .onAppear {
            refresh()
            do { library = try SystemToneLibrary(data: storedPresets) }
            catch { unreadablePresets = true }
        }
        .onDisappear {
            adjustment.restore()
            session.stop()
            imageTask?.cancel()
            imageTask = nil
        }
        .onChange(of: preview) {
            session.stop()
            presetStatus = ""
            renderPhoto()
        }
        .onChange(of: selected) {
            session.stop()
            adjustment.select(selectedID)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            session.stop()
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSScreen.colorSpaceDidChangeNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in session.stop() }
        .onReceive(QSession.interruptionsPublisher) { _ in
            adjustment.restore()
            session.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            adjustment.restore()
            session.stop()
        }
    }

    private var presets: some View {
        Menu("Presets") {
            if !library.items.isEmpty {
                Section("Saved on this Mac") {
                    ForEach(library.items) { item in
                        Button(item.name) { apply(item.tone, name: item.name) }
                    }
                }
            }
            Section("Built in") {
                Button("Shadow detail") { apply(.init(shadows: 62, highlights: -24, gamma: 1.09, warmth: -8)) }
                Button("Warm") { apply(.init(shadows: 25, highlights: -35, gamma: 1.03, warmth: 38)) }
                Button("Soft highlights") { apply(.init(shadows: 10, highlights: -55, warmth: -6)) }
            }
        }.fixedSize()
    }

    private func apply(_ tone: SystemTonePreview, name: String = "") {
        preview = tone
        presetName = name
        presetStatus = ""
    }

    @ViewBuilder private var saveControls: some View {
        let current = library.find(presetName)
        HStack {
            TextField("Preset name", text: $presetName)
                .textFieldStyle(.roundedBorder)
                .onChange(of: presetName) { presetStatus = "" }
            Button(QLanguage.label(current == nil ? "Save preset" : "Update preset")) {
                do {
                    var edited = library
                    try edited.save(preview, named: presetName)
                    storedPresets = try edited.encoded()
                    library = edited
                    presetStatus = String(localized: "Saved in Presets.")
                } catch { presetStatus = error.localizedDescription }
            }
            .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || current?.tone == preview)
            if let current {
                Button("Delete…", role: .destructive) { confirmDelete = true }
                    .confirmationDialog("Delete “\(current.name)”?", isPresented: $confirmDelete) {
                        Button("Delete preset", role: .destructive) {
                            do {
                                var edited = library
                                edited.remove(current)
                                storedPresets = try edited.encoded()
                                library = edited
                                presetName = ""
                            } catch { presetStatus = error.localizedDescription }
                        }
                    }
            }
        }
        if !presetStatus.isEmpty { Text(presetStatus).font(.callout).foregroundStyle(MacInk.hint) }
    }

    @ViewBuilder private var photoControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack { photoPicker; Spacer(); largePreview }
            VStack(alignment: .leading) { photoPicker; largePreview }
        }
        if !imageError.isEmpty { Text(imageError).font(.callout) }
    }

    private var photoPicker: some View {
        HStack {
            Button(QLanguage.label(photo == nil ? "Choose photo…" : "Change photo…"), action: choosePhoto)
                .disabled(photo == nil && imageTask != nil)
            if photo != nil {
                Button("Remove") {
                    session.stop()
                    imageTask?.cancel()
                    imageTask = nil
                    photo = nil
                    adjusted = nil
                    imageError = ""
                }
            }
            if photo == nil && imageTask != nil { ProgressView().controlSize(.small) }
        }
    }

    @ViewBuilder private var largePreview: some View {
        if session.remaining > 0 {
            Button("End preview · \(session.remaining) s") { session.stop() }
        } else {
            Button("Large preview · 10 s", action: showPreview)
                .disabled(!screens.indices.contains(selected) || imageTask != nil || (photo != nil && adjusted == nil))
        }
    }

    private func choosePhoto() {
        session.stop()
        Q.pickFile([.image]) { loadSelectedPhoto($0) }
    }

    private func loadSelectedPhoto(_ url: URL) {
        imageTask?.cancel()
        imageError = ""
        photo = nil
        adjusted = nil
        imageTask = Task {
            do {
                let result = try await SystemPreviewPhoto.load(url)
                try Task.checkCancellation()
                photo = result
                imageTask = nil
                renderPhoto()
            } catch {
                if !Task.isCancelled { imageError = error.localizedDescription; imageTask = nil }
            }
        }
    }

    private func renderPhoto() {
        guard let photo else { return }
        renderer.request(preview)
        guard imageTask == nil else { return }
        imageError = ""
        imageTask = Task {
            do {
                try await renderer.render(photo) { adjusted = $0 }
                imageTask = nil
            } catch {
                if !Task.isCancelled {
                    adjusted = nil
                    imageError = error.localizedDescription
                    imageTask = nil
                }
            }
        }
    }

    private func showPreview() {
        guard screens.indices.contains(selected) else { return }
        let screen = screens[selected]
        let frame = screen.visibleFrame.insetBy(dx: 30, dy: 30)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false, screen: screen)
        window.isReleasedWhenClosed = false
        window.title = String(localized: "QUANT · Colour preview · \(screen.localizedName)")
        window.contentView = NSHostingView(rootView: TimedToneBoard(session: session, original: photo?.original,
                                                                   adjusted: adjusted, preview: preview))
        window.setFrame(frame, display: false)
        window.delegate = session
        session.start {
            window.delegate = nil
            window.close()
        }
        window.makeKeyAndOrderFront(nil)
    }

    private func refresh() {
        let previous = selectedID
        screens = NSScreen.screens
        selected = screens.firstIndex(where: { displayID($0) == previous }) ?? 0
        adjustment.select(selectedID)
    }

    private func control(_ name: String, _ value: Binding<Double>, gamma: Bool = false) -> some View {
        HStack {
            Text(QLanguage.label(name)).frame(width: 76, alignment: .leading)
            QStepSlider(QLanguage.label(name), value: value, in: gamma ? 0.6...1.8 : -100...100, step: gamma ? 0.01 : 1)
                .frame(maxWidth: .infinity, minHeight: 22)
            Text(value.wrappedValue.formatted(.number.precision(.fractionLength(gamma ? 2 : 0))))
                .monospacedDigit().frame(width: 40, alignment: .trailing)
        }
    }
}

private struct TimedToneBoard: View {
    @ObservedObject var session: SystemPreviewSession
    let original, adjusted: CGImage?
    let preview: SystemTonePreview

    var body: some View {
        VStack(spacing: 20) {
            ToneBoard(original: original, adjusted: adjusted, preview: preview, large: true)
            HStack {
                Text("Preview only · Closes in \(session.remaining) s").monospacedDigit()
                Button("End preview") { session.stop() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ToneBoard: View {
    let original, adjusted: CGImage?
    let preview: SystemTonePreview
    let large: Bool

    var body: some View {
        VStack(spacing: large ? 16 : 8) {
            if let original, let adjusted {
                HStack(spacing: 12) {
                    picture(original, name: "Reference")
                    picture(adjusted, name: "Preview")
                }
                .frame(maxHeight: large ? .infinity : 150)
            }
            strips("Reference", .init())
            strips("Preview", preview)
        }
    }

    private func picture(_ image: CGImage, name: String) -> some View {
        Image(image, scale: 1, label: Text(QLanguage.label(name)))
            .resizable().scaledToFit()
            .frame(maxWidth: .infinity)
            .overlay(alignment: .bottomLeading) {
                Text(QLanguage.label(name)).font(.caption).padding(5).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
            }
    }

    private func strips(_ name: String, _ curve: SystemTonePreview) -> some View {
        let levels: [Double] = [0, 0.02, 0.04, 0.08, 0.12, 0.18, 0.25, 0.35, 0.5, 0.65, 0.75, 0.82, 0.88, 0.92, 0.96, 0.98, 1]
        let colours: [(Double, Double, Double)] = [
            (0.82, 0.16, 0.2), (1, 0.55, 0.18), (0.99, 0.85, 0.26), (0.22, 0.72, 0.32),
            (0.1, 0.7, 0.74), (0.16, 0.36, 0.79), (0.46, 0.23, 0.68), (0.83, 0.24, 0.56)
        ]
        return HStack {
            Text(QLanguage.label(name)).frame(width: 76, alignment: .leading)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(levels, id: \.self) { x in curve.colour((x, x, x)) }
                }
                HStack(spacing: 0) {
                    ForEach(colours.indices, id: \.self) { i in curve.colour(colours[i]) }
                }
            }
            .frame(height: large ? (original == nil ? 150 : 78) : 40)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .accessibilityHidden(true)
        }
    }
}
