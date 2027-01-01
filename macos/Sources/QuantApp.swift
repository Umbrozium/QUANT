import AppKit
import SwiftUI

@MainActor private final class MacDelegate: NSObject, NSApplicationDelegate {
    private var closing = false
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !CaptureController.shared.keepsBuffering
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !closing else { return .terminateLater }
        closing = true
        // End live sharing and input control before waiting on any file work.
        NotificationCenter.default.post(name: QSession.quitRequested, object: nil)
        SystemDisplayAdjustment.shared.restore()
        Task { @MainActor in
            async let capture: Void = CapturePanel.prepareForQuit()
            async let jobs: Void = Q.prepareForQuit()
            async let downloads: Void = OnlineJobs.prepareForQuit()
            await MicPanel.prepareForQuit()
            _ = await (capture, jobs, downloads)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        SystemDisplayAdjustment.shared.restore()
        QLimitedDownload.cleanupForTermination()
    }
}

@main
struct QuantMacApp: App {
    @NSApplicationDelegateAdaptor(MacDelegate.self) private var appDelegate
    @StateObject private var model = MacWorkspace()

    init() {
        let arguments = CommandLine.arguments
        if arguments.contains("--check-package") || arguments.contains("--list-tools") {
            do {
                let catalog = try MacCatalog.bundled.get()
                _ = try MediaFormats.bundled.get()
                guard !UtilitySymbol.groups.isEmpty else { throw UtilitySymbol.loadError }
                let missing = catalog.tools.filter { $0.panel == nil || catalog.icons[$0.id] == nil }
                guard missing.isEmpty else { throw QError("Missing tools or icons: \(missing.map(\.id).joined(separator: ", "))") }
                if arguments.contains("--list-tools") {
                    for tool in catalog.tools { print([tool.id, tool.title, tool.panel?.rawValue ?? "", tool.info ?? ""].joined(separator: "\t")) }
                } else {
                    print("QUANT macOS \(Q.release) · \(catalog.tools.count) catalog entries · \(MacPanel.allCases.count) native panels")
                    for helper in AppHelper.all {
                        let name = helper.id
                        let found = Q.executable(name)
                        if helper.required, found == nil { throw QError("Could not find \(name). Check the tools in Settings.") }
                        print("\(name): \(found?.path ?? "optional, not installed")")
                    }
                    print("Spleeter + ONNX: " + (Q.hasStemModels ? "bundled" : "not bundled"))
                    guard let resources = Bundle.main.resourceURL,
                          ["en.lproj/Localizable.strings", "de.lproj/Localizable.strings",
                           "de.lproj/Catalog.strings", "de.lproj/Phone.strings", "de.lproj/InfoPlist.strings"].allSatisfy({
                              FileManager.default.fileExists(atPath: resources.appendingPathComponent($0).path)
                          }) else { throw QError("Missing language resources.") }
                    guard let ui = Bundle.main.resourceURL?.appendingPathComponent("ui"),
                          ["mark.png", "mobile.html", "bridge.cjs", "mac-rtsp.cjs", "mac-camera.js", "mac-mirror.js"].allSatisfy({ FileManager.default.fileExists(atPath: ui.appendingPathComponent($0).path) })
                    else { throw QError("Missing UI resources.") }
                }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
        }
    }

    var body: some Scene {
        Window("QUANT", id: "main") {
            QuantWindowContent(model: model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 1060, height: 720)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.go(.settings) }.keyboardShortcut(",")
            }
            CommandGroup(replacing: .newItem) {
                Button("Search Tools") { model.search() }.keyboardShortcut("k")
                Button("Open Output Folder") { model.showOutput() }.keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandMenu("Navigate") {
                Button("Back to List", action: model.back).keyboardShortcut("[").disabled(model.selected == nil)
                Divider()
                Button("All Tools") { model.go(.tools) }.keyboardShortcut("1")
                Button("Favorites") { model.go(.favorites) }.keyboardShortcut("2")
                Button("Recent") { model.go(.recent) }.keyboardShortcut("3")
                Button("Library") { model.go(.library) }.keyboardShortcut("4")
                Divider()
                Button("Toggle Favorite") { if let tool = model.selected { model.toggle(tool) } }
                    .keyboardShortcut("d").disabled(model.showingGuide || model.selected == nil)
                Toggle("Compact List", isOn: $model.compact)
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                Toggle("Liquid Glass", isOn: $model.glass)
            }
            CommandGroup(replacing: .help) {
                Button("Permissions…") { model.showingGuide = true }
                    .keyboardShortcut("?", modifiers: .command)
                Divider()
                Link("QUANT Project", destination: URL(string: "https://github.com/noqter/QUANT")!)
            }
        }
    }
}

private struct QuantWindowContent: View {
    @ObservedObject var model: MacWorkspace
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        MacRootView(model: model)
            .background {
                QuantWindowAttachment().allowsHitTesting(false)
            }
            .onAppear {
                CaptureController.shared.openWindow = { replay in
                    openWindow(id: "main")
                    model.openCapture(replay: replay)
                }
            }
    }
}

// Use the actual SwiftUI host window even when a picker or menu has focus.
private struct QuantWindowAttachment: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { QuantWindowObserver() }
    func updateNSView(_ view: NSView, context: Context) {}
}

private final class QuantWindowObserver: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { CaptureController.shared.windowOpened(window) }
    }
}
