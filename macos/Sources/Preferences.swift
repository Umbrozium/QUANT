import AppKit
import SwiftUI

struct MacPreferences: View {
    @ObservedObject var model: MacWorkspace
    @Environment(\.quantGlass) private var glass
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var directory = Q.outputDirectory
    @State private var refreshing = UUID()

    var body: some View {
        VStack(spacing: 0) {
            MacPageBar(title: "Settings") {
                Button("Permissions…", systemImage: "hand.raised") { model.showingGuide = true }
            }
            Form {
                appearance
                outputFolder
                localTools
                about
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: 800)
        }
    }

    private var appearance: some View {
        Section("Appearance") {
            Picker(selection: $model.appearance) {
                ForEach(["System", "Light", "Dark"], id: \.self) { Text(QLanguage.label($0)).tag($0) }
            } label: {
                Label("Theme", systemImage: "circle.lefthalf.filled")
            }
            .pickerStyle(.segmented)
            Toggle(isOn: $model.glass) {
                Label {
                    Text("Liquid Glass")
                    Text(glassDescription)
                } icon: { Image(systemName: "drop.halffull") }
            }
            if glass && contrast != .increased {
                LabeledContent("Glass tint") {
                    Slider(value: $model.glassTint, in: 0...1, step: 0.05) { Text("Glass tint") }
                        .labelsHidden().frame(maxWidth: 200)
                    Text(model.glassTint, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().frame(minWidth: 45, alignment: .trailing)
                }
            }
            Toggle(isOn: $model.compact) {
                Label {
                    Text("Compact tool list")
                    Text("Show tools in a narrow window with a single column.")
                } icon: { Image(systemName: "list.bullet") }
            }
        }
        .toggleStyle(.switch)
    }

    private var glassDescription: String {
        if model.glass && reduceTransparency {
            return String(localized: "Reduce Transparency is on in macOS. Navigation stays opaque.")
        }
        if glass, #unavailable(macOS 26) {
            return String(localized: "This Mac uses frosted material. Liquid Glass requires macOS 26 or later.")
        }
        return String(localized: "Use translucent surfaces for navigation and floating controls.")
    }

    private var outputFolder: some View {
        Section {
            Label(directory.path, systemImage: "folder")
                .lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(directory.path)
            HStack {
                Button("Choose folder…") {
                    Q.pickFolder(message: String(localized: "Library lists files in this folder and its subfolders, including files created by other apps.")) { folder in
                        guard FileManager.default.isWritableFile(atPath: folder.path) else {
                            model.error = String(localized: "Choose a folder that you can write to.")
                            return
                        }
                        UserDefaults.standard.set(folder.path, forKey: "outputDirectory")
                        directory = Q.outputDirectory
                    }
                }
                Button("Use default") {
                    UserDefaults.standard.removeObject(forKey: "outputDirectory")
                    directory = Q.outputDirectory
                }
                Spacer()
                Button("Open in Finder") { model.showOutput() }
            }
        } header: {
            Text("Output folder")
        } footer: {
            Text("Library can show files from other apps. Choose a dedicated output folder. Earlier exports stay in place.")
        }
    }

    private var localTools: some View {
        Section {
            ForEach(AppHelper.all) { helper in
                let exe = Q.executable(helper.id)
                let bundled = exe?.path.hasPrefix(Bundle.main.bundleURL.path + "/") ?? false
                let missing = helper.required ? String(localized: "Missing · Reinstall QUANT") : String(localized: "Not installed")
                toolStatus(helper.title, installed: exe != nil, status: exe == nil ? missing :
                           (bundled ? String(localized: "Bundled") : String(localized: "On this Mac")))
                    .help(exe?.path ?? missing)
            }
            .id(refreshing)
            let bundled = Q.hasStemModels
            toolStatus(String(localized: "Spleeter & ONNX for Voice Split"), installed: bundled,
                       status: bundled ? String(localized: "Bundled") : String(localized: "Not bundled"))
        } header: {
            HStack {
                Text("Local tools")
                Spacer()
                Button("Check again") { refreshing = UUID() }.controlSize(.small)
            }
        } footer: {
            Text("Tools request access to the screen, microphone, system audio or local network when you use them. Review permissions in System Settings → Privacy & Security.")
        }
    }

    private func toolStatus(_ title: String, installed: Bool, status: String) -> some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                Image(systemName: installed ? "checkmark.circle.fill" : "minus.circle")
                    .foregroundStyle(installed ? MacInk.success : .hint).accessibilityHidden(true)
                Text(status)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var about: some View {
        Section("About QUANT") {
            VStack(alignment: .leading, spacing: 6) {
                Text("macOS \(Q.release) · Based on \(Q.base)").font(.headline)
                Text("An independent macOS port of the open-source project by noqter and contributors. The Mac version uses the original catalog, icons and Rust conversion engine. Some tools work differently on macOS.")
                    .foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Link("Original project", destination: URL(string: "https://github.com/noqter/QUANT")!)
                Spacer()
                Button("Licenses") {
                    if let root = Bundle.main.resourceURL {
                        NSWorkspace.shared.open(root.appendingPathComponent("licenses"))
                    }
                }
            }
        }
    }
}
