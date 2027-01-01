import SwiftUI

struct DownloadPanel: View {
    let id: String
    private struct Draft: Equatable { let id, address, choice: String }
    private var draft: Draft { Draft(id: id, address: address, choice: choice) }
    @State private var validation: (draft: Draft, plan: OnlineTool.Plan?, issue: String?)?
    @State private var address = ""
    @State private var choice: String
    @State private var task: Task<Void, Never>?
    @State private var status = ""
    @State private var percent: Double?
    @State private var result: URL?
    @State private var issue: String?

    init(id: String) {
        self.id = id
        _choice = State(initialValue: OnlineTool(id)?.defaultChoice ?? "")
    }

    var body: some View {
        if let tool = OnlineTool(id) {
            controls(tool)
                .onChange(of: draft) { reset() }
                .task(id: draft) { await validate(tool, draft) }
                .fileOperation(.downloading, task: $task)
        } else {
            Text("This download tool is unavailable.").foregroundStyle(MacInk.hint)
        }
    }

    // Debounce editing and ignore stale results. A plan never starts a download.
    private func validate(_ tool: OnlineTool, _ value: Draft) async {
        validation = nil
        guard !value.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            try await Task.sleep(for: .milliseconds(200))
            let plan = try await tool.plan(for: value.address, choice: value.choice)
            guard !Task.isCancelled, draft == value else { return }
            validation = (value, plan, nil)
        } catch {
            guard !Task.isCancelled, draft == value else { return }
            validation = (value, nil, error.localizedDescription)
        }
    }

    private func controls(_ tool: OnlineTool) -> some View {
        let valid = validation?.draft == draft && validation?.plan != nil
        let running = task != nil
        return VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        TextField(tool.site.placeholder, text: $address)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .accessibilityLabel("Public video link for \(tool.site.name)")
                        PasteButton(payloadType: String.self) { payloads in
                            if let text = payloads.first {
                                address = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        }
                    }
                    .controlSize(.large)
                    if validation?.draft == draft, let warning = validation?.issue {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(MacInk.warning).font(.callout)
                    }
                    Text(tool.site.hint).font(.callout).foregroundStyle(MacInk.hint)
                }.padding(6)
            } label: {
                Label("Public video link", systemImage: "link")
            }
            .disabled(running)

            if tool.choices.isEmpty {
                LabeledContent("Video quality", value: String(localized: "Best available"))
            } else {
                let title = tool.audio ? String(localized: "Maximum MP3 bitrate") : tool.site == .tiktok ? String(localized: "Video version") : String(localized: "Maximum resolution")
                VStack(alignment: .leading, spacing: 8) {
                    Text(title).font(.headline)
                    let picker = Picker(title, selection: $choice) {
                        ForEach(tool.choices, id: \.self) { value in Text(tool.label(value)).tag(value) }
                    }
                    .labelsHidden()
                    .disabled(running)
                    // Longer lists must still fit a narrow window in either language.
                    if tool.choices.count > 5 {
                        picker.pickerStyle(.menu).fixedSize()
                    } else {
                        picker.pickerStyle(.segmented)
                    }
                    if tool.audio {
                        Text("Existing MP3 audio at or below this bitrate is kept without re-encoding.")
                            .foregroundStyle(MacInk.hint).font(.callout)
                    } else if tool.site == .tiktok {
                        Text("“No watermark” skips sources flagged as watermarked. Embedded logos remain.")
                            .foregroundStyle(MacInk.hint).font(.callout)
                    }
                }
            }

            Text("Only save material you own or have permission to download. No sign-in or browser cookies are used.")
                .font(.callout).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                Button {
                    start(tool)
                } label: {
                    Label("Download \(tool.fileExtension.uppercased())", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!valid || running)

                if running {
                    Button("Cancel", role: .cancel) {
                        task?.cancel()
                        status = String(localized: "Cancelling…")
                        percent = nil
                    }
                    .disabled(task?.isCancelled == true)
                }
            }

            if running {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(status)
                        Spacer()
                        if let percent { Text("\(Int(percent.rounded()))%").monospacedDigit() }
                    }
                    ProgressView(value: percent, total: 100).progressViewStyle(.linear)
                        .accessibilityLabel(status)
                }
            } else if let result {
                ResultFile(url: result)
            } else if let issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .foregroundStyle(MacInk.problem).textSelection(.enabled)
            } else if !status.isEmpty {
                Text(status).foregroundStyle(MacInk.hint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reset() {
        guard task == nil else { return }
        result = nil
        issue = nil
        status = ""
        percent = nil
    }

    private func start(_ tool: OnlineTool) {
        guard task == nil, validation?.draft == draft, let plan = validation?.plan else { return }
        reset()
        status = String(localized: "Looking up the video…")
        let download = OnlineDownload(tool: tool, choice: choice) { message, value in
            guard !Task.isCancelled else { return }
            status = message
            percent = value
        }
        task = OnlineJobs.start { jobID in
            defer { task = nil }
            do {
                result = try await download.save(jobID, plan: plan)
            } catch {
                if Task.isCancelled { status = String(localized: "Download cancelled.") }
                else { issue = error.localizedDescription }
            }
        }
    }
}
