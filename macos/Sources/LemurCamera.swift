import AppKit
import CoreMediaIO
import SwiftUI

/// Query the virtual device without opening any camera or asking for capture
/// permission. The UID is published in LemurCam's Shared/LemurCamConfig.swift.
private enum LemurDevice {
    static func available() async -> Bool {
        func address(_ selector: Int) -> CMIOObjectPropertyAddress {
            CMIOObjectPropertyAddress(mSelector: UInt32(selector),
                mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: 0)
        }
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var list = address(kCMIOHardwarePropertyDevices)
        let stride = UInt32(MemoryLayout<CMIODeviceID>.stride)
        var size: UInt32 = 0, used: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &list, 0, nil, &size) == noErr,
              size > 0, size % stride == 0, size <= 1024 * stride else { return false }
        var ids = [CMIODeviceID](repeating: 0, count: Int(size / stride))
        guard CMIOObjectGetPropertyData(system, &list, 0, nil, size, &used, &ids) == noErr else { return false }
        for id in ids.prefix(Int(used / stride)) {
            var uid = address(kCMIODevicePropertyDeviceUID)
            var raw: Unmanaged<CFString>?
            guard CMIOObjectGetPropertyData(id, &uid, 0, nil, UInt32(MemoryLayout.size(ofValue: raw)), &used, &raw) == noErr,
                  let value = raw?.takeRetainedValue(),
                  (value as String).uppercased() == "E4695A2A-64BB-4A36-A538-EFE4279631ED" else { continue }
            var alive = address(kCMIODevicePropertyDeviceIsAlive), ready: UInt32 = 0
            return CMIOObjectGetPropertyData(id, &alive, 0, nil, 4, &used, &ready) == noErr && ready != 0
        }
        return false
    }
}

@MainActor
final class LemurSetup: ObservableObject {
    @Published private(set) var endpoint: BridgeCameraRelay?
    @Published private(set) var installed = false
    @Published private(set) var available = false
    @Published private(set) var working = false
    @Published private(set) var message = ""
    @Published private(set) var copied = false
    @Published private(set) var finderItem: URL?
    @Published private(set) var source: LemurFirstSource.Status = .manual
    @Published private(set) var sourceNotice = ""

    enum Action { case check, renew, install, open, background, addSource }

