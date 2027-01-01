import AppKit
import SwiftUI

/// The first run and the Settings command open the same permission checks.
/// No floating window. macOS owns every system prompt and confirmation.
struct QuickGuide: View {
    @ObservedObject var model: MacWorkspace
    @StateObject var access = GuideAccess()
    @AppStorage("setupLastRequest") private var lastRequest = ""
    @State private var settingsFailed = false
    @State private var extraInfo = false
    @State private var deviceSetup = false
    @State private var retry = 0

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: model.mini ? 12 : 16) {
                    HStack(spacing: 12) {
                        if let mark = MacRootView.mark {
                            Image(nsImage: mark).renderingMode(.template).resizable().scaledToFit()
                                .frame(width: 26, height: 26).accessibilityHidden(true)
                        }
                        Text("Set up permissions")
                            .font(.system(size: model.mini ? 21 : 25, weight: .bold))
                            .accessibilityAddTraits(.isHeader)
                    }
                    Text("Choose only what you need. Nothing starts recording or controlling your Mac here. Reopen this panel in Settings → Permissions.")
                        .foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)

                    VStack(spacing: 0) {
                        ForEach(GuidePermission.allCases, id: \.self) { permission in
                            if permission != GuidePermission.allCases.first { Divider().padding(.leading, 14) }
                            row(permission).padding(model.mini ? 11 : 14)
                        }
                    }
                    .background(Color.primary.opacity(0.042), in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.primary.opacity(0.09)))
                    DisclosureGroup("Optional device setup", isExpanded: $deviceSetup) {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(GuideSetup.allCases, id: \.self) { setup in
                                setupRow(setup)
                            }
                        }
                        .padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
                    }.font(.callout)
                    DisclosureGroup("Other permissions", isExpanded: $extraInfo) {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("Recording and Mirror Display use the macOS picker for the window or display you select.", systemImage: "macwindow")
                            Label("App Mixer may ask for audio-only access when you start mixing an app.", systemImage: "waveform")
                            Label("macOS may ask for Local Network access when you connect a phone. Compare the pairing codes before you approve it.", systemImage: "iphone")
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
                    }.font(.callout)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(model.mini ? 14 : 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            Divider()
            HStack(spacing: 10) {
                Button("Check again") { access.refreshAll() }
                Spacer(minLength: 0)
                Button {
                    lastRequest = ""
                    model.showingGuide = false
                } label: {
                    if access.states.values.contains(.available) { Text("Done") }
                    else { Text("Maybe later") }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            .controlSize(model.mini ? .regular : .large)
            .padding(.horizontal, model.mini ? 14 : 24).padding(.vertical, model.mini ? 10 : 14)
        }
        .frame(width: model.mini ? 352 : 642, height: model.mini ? 376 : 526)
        .disabled(access.pending != nil)
        .interactiveDismissDisabled(access.pending != nil)
        .onAppear {
            if let previous = GuidePermission(rawValue: lastRequest) {
                access.resume(previous)
                lastRequest = access.followUp?.rawValue ?? ""
                if access.followUp != nil { retry += 1 }
            }
            access.refreshAll()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            access.refreshAll()
        }
        .onChange(of: access.followUp) { _, target in
            lastRequest = target?.rawValue ?? ""
        }
        .task(id: retry) {
            // Some Settings panes remain open alongside QUANT. A bounded
            // recheck updates the sheet without taking focus from Settings.
            guard retry > 0 else { return }
            for _ in 0..<60 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let target = access.followUp else { return }
                access.refresh(target)
            }
        }
    }

    private func setupRow(_ setup: GuideSetup) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(setup.detail).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
            if let tool = try? MacCatalog.bundled.get().tool(setup.toolID) {
                Button {
                    lastRequest = ""
                    model.leaveGuide(for: .tool(tool))
                } label: {
                    Text("Open \(tool.title)")
                }
                .buttonStyle(.link)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func row(_ permission: GuidePermission) -> some View {
        let status = access.states[permission]
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                icon(permission)
                VStack(alignment: .leading, spacing: 3) {
                    Text(permission.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(permission.reason).foregroundStyle(MacInk.hint).font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !model.mini { action(permission).fixedSize() }
            }
            if model.mini { action(permission).padding(.leading, 46) }
            if status == .restricted {
                Text("Access is restricted by macOS or your administrator.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            } else if status == .needsSettings && access.followUp == permission {
                VStack(alignment: .leading, spacing: 7) {
                    Text(permission.settingsInstructions).fixedSize(horizontal: false, vertical: true)
                    if settingsFailed {
                        Text("Open System Settings from the Apple menu and choose Privacy & Security.")
                            .foregroundStyle(MacInk.warning).fixedSize(horizontal: false, vertical: true)
                    }
                    // The microphone list has no buttons for adding a bundle manually.
                    if permission != .microphone {
                        Text("If macOS asks you to quit and reopen QUANT, do so and check again.")
                            .foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
                        QRunningCopy()
                    }
                }.font(.callout)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func icon(_ permission: GuidePermission) -> some View {
        let symbol: String
        let color: Color
        switch permission {
        case .screen: (symbol, color) = ("display", .blue)
        case .pointer: (symbol, color) = ("cursorarrow.motionlines", .teal)
        case .microphone: (symbol, color) = ("mic", .orange)
        }
        return Image(systemName: symbol).font(.system(size: 18, weight: .medium))
            .foregroundStyle(color).frame(width: 34, height: 34)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityHidden(true)
    }

    @ViewBuilder private func action(_ permission: GuidePermission) -> some View {
        if access.pending == permission {
            ProgressView().controlSize(.small)
        } else {
            switch access.states[permission] {
            case nil: ProgressView().controlSize(.small)
            case .available:
                VStack(spacing: 5) {
                    Label("Allowed", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(MacInk.success).font(.callout.weight(.medium))
                    if let tool = try? MacCatalog.bundled.get().tool(permission.toolID) {
                        Button(tool.title) {
                            lastRequest = ""
                            model.leaveGuide(for: .tool(tool))
                        }
                        .buttonStyle(.link)
                        .accessibilityLabel("Open \(tool.title)")
                    }
                }
            case .needsAccess:
                Button("Request access…") {
                    settingsFailed = false
                    lastRequest = permission.rawValue
                    Task {
                        await access.request(permission)
                        retry += 1
                    }
                }
                .accessibilityHint(Text(permission.title))
            case .needsSettings:
                Button("Open Settings…") {
                    access.resume(permission)
                    lastRequest = permission.rawValue
                    settingsFailed = !(permission.settingsURL.map { NSWorkspace.shared.open($0) } ?? false)
                    retry += 1
                }
                .accessibilityHint(Text(permission.title))
            case .restricted:
                Label("Restricted", systemImage: "lock.fill").foregroundStyle(MacInk.hint)
            }
        }
    }
}
