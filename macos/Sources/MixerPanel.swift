import CoreAudio
import SwiftUI

private struct MixerControls: View {
    let signal: MixerSignal
    let app: String
    @State private var levels = MixerLevels()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button {
                    levels.muted.toggle()
                } label: {
                    Image(systemName: levels.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 20)
                }
                .help(levels.muted ? "Unmute \(app)" : "Mute \(app)")
                .accessibilityLabel(levels.muted ? "Unmute \(app)" : "Mute \(app)")
                Slider(value: $levels.percent, in: 0...(levels.boost ? 200 : 100), step: 1)
                    .accessibilityLabel("\(app) volume")
                    .accessibilityValue("\(Int(levels.percent)) percent")
                Text(levels.muted ? "Muted" : "\(Int(levels.percent))%")
                    .monospacedDigit().frame(minWidth: 48, alignment: .trailing)
                Button("Reset") { levels = MixerLevels() }
                    .disabled(levels == MixerLevels())
            }
            HStack {
                Toggle("Allow boost to 200%", isOn: $levels.boost)
                if levels.boost {
                    Text("Raise the level gradually. Loud peaks are limited.")
                        .font(.callout).foregroundStyle(MacInk.hint)
                }
            }
        }
        .onChange(of: levels) { _, updated in
            signal.percent.store(updated.target, ordering: .relaxed)
        }
    }
}

struct MixerPanel: View {
    let id: String

    private enum Action: Equatable {
        case idle, scan, start(MixerKey), stop(MixerKey)
    }

    @State private var engine = MixerEngine()
    @State private var action: Action = .idle
    @State private var snapshot = MixerSnapshot()
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label(snapshot.output.isEmpty ? QLanguage.label("Default stereo output") : snapshot.output,
                              systemImage: "hifispeaker.2").font(.headline)
                        Spacer()
                        if action == .idle {
                            Button("Find playing apps") { notice = nil; action = .scan }
                                .buttonStyle(.borderedProminent)
                        } else {
                            Button("Stop all") { reset() }
                        }
                    }
                    Text("Play audio, then choose Mix for each app. macOS may ask to allow system audio recording. QUANT processes only the selected app’s output and saves no audio.")
                    Text("The original volume returns when you stop, switch outputs or users, leave this tool or put your Mac to sleep. Muted apps may play again.")
                        .foregroundStyle(MacInk.hint)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }
            if let notice {
                HStack(alignment: .top) {
                    Label(notice, systemImage: "info.circle").textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { self.notice = nil }
                }
            }
            if action != .idle {
                if snapshot.output.isEmpty {
                    ProgressView().controlSize(.small)
                } else if snapshot.sources.isEmpty {
                    Label("Waiting for an app to play through this output…", systemImage: "waveform")
                        .foregroundStyle(MacInk.hint)
                }
                ForEach(snapshot.sources) { source in
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(source.name).font(.headline).lineLimit(1).help(source.name)
                                Text("PID \(String(source.id.pid))").font(.caption).foregroundStyle(MacInk.hint)
                                Spacer()
                                if !source.playing {
                                    Text("Paused").foregroundStyle(MacInk.hint)
                                }
                                if action == .start(source.id) || action == .stop(source.id) {
                                    ProgressView().controlSize(.small)
                                } else if source.signal != nil {
                                    Button("Stop mixing") { action = .stop(source.id) }
                                        .disabled(action != .scan)
                                } else {
                                    Button("Mix") { notice = nil; action = .start(source.id) }
                                        .buttonStyle(.borderedProminent).disabled(action != .scan)
                                }
                            }
                            if let signal = source.signal {
                                MixerControls(signal: signal, app: source.name).id(ObjectIdentifier(signal))
                                if source.awaitingSignal {
                                    Text("No incoming audio for 2 seconds. If you expect sound, check playback and QUANT’s system audio recording permission.")
                                        .font(.callout).foregroundStyle(MacInk.hint)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                    }
                }
            }
        }
        .task(id: action) { await perform(action) }
        // Display sleep alone must not undo the user's mix during playback.
        .onReceive(QSession.changes(in: NSWorkspace.shared.notificationCenter, includeDisplaySleep: false)) { _ in
            if action != .idle { reset() }
        }
        .onDisappear { reset() }
    }

    private func reset() {
        for source in snapshot.sources { source.signal?.invalid.store(true, ordering: .relaxed) }
        let worker = engine
        Task { await worker.stopAll() }
        snapshot = MixerSnapshot()
        action = .idle
        notice = nil
    }

    private func perform(_ command: Action) async {
        do {
            switch command {
            case .idle: return
            case .start(let key): try await engine.start(key)
            case .stop(let key): await engine.stop(key)
            case .scan:
                while !Task.isCancelled {
                    let result = try await engine.scan()
                    try Task.checkCancellation()
                    snapshot = result
                    if let message = result.notice { notice = message }
                    try await Task.sleep(for: .seconds(1))
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            if command == .scan { reset() }
            let audioFailure = error is AudioHardwareError || (error as NSError).domain == NSOSStatusErrorDomain
            notice = audioFailure
                ? String(localized: "Core Audio could not open this mix. Check the output and QUANT’s system audio recording permission. \(error.localizedDescription)")
                : error.localizedDescription
        }
        if !Task.isCancelled && action == command { action = .scan }
    }
}
