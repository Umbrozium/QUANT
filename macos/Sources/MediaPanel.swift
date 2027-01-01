import SwiftUI
import UniformTypeIdentifiers

private extension MacTool {
    var mediaControlTitle: String {
        switch id {
        case "speed", "tempo": return String(localized: "Speed")
        case "fps": return String(localized: "Frames per second")
        case "vsize": return String(localized: "Output height")
        case "turn": return String(localized: "Orientation")
        case "vcrop": return String(localized: "Aspect ratio")
        case "repeat": return String(localized: "Total plays")
        case "normalize": return String(localized: "Target loudness (LUFS)")
        case "denoise": return String(localized: "Noise reduction")
        case "mono": return String(localized: "Source channel")
        case "bass": return String(localized: "Bass gain")
        case "fade": return String(localized: "Fade duration")
        case "silence": return String(localized: "Pause removal")
        default: return label ?? "Format"
        }
    }
}

struct MediaPanel: View {
    let tool: MacTool
    let hasEngine = Q.executable("quant-mac-engine") != nil
    let hasFFmpeg = Q.executable("ffmpeg") != nil

    @State private var sources = [URL]()
    @State private var megaFormats = MediaFormats.all
    @State private var inspection = MediaInspection.checking
    @State private var revision = 0
    private var info: MediaInfo? { inspection.info }
    @State private var option: String
    @State private var quality = "normal"
    @State private var preserveHEVC = true
    @State private var covering = false
    @State private var cover = VideoCover()
    @State private var losslessWebP = false
    @State private var modelChoice: Bool?
    @State private var modelReady = false
    @State private var modelError: String?
    @State private var checks = 0
    @State private var targeted = false
    @State private var importWarning: String?
    @State private var job: Task<Void, Never>?
    @State private var current = 0
    @State private var stopped = false
    @State private var results = [URL]()
    @State private var failures = [URL: String]()

    init(tool: MacTool) {
        self.tool = tool
        let initial = tool.id == "mega" ? "mp4" : tool.opt ?? ""
        _option = State(initialValue: initial)
    }

    private var useModel: Bool { modelChoice ?? (modelReady || (modelError == nil && hasEngine)) }
    private var value: String {
        if tool.id == "mega" { return "\(option):\(quality)" }
        if tool.id == "voicesplit" && !useModel { return "stereo" }
        return option
    }
    private var inputHint: String {
        if tool.id == "mega" { return String(localized: "Videos, audio, images or subtitles") }
        return tool.group == "audio" ? String(localized: "Audio or video files") : String(localized: "MP4, MOV, MKV, WebM and other videos")
    }
    private var destination: URL {
        let folder: String
        switch tool.id {
        case "mega": folder = MediaFormats.folder(for: option)
        case "frame": folder = covering ? "Videos" : "Images"
        default: folder = tool.group == "audio" ? "Audio" : "Videos"
        }
        return Q.outputDirectory.appendingPathComponent(folder, isDirectory: true)
    }
    private var warning: String? {
        if !hasFFmpeg { return String(localized: "FFmpeg is missing. Check the tools in Settings.") }
        if covering && sources.count > 1 {
            return String(localized: "Choose one video to cover areas.")
        }
        if tool.id == "fit" && Q.executable("ffprobe") == nil { return String(localized: "Fit requires FFprobe. Check the tools in Settings.") }
        if tool.id == "mega" && megaFormats.isEmpty {
            return String(localized: "These files have no common output format. Convert them in separate batches.")
        }
        if tool.id == "voicesplit", useModel, let modelError { return modelError }
        if !hasEngine && MediaJob.needsEngine(for: tool.id, option: value) {
            return String(localized: "The QUANT media engine is missing. Check the tools in Settings or reinstall QUANT.")
        }
        guard let valid = tool.mediaOption(value) else {
            if let range = tool.range {
                let lo = Int(range.lowerBound), hi = Int(range.upperBound)
                if tool.id == "frame" {
                    let step = tool.frameTime(tool.increment, locale: .current)
                    return String(localized: "Enter \(lo) to \(hi) seconds in steps of \(step) s.")
                }
                if tool.id == "fit" { return String(localized: "Enter a whole number from \(lo) to \(hi) MB.") }
                return String(localized: "Enter a whole number from \(lo) to \(hi).")
            }
            return String(localized: "Choose an output setting.")
        }
        guard sources.count == 1 else { return nil }
        return inspection.warning(for: tool, option: option, valid: valid)
    }