    private var runningCopies: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: LemurInstaller.bundleID)
            .filter { !$0.isTerminated }
    }

    /// Only the explicit Add button can ask an existing instance to quit.
    /// Respect LemurCam’s own Camera in Use prompt. Never force a quit.
    private func closeForSetup() async -> Bool {
        let copies = runningCopies
        guard let app = copies.first else { return true }
        guard copies.count == 1, (try? LemurInstaller.checkLaunch(app.bundleURL)) != nil,
              app.terminate() else { return false }
        for _ in 0..<150 {
            if app.isTerminated { return runningCopies.isEmpty }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
        }
        return false
    }

    func run(_ action: Action) async {
        guard !working else { return }
        working = true
        defer { working = false; finderItem = nil }
        message = ""
        if action != .background { sourceNotice = "" }
        do {
            if action == .check || action == .renew {
                let renew = action == .renew
                let saved: BridgeCameraRelay
                do { saved = try await Task.detached { try BridgeCameraRelay.load(renew: renew) }.value }
                catch {
                    endpoint = nil
                    copied = false
                    throw error
                }
                if saved != endpoint { copied = false }
                endpoint = saved
            }
            try Task.checkCancellation()
            let app: URL?
            if action == .install {
                app = try await LemurInstaller.install { item in
                    self.finderItem = item
                    NSWorkspace.shared.activateFileViewerSelecting([item])
                }
                finderItem = nil
            } else {
                app = try await LemurInstaller.installed()
            }
            try Task.checkCancellation()
            installed = app != nil
            await refreshDevice()
            guard let app else { source = .manual; return }
            let first = endpoint.flatMap { LemurFirstSource(verifiedApp: app, endpoint: $0) }
            source = first?.status() ?? .manual
            guard action == .install || action == .open || action == .background || action == .addSource else { return }
            try Task.checkCancellation()
            if action == .addSource && source != .missing { return }
            if let first, source == .missing,
               action == .addSource || (action == .install && runningCopies.isEmpty) {
                if action == .addSource, !(await closeForSetup()) {
                    sourceNotice = String(localized: "Quit LemurCam when you’re ready, then try again.")
                    return
                }
                // Recheck after a possible quit dialog. A second window or
                // LemurCam itself could have created a camera in the meantime.
                if runningCopies.isEmpty {
                    do { try first.create() }
                    catch {
                        sourceNotice = String(localized: "Couldn’t add QUANT automatically. You can still add it manually.")
                    }
                }
                source = first.status()
                copied = false
            }
            let background = action == .background
            if background, let running = NSRunningApplication.runningApplications(withBundleIdentifier: LemurInstaller.bundleID).first {
                try LemurInstaller.checkLaunch(running.bundleURL)
                return
            }
            let options = NSWorkspace.OpenConfiguration()
            options.activates = !background
            let running = try await NSWorkspace.shared.openApplication(at: app, configuration: options)
            try LemurInstaller.checkLaunch(running.bundleURL)
        } catch {
            if !Task.isCancelled {
                if error as? LemurInstaller.Failure == .conflict {
                    installed = false
                    available = false
                }
                message = endpoint == nil ? String(localized: "Could not load the saved camera address. Try a new address or use OBS.") : error.localizedDescription
            }
        }
    }

    /// Subscribe before the first check. The extension can register while
    /// System Settings is frontmost, with no subsequent app activation event.
    func observeCamera() async {
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var devices = CMIOObjectPropertyAddress(mSelector: UInt32(kCMIOHardwarePropertyDevices),
            mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: 0)
        let (changes, events) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let notify: CMIOObjectPropertyListenerBlock = { _, _ in events.yield(()) }
        let listening = CMIOObjectAddPropertyListenerBlock(system, &devices, .main, notify) == noErr
        defer {
            if listening { CMIOObjectRemovePropertyListenerBlock(system, &devices, .main, notify) }
            events.finish()
        }
        await run(.check)
        guard listening else { return }
        for await _ in changes {
            guard !Task.isCancelled else { return }
            await refreshDevice()
            // The new device can appear just before it first reports as alive.
            if installed && !available {
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                await refreshDevice()
            }
        }
    }

    func refreshDevice() async {
        available = installed ? await LemurDevice.available() : false
    }

    func copy() {
        guard let endpoint else { return }
        let board = NSPasteboard.general
        // This is a reusable address. Keep it off Universal Clipboard and
        // mark it for pasteboard managers that support concealed items.
        let item = NSPasteboardItem()
        item.setString(endpoint.url, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        board.prepareForNewContents(with: .currentHostOnly)
        copied = board.writeObjects([item])
        if !copied { message = String(localized: "Could not copy the camera address. Try again.") }
    }
}

