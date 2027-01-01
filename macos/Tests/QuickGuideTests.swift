import AVFoundation
import Foundation

/// Pure guide checks. No system permission requests, devices or input events.
enum QuickGuideTests {
    @MainActor static func check() async {
        typealias Status = GuidePermission.Status
        precondition(Status.preflight(true, requested: false) == .available)
        precondition(Status.preflight(true, requested: true) == .available)
        precondition(Status.preflight(false, requested: false) == .needsAccess)
        precondition(Status.preflight(false, requested: true) == .needsSettings)

        precondition(Status.microphone(.authorized) == .available)
        precondition(Status.microphone(.notDetermined) == .needsAccess)
        precondition(Status.microphone(.denied) == .needsSettings)
        precondition(Status.microphone(.restricted) == .restricted)

        precondition(GuidePermission.screen.toolID == "speaker")
        precondition(GuidePermission.microphone.toolID == "microphone")
        precondition(GuidePermission.pointer.toolID == "touchpad")
        // Optional setup links navigate to tools and never request access.
        precondition(GuideSetup.allCases.map(\.toolID) == ["voice", "wificam"])
        precondition(BridgeMode(rawValue: GuideSetup.camera.toolID) == .camera)
        precondition(MacPanel.forID(GuideSetup.voice.toolID) == .mic)
        for permission in GuidePermission.allCases {
            precondition(permission.settingsURL?.scheme == "x-apple.systempreferences")
        }
        precondition(GuidePermission.screen.settingsURL?.absoluteString.contains("Privacy_ScreenCapture") == true)
        precondition(GuidePermission.microphone.settingsURL?.absoluteString.contains("Privacy_Microphone") == true)
        // A simulated system keeps these tests independent of the host's grants.
        var calls: [GuidePermission] = []
        var grants: Set<GuidePermission> = []
        let access = GuideAccess(read: { permission, attempted in
            if permission == .microphone { return .needsSettings }
            return .preflight(grants.contains(permission), requested: attempted)
        }, ask: { calls.append($0) })
        precondition(access.states.isEmpty)
        access.refreshAll()
        precondition(access.states.count == GuidePermission.allCases.count)
        precondition(calls.isEmpty && access.canRequest(.screen))
        await access.request(.screen)
        precondition(calls == [.screen] && access.states[.screen] == .needsSettings)
        await access.request(.screen)
        precondition(calls == [.screen])
        let resumed = GuideAccess(read: { _, asked in .preflight(false, requested: asked) },
                                  ask: { _ in preconditionFailure("Reopening must never prompt") })
        resumed.resume(.screen)
        precondition(resumed.followUp == .screen && resumed.states[.screen] == .needsSettings)
        grants.insert(.screen)
        access.refresh(.screen)
        await access.request(.screen)
        await access.request(.microphone)
        precondition(calls == [.screen] && access.states[.screen] == .available)
        precondition(!access.canRequest(.microphone))
        await access.request(.pointer)
        precondition(calls == [.screen, .pointer] && access.pending == nil)
        precondition(access.states[.screen] == .available && access.states[.pointer] == .needsSettings)
        grants.remove(.screen)
        access.refreshAll()
        precondition(access.states[.screen] == .needsSettings)
        let managed = GuideAccess(read: { _, _ in .restricted }, ask: { _ in preconditionFailure() })
        await managed.request(.microphone)
        precondition(managed.states[.microphone] == .restricted && managed.pending == nil)
        print("Checked permission scopes, simulated grants, denial, revocation, restart and restricted devices.")
    }
}