    private var canStart: Bool {
        inspection.permitsStart(fileCount: sources.count) && warning == nil &&
            (!covering || cover.isReady) &&
            (tool.id != "voicesplit" || !useModel || modelReady)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 14) {
                filePicker
                    .dropDestination(for: URL.self) { urls, _ in
                        guard job == nil else { return false }
                        return add(urls)
                    } isTargeted: { targeted = $0 }
                if let importWarning { notice(importWarning) }
                settings
                if let warning { notice(warning) }
            }
            .disabled(job != nil)
            if job == nil {
                HStack(spacing: 12) {
                    Button(covering ? String(localized: "Save covered copy") : tool.action ?? String(localized: "Convert")) { start() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(!canStart)
                    Label((destination.path as NSString).abbreviatingWithTildeInPath, systemImage: "folder")
                        .font(.callout).foregroundStyle(MacInk.hint)
                        .lineLimit(1).truncationMode(.middle).help(destination.path)
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(stopped ? String(localized: "Cancelling…") : String(localized: "Processing \(current) of \(sources.count)"))
                        .monospacedDigit()
                    if sources.indices.contains(current - 1) {
                        Text(sources[current - 1].lastPathComponent)
                            .lineLimit(1).truncationMode(.middle).foregroundStyle(MacInk.hint)
                    }
                    Spacer(minLength: 4)
                    Button("Cancel") { stopped = true; job?.cancel() }.disabled(stopped)
                }
            }
            if stopped && job == nil { Text("Cancelled. Completed files are kept.").foregroundStyle(MacInk.hint) }
            if !results.isEmpty || !failures.isEmpty { report }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: revision) {
            guard let first = sources.first else { return }
            let version = revision
            let result = await MediaInspection.read(first)
            if !Task.isCancelled, version == revision { inspection = result }
        }
        .task(id: checks) {
            guard tool.id == "voicesplit" else { return }
            modelError = nil
            do {
                _ = try await Q.run("quant-mac-engine", ["--check", "voicesplit"])
                modelReady = true
            } catch {
                guard !Task.isCancelled else { return }
                modelReady = false
                modelError = error.localizedDescription
            }
        }
        .task(id: option == "webp") {
            guard tool.id == "mega", option == "webp",
                  let encoders = try? await Q.run("ffmpeg", ["-hide_banner", "-encoders"]) else { return }
            losslessWebP = !encoders.split(whereSeparator: \.isWhitespace).contains("libwebp")
        }
        .fileOperation(.exporting, task: $job)
    }

    private func notice(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }

    @ViewBuilder private var filePicker: some View {
        if let first = sources.first {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        let input = MediaJob(tool: tool, source: first, value: value, output: Q.outputDirectory)
                        let hdr = info?.video?.hdr == true
                        MediaThumbnail(request: input.preview, hdr: hdr).id(hdr)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(first.lastPathComponent).font(.headline).lineLimit(1)
                                .truncationMode(.middle).help(first.path)
                            switch inspection {
                            case .checking:
                                Text("Checking media tracks…").font(.callout).foregroundStyle(MacInk.hint)
                            case .ready(let info):
                                Text(info.summary).font(.callout).foregroundStyle(MacInk.hint).lineLimit(2)
                            case .unavailable:
                                Text("Track details need FFprobe.").font(.callout).foregroundStyle(MacInk.hint)
                            case .unreadable:
                                Text("Couldn’t read this file. Check its format and access.")
                                    .font(.callout).foregroundStyle(MacInk.hint)
                                Button("Check again") { inspectAgain() }.controlSize(.small)
                            }
                            if sources.count > 1 {
                                Text("First of \(sources.count) files").font(.caption).foregroundStyle(MacInk.hint)
                            }
                        }
                        Spacer(minLength: 0)
                        removeButton(first)
                    }
                    if sources.count > 1 {
                        DisclosureGroup("Other files (\(sources.count - 1))") {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(sources.dropFirst(), id: \.self) { url in
                                    HStack {
                                        Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
                                        Spacer()
                                        removeButton(url)
                                    }
                                }
                            }.padding(.top, 6)
                        }
                    }
                    Divider()
                    HStack(spacing: 10) {
                        Button("Add files…", action: choose)
                        Text("or drop more files here").font(.callout).foregroundStyle(MacInk.hint)
                        Spacer()
                        Button("Clear") { updateSelection([]) }
                    }
                }.padding(6)
            }
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.tint.opacity(targeted ? 1 : 0), lineWidth: 2))
        } else {
            Button(action: choose) {
                VStack(spacing: 7) {
                    Image(systemName: "square.and.arrow.down").font(.title).foregroundStyle(.tint)
                    Text("Choose files or drop them here").font(.headline)
                    Text(inputHint).font(.callout).foregroundStyle(MacInk.hint)
                }
                .frame(maxWidth: .infinity, minHeight: 124)
                .background(.tint.opacity(targeted ? 0.13 : 0.035), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(
                    targeted ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.secondary.opacity(0.45)),
                    style: StrokeStyle(lineWidth: 1.25, dash: [6, 4])))
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }

    private func removeButton(_ url: URL) -> some View {
        Button {
            updateSelection(sources.filter { $0 != url })
        } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(MacInk.hint) }
            .buttonStyle(.plain).help("Remove from list")
            .accessibilityLabel("Remove \(url.lastPathComponent) from list")
    }

    private func choose() {
        var types: [UTType] = [.movie, .video]
        var extensions = MediaFormats.videoInput
        if tool.group == "audio" { types.append(.audio); extensions += MediaFormats.audioInput }
        if tool.id == "mega" { extensions = MediaFormats.megaInput }
        types += extensions.compactMap { UTType(filenameExtension: $0) }
        Q.pickFiles(types, multiple: true) { _ = add($0) }
    }

    private func add(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return false }
        var unique = Set(sources)
        var skipped = 0
        var updated = sources
        for url in urls {
            guard url.isFileURL, !url.hasDirectoryPath,
                  tool.id != "mega" || MediaFormats.megaInput.contains(url.pathExtension.lowercased()) else {
                skipped += 1
                continue
            }
            let local = url.standardizedFileURL
            if unique.insert(local).inserted { updated.append(local) }
        }
        let changed = updated != sources
        if changed { updateSelection(updated) }
        importWarning = skipped > 0 ? String(localized: "Skipped \(skipped) unsupported items. Choose local files.") : nil
        return changed
    }

    private func inspectAgain() {
        inspection = .checking
        revision += 1
    }

    private func updateSelection(_ updated: [URL]) {
        if updated.first != sources.first {
            inspectAgain()
            // A mask belongs to the selected picture. Never carry it to another video.
            cover = VideoCover()
        }
        sources = updated
        importWarning = nil
        if tool.id == "mega" {
            // Calculate once per selection, not on every batch progress update.
            megaFormats = MediaFormats.choices(for: updated)
            if !megaFormats.contains(option), let first = megaFormats.first { option = first }
        }
        resetReport()
    }

    private func resetReport() {
        stopped = false
        failures.removeAll()
        results.removeAll()
    }

    private func start() {
        guard job == nil, canStart else { return }
        resetReport()
        current = 1
        let output = Q.outputDirectory
        let commands = sources.map {
            MediaJob(tool: tool, source: $0, value: value, output: output, preserveHEVC: preserveHEVC,
                     cover: covering ? cover : nil)
        }
        job = QFileJobs.start {
            defer { job = nil }
            await MediaJob.runBatch(commands, onStart: { current = $0 }) { input, result in
                switch result {
                case .success(let files): results += files
                case .failure(let partial as MediaPartialExport):
                    results += partial.files
                    failures[input] = partial.localizedDescription
                case .failure(let error): failures[input] = error.localizedDescription
                }
            }
        }
    }

    private var report: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            if results.count > 1 {
                Text("\(results.count) files saved").font(.headline)
            }
            ForEach(results, id: \.self) { url in ResultFile(url: url) }
            ForEach(sources.filter { failures[$0] != nil }, id: \.self) { url in
                VStack(alignment: .leading, spacing: 4) {
                    Label(url.lastPathComponent, systemImage: "exclamationmark.triangle.fill")
                        .lineLimit(1).truncationMode(.middle).font(.headline)
                    Text(failures[url] ?? "").font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 4)
            }
        }
    }
}

