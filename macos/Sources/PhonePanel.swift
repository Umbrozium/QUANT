import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Each session has a single direction. Editing the selection requires a new link.
struct PhonePanel: View {
    let id: String
    @StateObject private var model = PhoneModel()
    @State private var receive = false
    @State private var files = [URL]()
    @State private var draft = QEditorBuffer()
    @State private var addresses = [BridgeLAN]()
    @State private var address = ""
    @Environment(\.scenePhase) private var scenePhase

    private var clipboard: Bool { id == "clipboard" }
    private var oneUse: Bool { id == "filelink" }
    private var ready: Bool {
        guard !address.isEmpty else { return false }
        if receive { return true }
        return clipboard ? PhoneTransfer.canSend(draft.text) : !files.isEmpty
    }
    private var transfer: PhoneTransfer {
        if receive { return clipboard ? .receiveText : .receiveFile }
        return clipboard ? .text(draft.text) : .files(files, oneUse: oneUse)
    }
    private var summary: String {
        if receive { return clipboard ? String(localized: "Receive one message") : String(localized: "Receive one file") }
        if clipboard { return String(localized: "Sharing text · \(draft.text.utf8.count.formatted()) bytes") }
        if let file = files.first, files.count == 1 {
            return oneUse ? String(localized: "One download · \(file.lastPathComponent)") : String(localized: "Sharing · \(file.lastPathComponent)")
        }
        return String(localized: "Sharing \(files.count) files")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.active {
                activeSession
            } else {
                if !oneUse {
                    Picker("Direction", selection: $receive) {
                        Text("Send from Mac").tag(false)
                        Text("Receive on Mac").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: receive) { model.clearResult() }
                }
                if receive {
                    Text(clipboard
                         ? String(localized: "Approve one message of up to 64 KiB. You can review it before copying it.")
                         : String(localized: "Approve one file of up to 64 MiB. It will be saved in your QUANT output folder."))
                        .foregroundStyle(MacInk.hint)
                    if !clipboard {
                        Text(Q.outputDirectory.path).font(.caption).textSelection(.enabled)
                        Text("Unrecognized file types are saved with a .download extension.")
                            .font(.caption).foregroundStyle(MacInk.hint)
                    }
                } else if clipboard {
                    textSelection
                } else {
                    fileSelection
                }
                if let notice = transfer.exposureNotice {
                    Label(notice, systemImage: "exclamationmark.shield")
                        .font(.callout).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if addresses.isEmpty {
                        Text("Join a private Wi-Fi or Ethernet network with IPv4.").foregroundStyle(MacInk.hint)
                    } else {
                        Picker("Local IP", selection: $address) {
                            ForEach(addresses) { network in
                                Text("\(network.name) · \(network.id)").tag(network.id)
                            }
                        }.fixedSize()
                    }
                    Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
                    Spacer()
                    Button(oneUse ? String(localized: "Create one-time link") : receive ? String(localized: "Start receiving") : String(localized: "Start sharing")) {
                        model.start(address: address, mode: transfer)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ready)
                }
            }

            if !model.status.isEmpty {
                Text(model.status).foregroundStyle(MacInk.hint).textSelection(.enabled)
            }
            if let file = model.receivedFile {
                HStack {
                    Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Show in Finder") { Q.reveal(file) }
                }
            }
            if let message = model.receivedText {
                GroupBox {
                    ScrollView {
                        Text(verbatim: message).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 140)
                }
                Button("Copy received text", systemImage: "doc.on.doc") {
                    model.status = Q.copy(message) ? String(localized: "Text copied.") : Q.copyIssue
                }
            }
            Divider()
            Label("Use a trusted local network. HTTP is unencrypted. Anyone with the link on this network can open it.", systemImage: "network")
                .foregroundStyle(MacInk.hint).font(.callout).fixedSize(horizontal: false, vertical: true)
            Text("Links last up to 10 minutes. Leaving this tool stops all transfers.")
                .font(.caption).foregroundStyle(MacInk.hint)
        }
        .onAppear(perform: refresh)
        .onDisappear { model.stop() }
        .onChange(of: scenePhase) { if scenePhase == .background { model.stop() } }
        .onReceive(QSession.interruptionsPublisher) { _ in model.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in model.stop() }
    }

    private func refresh() {
        (addresses, address) = BridgeLAN.selection(keeping: address)
    }

    @ViewBuilder private var fileSelection: some View {
        HStack {
            Button(oneUse ? String(localized: "Choose file…") : String(localized: "Choose files…"), systemImage: "folder") {
                Q.pickFiles([.data], multiple: !oneUse) { chosen in
                    model.clearResult()
                    guard chosen.count <= PhoneTransfer.maxFiles else {
                        model.status = String(localized: "Select up to eight files.")
                        return
                    }
                    files = chosen
                }
            }
            Text(oneUse ? String(localized: "Up to 2 GiB. The first download uses the link, even if interrupted.") : String(localized: "Up to eight files, 2 GiB each."))
                .foregroundStyle(MacInk.hint)
        }
        ForEach(files, id: \.self) { file in
            HStack {
                Label(file.lastPathComponent, systemImage: "doc").lineLimit(1).truncationMode(.middle).help(file.path)
                Spacer()
                Button("Remove", systemImage: "xmark.circle") { files.removeAll { $0 == file } }
                    .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder private var textSelection: some View {
        HStack {
            Button("Paste text", systemImage: "doc.on.clipboard") {
                let data = NSPasteboard.general.data(forType: .string)
                guard (data?.count ?? 0) <= PhoneTransfer.maxText else {
                    model.status = String(localized: "Choose up to 64 KiB of text.")
                    return
                }
                do {
                    draft.text = try QEditorBuffer.clipboardText(from: data)
                    model.clearResult()
                } catch { model.status = error.localizedDescription }
            }
            Button("Clear") { draft.text = ""; model.clearResult() }.disabled(draft.text.isEmpty)
            Spacer()
            Text("\(draft.text.utf8.count) / 65,536 bytes")
                .foregroundStyle(draft.text.utf8.count > PhoneTransfer.maxText ? MacInk.problem : .hint)
        }
        GroupBox {
            QPlainEditor(title: String(localized: "Text to share"), text: $draft.text)
                .frame(height: 110)
                .overlay(alignment: .topLeading) {
                    if draft.text.isEmpty {
                        Text("Type or paste text to share.").foregroundStyle(MacInk.hint)
                            .padding(.horizontal, 6).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        }
        Text("Only the text above will be shared. Remove sensitive information first.").foregroundStyle(MacInk.hint)
    }

    @ViewBuilder private var activeSession: some View {
        HStack(spacing: 18) {
            if let code = model.code {
                Image(code, scale: 2, label: Text("QR code for the local link"))
                    .interpolation(.none).frame(width: 198, height: 198)
                    .background(.white, in: RoundedRectangle(cornerRadius: 10))
            }
            VStack(alignment: .leading, spacing: 12) {
                if let link = model.link {
                    Text("Scan with your phone on the same network.").font(.headline)
                    Text(verbatim: summary).foregroundStyle(MacInk.hint)
                        .lineLimit(1).truncationMode(.middle).help(summary)
                    Text(verbatim: link.url).font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if let notice = transfer.exposureNotice {
                        Label(notice, systemImage: "exclamationmark.shield")
                            .font(.callout).foregroundStyle(MacInk.hint).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Text("Expires in")
                        Text(link.expiry, style: .timer).monospacedDigit()
                    }.foregroundStyle(MacInk.hint)
                } else {
                    ProgressView("Starting local link…")
                }
                HStack {
                    if let link = model.link {
                        Button("Copy link", systemImage: "doc.on.doc") {
                            model.status = Q.copy(link.url) ? String(localized: "Link copied.") : Q.copyIssue
                        }
                    }
                    Button("Stop", role: .destructive) { model.stop() }
                }
            }
        }
        if let offer = model.offer {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Check the code on the sending device").font(.headline)
                    Text(offer.code).font(.title2.monospaced().bold()).textSelection(.enabled)
                    let size = ByteCountFormatter.string(fromByteCount: Int64(offer.size), countStyle: .file)
                    Text(verbatim: "\(offer.peer)  ·  \(offer.name)  ·  \(size)")
                        .lineLimit(4).truncationMode(.middle).textSelection(.enabled)
                        .help("\(offer.name) · \(offer.size.formatted()) bytes")
                    HStack {
                        Button("Decline", role: .destructive) { model.answer(offer, allow: false) }
                        Button("Allow once") { model.answer(offer, allow: true) }.buttonStyle(.borderedProminent)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }
        }
        if let fraction = model.progress { ProgressView(value: fraction) }
    }
}

@MainActor private final class PhoneModel: ObservableObject {
    private var server: PhoneServer? { didSet { active = server != nil } }
    @Published var link: PhoneLink?
    @Published var code: CGImage?
    @Published var offer: PhoneOffer?
    @Published var status = ""
    @Published var progress: Double?
    @Published var receivedFile: URL?
    @Published var receivedText: String?
    private var generation = UUID()
    @Published private(set) var active = false

    func clearResult() {
        receivedText = nil
        receivedFile = nil
        status = ""
    }

    func start(address: String, mode: PhoneTransfer) {
        guard !active else { return }
        clearResult()
        let current = UUID()
        generation = current
        let server = PhoneServer(address: address, mode: mode) { [weak self] event in
            DispatchQueue.main.async {
                guard let self, self.generation == current else { return }
                switch event {
                case let .ready(link, code): self.link = link; self.code = code
                case .approval(let request): self.offer = request
                case .status(let message): self.status = message; self.progress = nil
                case .progress(let value): self.progress = value
                case .receivedFile(let url): self.receivedFile = url
                case .receivedText(let text): self.receivedText = text
                case .ended(let reason): self.stop(reason)
                }
            }
        }
        self.server = server
        server.start()
    }

    func answer(_ request: PhoneOffer, allow: Bool) {
        guard offer?.id == request.id else { return }
        offer = nil
        server?.answer(request.id, allow: allow)
    }

    func stop(_ message: String = String(localized: "Sharing stopped.")) {
        guard let server else { return }
        generation = UUID()
        server.stop()
        self.server = nil
        link = nil
        code = nil
        offer = nil
        progress = nil
        status = message
    }

    deinit { server?.stop() }
}
