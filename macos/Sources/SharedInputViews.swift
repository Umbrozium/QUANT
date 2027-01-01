import SwiftUI

/// Local ad hoc builds can differ from a previously approved copy at the
/// same path. Make the running bundle easy to identify and select again.
struct QRunningCopy: View {
    private var app: URL { Bundle.main.bundleURL }

    @ViewBuilder private var copyActions: some View {
        if let build = Q.build {
            Text("QUANT · Build \(build)").fontWeight(.medium)
        }
        Button("Show in Finder", systemImage: "folder") { Q.reveal(app) }
        QCopyButton(text: app.path, title: String(localized: "Copy app path"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack { copyActions }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) { copyActions }
            }
            DisclosureGroup("Already enabled in Settings?") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("macOS can show an older build as enabled. Remove only the outdated QUANT entry with −. Use + and ⇧⌘G to add this copy, then check again.")
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: app.path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }.padding(.top, 4)
            }
        }.font(.callout)
    }
}

struct QAccessibilitySetup: View {
    @Binding var granted: Bool
    var access: QInputAccess = .buttons(bundleID: nil)
    var showRequest = true
    @State private var checked = false
    @State private var requested = false
    @State private var hint: QPointerHint?
    @State private var settingsUnavailable = false

    private var modern: Bool {
        if #available(macOS 27.3, *) { return true }
        return false
    }
    private var instructions: String {
        if modern {
            if access == .pointer {
                return String(localized: "Review QUANT under Privacy & Security → System & App Protection Override. System-wide control is powerful. Only allow it for an app you trust.")
            }
            if access.applicationTarget != nil {
                return String(localized: "In Privacy & Security → System & App Protection Override, allow QUANT to control just the app you selected.")
            }
            return String(localized: "Review QUANT in Privacy & Security. This build cannot check access to an individual app.")
        }
        return String(localized: "Review this copy of QUANT under System Settings → Privacy & Security → Accessibility.")
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                Label(access == .pointer ? String(localized: "Mouse and keyboard input blocked by macOS") : String(localized: "App control needs permission"),
                      systemImage: "lock.fill").font(.headline)
                Text(instructions).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Check again") { checked = true; check(diagnose: true) }
                    if showRequest {
                        Button("Request access…") {
                            requested = true
                            access.request()
                            checked = true
                            check(diagnose: true)
                        }
                    }
                    Button("Privacy & Security…") {
                        requested = true
                        settingsUnavailable = !(GuidePermission.pointer.settingsURL.map { NSWorkspace.shared.open($0) } ?? false)
                    }
                }
                if settingsUnavailable {
                    Text("Open System Settings from the Apple menu and choose Privacy & Security.").font(.callout)
                }
                if checked && !granted {
                    Text(hint?.explanation ?? String(localized: "macOS still blocks control of this app. Verify the selected app and the running copy of QUANT."))
                        .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                QRunningCopy()
            }
            .padding(7).frame(maxWidth: .infinity, alignment: .leading)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            check(diagnose: checked)
        }
        .task(id: access) {
            checked = false
            hint = nil
            check()
        }
        .task(id: requested) {
            guard requested else { return }
            for _ in 0..<90 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !granted else { return }
                check()
            }
            requested = false
        }
    }

    private func check(diagnose: Bool = false) {
        granted = access.granted
        if diagnose && !granted && access == .pointer { hint = QPointerHint.diagnose() }
    }
}