private extension MediaPanel {
    var settings: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if tool.id == "frame" {
                    frameOptions
                } else if tool.id == "mega" {
                    megaOptions
                } else if tool.id == "voicesplit" {
                    splitOptions
                } else {
                    if let options = tool.options {
                        segmentedOptions(options)
                    } else if let range = tool.range {
                        numberOptions(range)
                    }
                    if let hint = tool.hint { secondary(hint) }
                }
                if sources.count == 1, inspection.downmixesSurround(for: tool, option: option) {
                    secondary(String(localized: "MP3 mixes surround sound down to stereo. To keep all channels, extract as WAV or FLAC."))
                }
                if !sources.isEmpty, let note = inspection.trackNote(for: tool, option: option, batch: sources.count > 1) {
                    secondary(note)
                }
                if tool.id == "mute", sources.count > 1 || info?.video?.codec_name == "hevc" {
                    if sources.count > 1 || info?.video?.canCopyToSilentMP4(preserveHEVC: true) == true {
                        Toggle("Keep HEVC when possible", isOn: $preserveHEVC)
                        secondary(String(localized: "Copies compatible HEVC video without quality loss. Turn off to use H.264 for older players."))
                    } else {
                        secondary(String(localized: "This HEVC video needs to be converted to H.264 to save a silent MP4."))
                    }
                }
                if inspection.reducesHDR(for: tool, option: option) {
                    notice(String(localized: "This HDR preview is adjusted for standard displays. Re-encoding as 8-bit video may cause bands in gradients."))
                }
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder var frameOptions: some View {
        Picker("Frame action", selection: $covering) {
            Text("Save frame").tag(false)
            Text("Cover areas").tag(true)
        }.pickerStyle(.segmented)
        if let range = tool.range { numberOptions(range) }
        if covering {
            if sources.count == 1, let source = sources.first {
                let job = MediaJob(tool: tool, source: source, value: value, output: Q.outputDirectory)
                VideoCoverEditor(cover: $cover, request: job.preview, hdr: info?.video?.hdr == true)
            }
            Text("Saves an 8-bit MP4 with the first video and audio tracks. Other tracks and metadata are removed.")
                .font(.callout).foregroundStyle(MacInk.hint)
            if info?.video?.hdr == true {
                Text("This HDR preview is adjusted for standard displays. Re-encoding as 8-bit video may cause bands in gradients.")
                    .font(.callout).foregroundStyle(MacInk.warning)
            }
        } else if let hint = tool.hint {
            secondary(hint)
        }
    }

