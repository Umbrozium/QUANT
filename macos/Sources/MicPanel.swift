import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct MicPanel: View {
    let id: String
    @StateObject private var studio: MicController
    @State private var openingInstaller = false

    init(id: String) {
        self.id = id
        _studio = StateObject(wrappedValue: MicController(id: id))
    }

    @MainActor static func prepareForQuit() async {
        await MicController.prepareForQuit()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if id == "voice" {
                Picker("Source", selection: $studio.useFile) {
                    Text("Microphone").tag(false)
                    Text("Audio file").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(studio.activity != .idle)
                .onChange(of: studio.useFile) { _, _ in
                    studio.useModel = false
                    studio.error = nil
                    studio.result = nil
                }
            }

            if studio.useFile { fileControls }
            else { microphoneControls.disabled(studio.activity.fileBusy) }

            if id == "voice", !studio.useFile { virtualMicrophone }
            if !studio.modelFile { effects }

            if let error = studio.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(MacInk.warning).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if studio.activity == .idle, !studio.useFile { CaptureRecovery(kind: .microphone) }
            if let result = studio.result {
                ResultFile(url: result)
                if id == "narration" { narrationCopy }
            }
            if id == "voice" && !studio.modelFile {
                Text("Pitch is in semitones.")
                    .font(.callout).foregroundStyle(MacInk.hint)
            }
        }
        .activeWork(.exporting, when: studio.activity == .exporting)
        .task { await studio.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if id == "voice", !studio.useFile, studio.activity == .idle {
                Task { await studio.refresh() }
            }
        }
        .onChange(of: studio.tuning) { _, _ in studio.apply() }
        .onReceive(NotificationCenter.default.publisher(for: QSession.windowClosed)) { _ in studio.stop() }
        .onDisappear { studio.stop() }
    }

    @ViewBuilder private var narrationCopy: some View {
        if let file = studio.cleanedTake {
            ResultFile(url: file)
        } else if studio.activity == .exporting {
            HStack {
                ProgressView().controlSize(.small)
                Text("Reducing background noise…")
                Spacer()
                Button("Cancel") { studio.stop() }
            }
        } else {
            VStack(alignment: .leading, spacing: 5) {
                Button("Save noise-reduced copy", systemImage: "waveform") {
                    studio.cleanNarration(in: Q.outputDirectory)
                }
                .disabled(studio.activity != .idle)
                Text("For speech. May soften quiet sounds. The original WAV stays unchanged.")
                    .font(.callout).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var effects: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(id == "voice" ? "Voice effects" : "Signal processing").font(.headline)
                    Spacer()
                    Button("Reset") {
                        studio.tuning = MicTuning(lowCut: id == "narration", level: id == "narration",
                                                  listen: studio.tuning.listen, volume: studio.tuning.volume)
                    }
                    .controlSize(.small)
                }
                if id == "voice" {
                    HStack(spacing: 8) {
                        preset("Natural", 0, 0, 0)
                        preset("Deep", -5, -4, 0)
                        preset("Bright", 4, 5, 0)
                        preset("Tiny", 9, 3, 5)
                        preset("Cave", -3, -3, 32)
                    }
                    .controlSize(.small)
                }
                parameter(id == "microphone" ? "QUANT gain" : "Gain", $studio.tuning.gain, -20...24, "dB",
                          step: id == "narration" ? 0.5 : 1)
                    .help("Adjust the sound level for QUANT playback and recordings.")
                if id == "voice" {
                    parameter("Pitch", $studio.tuning.pitch, -12...12, "st")
                    parameter("Brightness", $studio.tuning.brightness, -12...12, "dB")
                    parameter("Echo", $studio.tuning.echo, 0...45, "%")
                }
                Divider()
                HStack(spacing: 20) {
                    Toggle("Low cut · 80 Hz", isOn: $studio.tuning.lowCut)
                        .help("Reduce low-frequency rumble.")
                    Toggle("Level voice", isOn: $studio.tuning.level)
                        .help("Compress loud peaks and lift quieter speech.")
                    Toggle("Noise gate", isOn: $studio.tuning.gate)
                        .help("Attenuate quiet sounds below −48 dBFS.")
                }
            }
            .padding(8)
        }
        .disabled(studio.calibrating || (studio.activity != .idle && !studio.activity.live))
    }

    private var microphoneControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Picker("Input", selection: $studio.device) {
                        Text("System default").tag(AudioDeviceID(0))
                        ForEach(studio.devices) { device in Text(device.name).tag(device.id) }
                    }
                    Button { Task { await studio.refresh() } } label: {
                        Label("Refresh inputs", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }.help("Refresh inputs")
                }
                .disabled(studio.activity != .idle)
                meter
                HStack {
                    Toggle("Monitor (use headphones)", isOn: $studio.tuning.listen)
                    Spacer(minLength: 10)
                    QStepSlider(QLanguage.label("Monitor volume"), value: $studio.tuning.volume, in: 0...100, unit: "%")
                        .frame(maxWidth: 160, minHeight: 22)
                        .disabled(!studio.tuning.listen)
                    Text("\(Int(studio.tuning.volume))%")
                        .monospacedDigit().foregroundStyle(MacInk.hint).frame(width: 40, alignment: .trailing)
                }
                .disabled(studio.activity == .starting || studio.activity == .stopping || studio.calibrating)
                HStack(spacing: 10) {
                    if studio.activity.capturing {
                        let paused = studio.activity == .paused
                        Button("Stop & save", systemImage: "stop.fill") { studio.stop() }
                            .buttonStyle(.borderedProminent)
                        Button(paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill") {
                            studio.setPaused(!paused)
                        }
                        Spacer()
                        Label(paused ? "Paused" : "Recording", systemImage: paused ? "pause.circle" : "record.circle")
                            .foregroundStyle(paused ? MacInk.hint : .problem)
                        Text(elapsed).monospacedDigit().font(.headline)
                    } else if studio.activity == .starting || studio.activity == .stopping {
                        ProgressView().controlSize(.small)
                        Text(studio.activity == .starting ? "Starting input…" : "Stopping input…")
                    } else {
                        if studio.activity == .metering || studio.calibrating {
                            if !studio.calibrating { recordButton.buttonStyle(.borderedProminent) }
                            if studio.sending == nil {
                                Button("Stop input", systemImage: "stop.fill") { studio.stop() }
                            }
                            Spacer()
                            if studio.calibrating {
                                ProgressView(value: studio.reading.seconds, total: 5)
                                    .accessibilityLabel("Measuring gain")
                                Text("Measuring gain")
                            } else {
                                Label(studio.tuning.listen ? "Monitoring" : "Measuring", systemImage: "waveform")
                                    .foregroundStyle(MacInk.hint)
                            }
                        } else if id == "narration" {
                            recordButton.buttonStyle(.borderedProminent)
                            testButton
                            Button("Measure gain", systemImage: "waveform") {
                                studio.start(.measureGain)
                            }
                            .help("Measure five seconds of speech. Nothing is recorded or played back.")
                        } else {
                            testButton.buttonStyle(.borderedProminent)
                            recordButton
                        }
                    }
                }
                if let gain = studio.suggestedGain, studio.activity == .idle, id == "narration" {
                    HStack {
                        Text("Suggested gain \(gain.formatted(.number.precision(.fractionLength(1)))) dB")
                        Button("Apply gain") { studio.applySuggestedGain() }
                    }
                }
                Text(studio.calibrating
                    ? String(localized: "Speak normally for five seconds and include a short pause. Nothing is saved.")
                    : inputHint)
                    .font(.callout).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
        }
    }

    private var virtualMicrophone: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Virtual microphone", systemImage: "mic.fill").font(.headline)
                    Spacer()
                    if studio.sending == nil {
                        Button { Task { await studio.refresh() } } label: {
                            Label("Refresh devices", systemImage: "arrow.clockwise")
                        }.disabled(studio.activity != .idle)
                    } else {
                        Button(studio.activity.capturing ? "Stop sending & save WAV" : "Stop sending",
                               systemImage: "stop.fill") { studio.stop() }
                            .buttonStyle(.borderedProminent)
                            .disabled(studio.activity == .stopping)
                    }
                }
                if let target = studio.sending {
                    if studio.activity.live {
                        if studio.reading.virtualSignal {
                            Label("Sending to \(target.name)", systemImage: "dot.radiowaves.left.and.right")
                                .foregroundStyle(Color.red)
                        } else {
                            Label("Virtual microphone on · No signal detected", systemImage: "mic.fill")
                                .foregroundStyle(MacInk.warning)
                        }
                    }
                    Text("Select \(target.name) as the microphone in Discord, Zoom or OBS. Leaving this panel stops sharing.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                } else if !studio.virtualDevices.isEmpty {
                    HStack {
                        Picker("Device", selection: $studio.virtualUID) {
                            Text("Choose a virtual cable").tag("")
                            ForEach(studio.virtualDevices) { target in Text(target.name).tag(target.uid) }
                        }
                        Button("Start sending", systemImage: "waveform") {
                            if let target = studio.selectedVirtual { studio.start(.send(target)) }
                        }.disabled(studio.selectedVirtual == nil)
                    }.disabled(studio.activity != .idle)
                    Text(studio.activity == .idle
                        ? String(localized: "Other apps using this device can hear your processed voice, even with monitoring off.")
                        : String(localized: "Stop input before starting the virtual microphone."))
                        .font(.callout).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
                }
                if studio.sending == nil {
                    if studio.virtualDevices.isEmpty {
                        driverSetup
                    } else if studio.driverStatus != .manual {
                        DisclosureGroup("QUANT Microphone setup") { driverSetup.padding(.top, 4) }
                    }
                }
            }
            .padding(8)
        }
    }

    private var driverSetup: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch studio.driverStatus {
            case .offered:
                Text("Optional local test driver for all users. The unsigned installer requires administrator approval. Restart your Mac after installation.")
                Button("Open microphone installer…", systemImage: "shippingbox") {
                    Task { await openInstaller() }
                }.buttonStyle(.borderedProminent).disabled(openingInstaller || studio.activity != .idle)
            case .installed:
                if studio.virtualDevices.contains(where: { $0.uid == MicVirtualDevice.quantUID }) {
                    Text("QUANT Microphone is available. Select it in the receiving app and choose Start sending here.")
                } else {
                    Text("The driver is installed but the device is unavailable. Restart your Mac, then refresh devices.")
                }
                DisclosureGroup("Remove the driver") {
                    Text("Quit audio apps. Move only QUANTMicrophone.driver to the Trash in Finder, then restart your Mac.")
                    Button("Show driver in Finder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([MicInstaller.driver])
                    }.disabled(studio.activity != .idle)
                }
            case .conflict:
                Text("The microphone driver location is occupied or inaccessible. No changes were made.")
            case .manual:
                Text("Install the optional QUANT Microphone driver or a virtual cable such as BlackHole 2ch. Set it to 48 kHz in Audio MIDI Setup, then refresh devices.")
            }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @MainActor private func openInstaller() async {
        guard !openingInstaller, studio.activity == .idle else { return }
        openingInstaller = true
        defer { openingInstaller = false }
        do {
            let package = try MicInstaller().verifiedPackage()
            let installer = URL(fileURLWithPath: "/System/Library/CoreServices/Installer.app")
            _ = try await NSWorkspace.shared.open([package], withApplicationAt: installer, configuration: .init())
        } catch { studio.error = error.localizedDescription }
    }

    private var inputHint: String {
        if studio.sending != nil, studio.activity.capturing {
            return String(localized: "Pause affects only the WAV. The virtual microphone stays live until you stop and save.")
        }
        if studio.activity == .paused {
            return studio.tuning.listen
                ? String(localized: "Recording is paused. The microphone and audio monitoring are still on.")
                : String(localized: "Recording is paused. The microphone and level meter are still on.")
        }
        return studio.tuning.listen
            ? String(localized: "Monitoring uses your Mac’s current output. Use headphones to avoid feedback. Recordings save when you stop or leave.")
            : String(localized: "Aim for −12 to −6 dBFS. Recordings save as 48 kHz mono WAV when you stop or leave.")
    }

    private var recordButton: some View {
        Button("Record WAV", systemImage: "record.circle") { studio.record() }
    }

    private var testButton: some View {
        Button(studio.tuning.listen ? "Start monitoring" : "Test input", systemImage: "waveform") {
            studio.start(.meter)
        }
    }

    private var meter: some View {
        let peak = studio.reading.peakDB
        let level = max(0, min(1, (peak + 60) / 60))
        let number = peak <= -80 ? "−∞ dBFS" : String(format: "%.1f dBFS", locale: Locale.current, peak)
        return HStack {
            Text("Peak").foregroundStyle(MacInk.hint)
            ProgressView(value: level)
                .tint(peak > -1 ? Color.red : (peak > -6 ? Color.orange : Color.accentColor))
                .accessibilityLabel("Audio peak").accessibilityValue(number)
            Text(number).monospacedDigit().frame(width: 84, alignment: .trailing)
        }
    }

    private var elapsed: String {
        let seconds = Int(studio.reading.seconds)
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    private var fileControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("Choose audio…", systemImage: "folder") {
                        Q.pickFile([.audio]) { file in
                            studio.source = file
                            studio.useModel = false
                            studio.error = nil
                            studio.result = nil
                        }
                    }
                    .disabled(studio.activity != .idle)
                    Text(studio.source?.lastPathComponent ?? String(localized: "Choose a mono or stereo file."))
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(MacInk.hint)
                }
                Toggle("Use my local w-okada AI server for this file", isOn: $studio.useModel)
                    .disabled(studio.source == nil || studio.activity != .idle)
                    .onChange(of: studio.useModel) { _, _ in
                        studio.error = nil
                        studio.result = nil
                    }
                if studio.modelFile { modelOptions }
                if studio.activity.fileBusy {
                    HStack {
                        let playing = studio.activity == .playing
                        Text(playing ? "Playing" : (studio.activity == .exporting ? "Exporting…" : "Preparing…"))
                        ProgressView(value: studio.progress)
                        Button(playing ? "Stop preview" : "Cancel") { studio.stop() }
                    }
                } else {
                    HStack {
                        Button(studio.modelFile ? "Export WAV via w-okada" : "Export WAV",
                               systemImage: "square.and.arrow.down") {
                            studio.render(preview: false)
                        }
                        .buttonStyle(.borderedProminent)
                        Button(studio.modelFile ? "Preview via w-okada · \(studio.modelPreview.rawValue) s" : "Preview first 20 s",
                               systemImage: "play.fill") {
                            studio.render(preview: true)
                        }
                    }
                    .disabled(studio.source == nil || (studio.modelFile && MicAI.parsePort(studio.modelPort) == nil))
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var modelOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Start a trusted w-okada server on this Mac with an original synthetic voice. Set input and output to 48 kHz mono. The server and model are separate from QUANT.")
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Text("127.0.0.1").monospaced()
                Text("Port")
                TextField("Port", text: $studio.modelPort)
                    .frame(width: 108)
                    .disabled(studio.activity != .idle)
                Text("POST /test · PCM16").monospaced().foregroundStyle(MacInk.hint)
            }
            if MicAI.parsePort(studio.modelPort) == nil {
                Text("Enter a port from 1 to 65535.").foregroundStyle(MacInk.warning)
            }
            Picker("Preview length", selection: $studio.modelPreview) {
                ForEach(MicModelPreview.allCases, id: \.self) { Text("\($0.rawValue) s").tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .disabled(studio.activity != .idle)
            Text("Preview sends up to the first \(studio.modelPreview.rawValue) seconds of audio to this local server. Export sends the full track. Check the port before you start.")
                .font(.callout).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func preset(_ name: String, _ pitch: Float, _ brightness: Float, _ echo: Float) -> some View {
        Button(QLanguage.label(name)) {
            studio.tuning.pitch = pitch
            studio.tuning.brightness = brightness
            studio.tuning.echo = echo
        }
    }

    private func parameter(_ label: String, _ value: Binding<Float>, _ range: ClosedRange<Float>,
                           _ unit: String, step: Double = 1) -> some View {
        let title = QLanguage.label(label)
        let number = step < 1
            ? value.wrappedValue.formatted(.number.precision(.fractionLength(1)))
            : String(Int(value.wrappedValue))
        return HStack {
            Text(title).frame(width: 100, alignment: .leading)
            QStepSlider(title, value: value, in: range, step: step, unit: unit)
                .frame(maxWidth: .infinity, minHeight: 22)
            Text("\(value.wrappedValue > 0 && unit != "%" ? "+" : "")\(number) \(unit)")
                .monospacedDigit().frame(width: 58, alignment: .trailing)
        }
    }
}
