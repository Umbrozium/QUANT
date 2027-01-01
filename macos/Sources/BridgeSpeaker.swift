import Foundation

/// The Mac can observe samples entering the transport and the browser can
/// confirm its playback clock. Neither can observe the phone's loudspeaker.
struct BridgeSpeakerHealth {
    enum Phone: Equatable {
        case idle, stale, starting, waiting, silent, playing, interrupted, failed, stopped

        var label: String {
            switch self {
            case .idle: String(localized: "Tap Play")
            case .stale: String(localized: "No recent update")
            case .starting: String(localized: "Starting playback…")
            case .waiting: String(localized: "Waiting for audio")
            case .silent: String(localized: "Receiving silence")
            case .playing: String(localized: "Playing in browser")
            case .interrupted: String(localized: "Playback interrupted")
            case .failed: String(localized: "Playback failed")
            case .stopped: String(localized: "Playback stopped")
            }
        }
    }

    private(set) var report: BridgeSpeakerReport?
    private var received: ContinuousClock.Instant?
    var canTest: Bool { [.silent, .playing, .waiting].contains(phone()) }

    mutating func receive(_ value: BridgeSpeakerReport, now: ContinuousClock.Instant = .now) {
        guard value.valid, value.seq > (report?.seq ?? 0) else { return }
        report = value
        received = now
    }

    func phone(now: ContinuousClock.Instant = .now) -> Phone {
        guard let report, let received else { return .idle }
        switch report.state {
        case .failed: return .failed
        case .interrupted: return .interrupted
        case .stopped: return .stopped
        default: break
        }
        guard now - received < .seconds(4) else { return .stale }
        switch report.state {
        case .starting: return .starting
        case .waiting: return .waiting
        case .silent: return .silent
        case .playing: return .playing
        default: return .stale
        }
    }

    static func guidance(_ mac: BridgeCapture.SpeakerStatus, _ phone: Phone) -> String {
        switch phone {
        case .idle, .stopped:
            return String(localized: "Tap Play on your phone. Keep the page open and play audio in another Mac app.")
        case .failed, .interrupted:
            return String(localized: "Bring the page to the front and tap Play again. Try Test phone sound to check the phone’s output.")
        case .stale:
            return String(localized: "Bring the phone page to the front. If playback doesn’t resume, tap Stop on the phone and then Play.")
        case .starting:
            return String(localized: "Keep the phone page open while playback starts.")
        default: break
        }

        switch mac {
        case .waiting:
            return String(localized: "Start audio in another Mac app. If this stays here, check Screen & System Audio Recording for QUANT.")
        case .decodeError:
            return String(localized: "QUANT can’t read the current audio format. Try another Mac audio output, then reconnect.")
        case .silent:
            return String(localized: "Check the playing app’s volume or try another source. QUANT’s own sound is excluded.")
        case .signal:
            if phone == .playing {
                return String(localized: "Still quiet? Tap Test phone sound. Check media volume and the phone’s Bluetooth or AirPlay output.")
            }
            return String(localized: "Your Mac has sound. Keep the phone page open. If nothing arrives, tap Stop on the phone and then Play.")
        }
    }
}
