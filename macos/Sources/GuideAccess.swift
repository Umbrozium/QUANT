import AppKit
import AVFoundation
import CoreGraphics
import SwiftUI

/// Optional setup lives in each tool. Opening a tool never installs a driver,
/// enables an extension, pairs a phone, or starts a limit.
enum GuideSetup: String, CaseIterable {
    case voice, camera

    var toolID: String {
        switch self {
        case .voice: "voice"
        case .camera: "wificam"
        }
    }

    var detail: LocalizedStringKey {
        switch self {
        case .voice:
            "Voice Changer can send effects to a 48 kHz virtual microphone. The optional QUANT driver requires administrator approval and a restart."
        case .camera:
            "Virtual Camera can set up LemurCam. Allow its camera extension if needed, then pair and approve your phone separately."
        }
    }
}

/// Permission requests are separate from recording, pairing and sending input.
enum GuidePermission: String, CaseIterable {
    case screen, pointer, microphone

    var toolID: String {
        switch self {
        case .screen: "speaker"
        case .pointer: "touchpad"
        case .microphone: "microphone"
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .screen: "Screen & System Audio Recording"
        case .pointer: "Mouse and keyboard control"
        case .microphone: "Microphone"
        }
    }

    var reason: LocalizedStringKey {
        switch self {
        case .screen: "Wi-Fi Speaker needs the combined permission to send Mac audio. Live OCR uses it to read a screen area."
        case .pointer: "Remote Touchpad and Auto clicker can send clicks and key presses to other apps."
        case .microphone: "Record your voice, include it in a screen recording or send effects to a virtual microphone. Sharing starts only when you choose Start sending."
        }
    }

    enum Status: Equatable {
        case needsAccess, available, needsSettings, restricted

        static func preflight(_ granted: Bool, requested: Bool) -> Self {
            granted ? .available : (requested ? .needsSettings : .needsAccess)
        }

        static func microphone(_ authorization: AVAuthorizationStatus) -> Self {
            switch authorization {
            case .authorized: .available
            case .notDetermined: .needsAccess
            case .denied: .needsSettings
            case .restricted: .restricted
            @unknown default: .restricted
            }
        }
    }

    var settingsURL: URL? {
        let path: String
        switch self {
        case .screen: path = "com.apple.preference.security?Privacy_ScreenCapture"
        case .microphone: path = "com.apple.preference.security?Privacy_Microphone"
        case .pointer:
            if #available(macOS 27.3, *) {
                path = "com.apple.settings.PrivacySecurity.extension"
            } else {
                path = "com.apple.preference.security?Privacy_Accessibility"
            }
        }
        return URL(string: "x-apple.systempreferences:" + path)
    }

    var settingsInstructions: LocalizedStringKey {
        switch self {
        case .screen:
            "Open Privacy & Security → Screen & System Audio Recording and enable this copy of QUANT in the top list."
        case .microphone:
            "Open Privacy & Security → Microphone and enable this copy of QUANT."
        case .pointer:
            if #available(macOS 27.3, *) {
                "Open Privacy & Security → System & App Protection Override. Review the system-wide controls for this copy of QUANT."
            } else {
                "Open Privacy & Security → Accessibility and enable this copy of QUANT."
            }
        }
    }

    func status(requested: Bool) -> Status {
        switch self {
        case .screen: .preflight(CGPreflightScreenCaptureAccess(), requested: requested)
        case .microphone: .microphone(AVCaptureDevice.authorizationStatus(for: .audio))
        case .pointer: .preflight(QInputAccess.pointer.granted, requested: requested)
        }
    }

    /// Called only from the Request button. A grant never starts a tool.
    @MainActor func request() async {
        switch self {
        case .screen: _ = CGRequestScreenCaptureAccess()
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
        case .pointer: QInputAccess.pointer.request()
        }
    }
}

/// One session per sheet. Only a user action can request access, and a
/// previously denied microphone request can only be changed in Settings.
@MainActor final class GuideAccess: ObservableObject {
    typealias Status = GuidePermission.Status
    typealias Read = (GuidePermission, Bool) -> Status
    typealias Ask = (GuidePermission) async -> Void

    @Published private(set) var states: [GuidePermission: Status] = [:]
    @Published private(set) var pending: GuidePermission?
    @Published private(set) var followUp: GuidePermission?
    private var requested: Set<GuidePermission> = []
    private let read: Read
    private let ask: Ask

    init(read: @escaping Read = { $0.status(requested: $1) },
         ask: @escaping Ask = { await $0.request() }) {
        self.read = read
        self.ask = ask
    }

    func refreshAll() {
        for permission in GuidePermission.allCases { refresh(permission) }
    }

    func refresh(_ permission: GuidePermission) {
        let status = read(permission, requested.contains(permission))
        if states[permission] != status { states[permission] = status }
        if status == .available && followUp == permission { followUp = nil }
    }

    func canRequest(_ permission: GuidePermission) -> Bool {
        states[permission] == .needsAccess
    }

    func request(_ permission: GuidePermission) async {
        guard pending == nil else { return }
        refresh(permission)
        guard canRequest(permission) else { return }
        followUp = permission
        pending = permission
        requested.insert(permission)
        await ask(permission)
        pending = nil
        refresh(permission)
    }

    /// A restart can interrupt an explicit request. Persist the destination
    /// only. A remembered selection can never authorize a tool.
    func resume(_ permission: GuidePermission) {
        requested.insert(permission)
        followUp = permission
        refresh(permission)
    }
}