    func secondary(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(MacInk.hint)
            .fixedSize(horizontal: false, vertical: true)
    }

    func segmentedOptions(_ options: [String: String]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(tool.mediaControlTitle).font(.headline)
            Picker(tool.mediaControlTitle, selection: $option) {
                ForEach(tool.keys, id: \.self) { key in
                    Text(options[key] ?? key).tag(key)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
        }
    }

    func numberOptions(_ range: ClosedRange<Double>) -> some View {
        let frame = tool.id == "frame"
        let amount = Binding<Double>(get: {
            let current = Double(option.replacingOccurrences(of: ",", with: ".")) ?? range.lowerBound
            return current.isFinite ? min(max(current, range.lowerBound), range.upperBound) : range.lowerBound
        }, set: { newValue in
            let value = tool.nearestStep(newValue)
            option = frame ? tool.frameTime(value, locale: .current) : String(Int(value.rounded()))
        })
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(tool.mediaControlTitle).font(.headline)
                Spacer()
                TextField(tool.mediaControlTitle, text: $option)
                    .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                    .monospacedDigit().frame(width: 92)
                Stepper(tool.mediaControlTitle, value: amount, in: range, step: tool.increment)
                    .labelsHidden()
            }
            if frame, let end = info?.lastSeekTime(for: tool), end > range.lowerBound {
                // Round in the binding so a long clip does not create millions of slider tick marks.
                Slider(value: Binding(get: { min(amount.wrappedValue, end) }, set: { amount.wrappedValue = $0 }),
                       in: range.lowerBound...end) { Text("Frame time in seconds") }
                       minimumValueLabel: { Text("\(Int(range.lowerBound)) s") }
                       maximumValueLabel: { Text("\(tool.frameTime(end, locale: .current)) s") }
                       .monospacedDigit().labelsHidden()
            } else if tool.id == "volume" {
                Slider(value: amount, in: range) { Text("Volume") }
                    minimumValueLabel: { Text("\(Int(range.lowerBound))%") }
                    maximumValueLabel: { Text("\(Int(range.upperBound))%") }
                    .labelsHidden()
            }
        }
    }

    @ViewBuilder var megaOptions: some View {
        let formats = megaFormats
        if !formats.isEmpty {
            HStack {
                Text("Output format").font(.headline)
                Spacer()
                Picker("Output format", selection: $option) {
                    formatSection("Video", MediaFormats.video, formats)
                    formatSection("Audio", MediaFormats.audio, formats)
                    formatSection("Images", MediaFormats.image, formats)
                    formatSection("Subtitles", MediaFormats.subtitle, formats)
                }
                .labelsHidden().pickerStyle(.menu).frame(width: 162)
            }
            if option == "webp" && losslessWebP {
                secondary(String(localized: "This Mac uses lossless WebP encoding."))
            } else if !["wav", "flac", "caf", "aiff", "png", "bmp", "tiff", "ico", "tga", "ppm", "srt", "vtt", "ass"].contains(option) {
                Picker("Quality", selection: $quality) {
                    Text("Small file").tag("small")
                    Text("Normal").tag("normal")
                    Text("High").tag("high")
                }.pickerStyle(.segmented)
            }
            if MediaFormats.image.contains(option) {
                secondary(option == "pdf" ? String(localized: "Creates a one-page PDF from each file’s first frame.") : String(localized: "Saves the first frame of each file."))
            } else if MediaFormats.subtitle.contains(option) {
                secondary(String(localized: "Uses the first text subtitle track in each file."))
            } else if MediaFormats.audio.contains(option) {
                secondary(String(localized: "Converts the first audio track in each file."))
            } else {
                secondary(String(localized: "Each file is converted separately. Your originals stay untouched."))
            }
        }
    }

    @ViewBuilder func formatSection(_ name: String, _ group: [String], _ formats: [String]) -> some View {
        let visible = group.filter { formats.contains($0) }
        if !visible.isEmpty {
            Section(QLanguage.label(name)) {
                ForEach(visible, id: \.self) { ext in Text(ext.uppercased()).tag(ext) }
            }
        }
    }

    @ViewBuilder var splitOptions: some View {
        Picker("Method", selection: Binding(get: { useModel }, set: { modelChoice = $0 })) {
            Text("Stereo dialogue").tag(false)
            Text("Spleeter").tag(true)
        }.pickerStyle(.segmented)
        if useModel {
            if let options = tool.options { segmentedOptions(options) }
            secondary(String(localized: "Saves separate FLAC tracks using local models. Music and effects may overlap."))
            if modelError != nil {
                Button("Check models again") { checks += 1 }
            } else if !modelReady {
                HStack {
                    ProgressView().controlSize(.small)
                    secondary(String(localized: "Checking local Spleeter models…"))
                }
            }
        } else {
            secondary(String(localized: "Saves the center of a stereo mix and the remaining sound as two FLAC files. If the voice is louder on one side, try Spleeter."))
        }
    }
}

struct MediaThumbnail: View {
    let request: MediaJob.Preview?
    let hdr: Bool
    var width: CGFloat? = 108
    var height: CGFloat = 68
    @State private var rendered: (request: MediaJob.Preview, image: NSImage)?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7).fill(.quaternary)
            if let request, let rendered, rendered.request.source == request.source {
                let pending = rendered.request != request
                Image(nsImage: rendered.image).resizable().scaledToFit().opacity(pending ? 0.4 : 1)
                if pending { ProgressView().controlSize(.small) }
            } else {
                Image(systemName: request == nil ? "doc" : "film").font(.title).foregroundStyle(MacInk.hint)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .accessibilityHidden(true)
        .task(id: request) {
            guard let request else { rendered = nil; return }
            guard rendered?.request != request else { return }
            if rendered?.request.source != request.source { rendered = nil }
            do {
                try await Task.sleep(for: .milliseconds(180))
                let preview = try await request.displayImage(hdr: hdr)
                try Task.checkCancellation()
                rendered = preview.map { (request, NSImage(cgImage: $0, size: .zero)) }
            } catch {
                // A cancelled request may finish after a newer frame is ready.
                if !Task.isCancelled { rendered = nil }
            }
        }
    }
}
