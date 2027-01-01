import AppKit
import SwiftUI

struct BridgeSpeakerPanel: View {
    @ObservedObject var session: BridgeSession

    static var settings: some View {
        Button("Open System Settings…", systemImage: "gearshape") {
            if let url = GuidePermission.screen.settingsURL {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func signalName(_ status: BridgeCapture.SpeakerStatus) -> String {
        switch status {
        case .signal: String(localized: "Audio detected")
        case .silent: String(localized: "Silent")
        case .waiting: String(localized: "Waiting for audio")
        case .decodeError: String(localized: "Format unavailable")
        }
    }

    var body: some View {
        if session.sharing {
            TimelineView(.periodic(from: .now, by: 0.4)) { _ in
                let mac = session.macSignal
                let health = session.speaker
                let phone = health.phone()
                let justSent = session.lastTestTone.map { ContinuousClock.now - $0 < .seconds(2) } ?? false
                VStack(alignment: .leading, spacing: 12) {
                    LabeledContent {
                        Text(signalName(mac)).foregroundStyle(mac == .signal ? MacInk.success : .hint)
                    } label: { Label("Mac audio", systemImage: "waveform") }
                    LabeledContent {
                        Text(phone.label).foregroundStyle(phone == .playing ? MacInk.success : .plain(.primary))
                    } label: { Label("Phone playback", systemImage: "iphone") }
                    if phone == .playing, let report = health.report {
                        HStack(spacing: 12) {
                            ProgressView(value: Double(report.peak), total: 100).accessibilityLabel("Phone signal peak")
                            Text("Peak \(report.peak)% · Buffer \(report.bufferMs) ms").monospacedDigit()
                                .font(.caption).foregroundStyle(MacInk.hint)
                        }
                    }
                    Divider()
                    if health.canTest {
                        HStack(spacing: 10) {
                            Button("Send test tone", systemImage: "speaker.wave.2", action: session.sendSpeakerTest)
                                .disabled(justSent)
                            Text(justSent ? String(localized: "Listen on your phone.") : String(localized: "Briefly replaces Mac audio on your phone."))
                                .font(.callout).foregroundStyle(MacInk.hint)
                        }
                    }
                    Text(justSent
                         ? String(localized: "If you hear the tone, the connection works. If not, tap Test phone sound on the phone to check its output.")
                         : BridgeSpeakerHealth.guidance(mac, phone)).fixedSize(horizontal: false, vertical: true)
                    if mac == .waiting && phone == .waiting { Self.settings }
                    Text("Stop on the Mac to end sharing, even when playback is paused.")
                        .font(.callout).foregroundStyle(MacInk.hint)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ProgressView("Waiting for macOS audio sharing permission…").controlSize(.small)
        }
    }
}