/// Installation and adding a source are separate from approving a phone.
/// The first-source action never grants access to the phone.
struct LemurCameraPanel: View {
    @ObservedObject var setup: LemurSetup
    var live = false
    var status: BridgeCameraRelay.Status?
    @State private var action: LemurSetup.Action?
    @State private var confirmRenew = false
    @AppStorage("camera.lemurStreamRequested") private var previouslyRequested = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if live {
                liveStatus
            } else if setup.installed {
                Label(setup.available ? String(localized: "LemurCam camera detected") : String(localized: "LemurCam installed"),
                      systemImage: setup.available ? "checkmark.circle.fill" : "app.badge.checkmark").font(.headline)
            } else if !setup.working && setup.message.isEmpty {
                Text("QUANT downloads and verifies LemurCam 1.8 from GitHub (4.8 MB). Drag it to Applications in Finder. On a fresh install, QUANT adds itself as the first camera.")
                Button("Download LemurCam and show in Finder", systemImage: "arrow.down.app") { action = .install }
                    .buttonStyle(.borderedProminent)
            }
            if setup.working {
                if let item = setup.finderItem {
                    Label("Drag LemurCam onto Applications in Finder. QUANT will verify and open it.", systemImage: "folder")
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item]) }
                } else {
                    ProgressView(action == .install ? String(localized: "Downloading and verifying LemurCam…") : String(localized: "Checking LemurCam…"))
                        .controlSize(.small)
                }
                if action == .install { Button("Cancel") { action = nil } }
            }
            if !setup.message.isEmpty {
                Label(setup.message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(MacInk.warning).textSelection(.enabled)
                HStack {
                    Button("Check again") { action = .check }
                    Link("Get LemurCam manually", destination: URL(string: "https://github.com/steelbrain/LemurCam/releases/tag/v1.8")!)
                }
            }
            if setup.installed {
                if !setup.available && !live {
                    Text("In LemurCam, choose Enable Camera or Open System Settings. Allow the camera extension under General → Login Items & Extensions. Skip the microphone with Skip for Now.")
                }
                if !setup.sourceNotice.isEmpty {
                    Label(setup.sourceNotice, systemImage: "info.circle").foregroundStyle(MacInk.warning)
                }
                if setup.source == .missing {
                    Button("Add QUANT to LemurCam", systemImage: "plus.circle") {
                        // Finish reopening even if the user leaves this panel.
                        Task { await setup.run(.addSource) }
                    }.buttonStyle(.borderedProminent).disabled(setup.working)
                    Text("Saves the local address once. If open, LemurCam will restart and briefly interrupt its preview.")
                        .foregroundStyle(MacInk.hint)
                } else if setup.source == .saved && status != .playing {
                    Label("QUANT saved in LemurCam", systemImage: "checkmark.circle").foregroundStyle(MacInk.success)
                }
                if setup.source != .manual || previouslyRequested {
                    DisclosureGroup("Manual setup") { manualSetup }
                } else {
                    manualSetup
                }
                if !setup.available, let settings = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension?ExtensionItems") {
                    Button("Open extension settings…", systemImage: "gearshape") {
                        NSWorkspace.shared.open(settings)
                    }
                }
            }
            if !live && (setup.installed || setup.endpoint == nil && !setup.message.isEmpty) {
                Button("New camera address…") { confirmRenew = true }
                    .controlSize(.small).disabled(setup.working)
                    .confirmationDialog("Replace the saved camera address?", isPresented: $confirmRenew) {
                        Button("Replace address", role: .destructive) {
                            previouslyRequested = false
                            action = .renew
                        }
                    } message: { Text("You’ll need to update the QUANT source in LemurCam.") }
            }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: status, initial: true) { _, state in
            if state == .playing { previouslyRequested = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !setup.working && setup.message.isEmpty {
                if live { Task { await setup.refreshDevice() } }
                else { action = .check }
            }
        }
        .task(id: action) {
            guard let action else { return }
            await setup.run(action)
            if !Task.isCancelled { self.action = nil }
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Copy address and open LemurCam", systemImage: "doc.on.doc") {
            setup.copy()
            if setup.copied { action = .open }
        }.disabled(setup.endpoint == nil)
        Button("Open LemurCam", systemImage: "arrow.up.forward.app") { action = .open }
    }

    private var manualSetup: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack { actions }
                VStack(alignment: .leading) { actions }
            }.disabled(setup.working)
            if setup.copied { Label("Address copied. Paste with ⌘V.", systemImage: "checkmark") }
            Text("Right-click the webcam in the menu bar (look under «). In Settings → Cameras, select QUANT under Active Camera. If it’s missing, choose Add Manually or +, paste the address, click Connect, name it QUANT and click Add.")
                .foregroundStyle(MacInk.hint).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var liveStatus: some View {
        switch status {
        case .playing:
            Label("Local camera stream requested", systemImage: "video.fill").foregroundStyle(MacInk.success)
        case .ready:
            if setup.source == .missing {
                Text("Your phone is connected. Add QUANT as a camera in LemurCam below.")
            } else {
                Text("Waiting for a viewer. Select LemurCam in your video app and QUANT under Active Camera in LemurCam.")
            }
        case .busy:
            Text("The camera port is busy. Stop the other session or create a new camera address before pairing again.").foregroundStyle(MacInk.warning)
        case .error, .unsupported:
            Text("LemurCam output is unavailable. You can still use the OBS Browser source.").foregroundStyle(MacInk.warning)
        case nil:
            Text("Preparing the local camera stream…")
        }
    }
}
