import CoreGraphics
import Darwin
import Foundation
import Network

enum PhoneTransfer {
    case files([URL], oneUse: Bool)
    case text(String)
    case receiveFile, receiveText

    static let maxFiles = 8
    static let maxText = 64 * 1024
    static let maxUpload = 64 * 1024 * 1024

    static func canSend(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maxText
    }

    var incomingLimit: Int? {
        switch self {
        case .receiveFile: return Self.maxUpload
        case .receiveText: return Self.maxText
        default: return nil
        }
    }

    // The link grants access to outgoing content as soon as the server starts.
    var exposureNotice: String? {
        switch self {
        case .text: return String(localized: "Anyone with the link can read the shared text. HTTP is unencrypted.")
        case .files(_, let once):
            return once
                ? String(localized: "Anyone with the link can download the file once. HTTP is unencrypted.")
                : String(localized: "Anyone with the link can download the selected files. HTTP is unencrypted.")
        case .receiveFile, .receiveText: return nil
        }
    }

    var receivesText: Bool {
        if case .receiveText = self { return true }
        return false
    }

    var singleUse: Bool {
        if case .files(_, let once) = self { return once }
        return incomingLimit != nil
    }
}

struct PhoneLink {
    let url: String
    let expiry: Date
}

struct PhoneOffer {
    let id = UUID()
    let peer: String
    let code: String
    let name: String
    let size: Int
}

enum PhoneEvent {
    case ready(PhoneLink, CGImage?)
    case approval(PhoneOffer?)
    case status(String)
    case progress(Double)
    case receivedFile(URL)
    case receivedText(String)
    case ended(String)
}

// Keep an open descriptor rather than resolving a path supplied in a later request.
private struct PhoneSource {
    let name: String
    let size: Int
    let file: FileHandle
    private let modified: timespec

    init(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw QError("Could not read \(url.lastPathComponent). Choose a local file.") }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (0...2_147_483_648).contains(info.st_size) else {
            throw QError("Select regular files up to 2 GiB each.")
        }
        name = Self.cleanName(url.lastPathComponent)
        size = Int(info.st_size)
        modified = info.st_mtimespec
    }

    func unchanged() -> Bool {
        var info = stat()
        return fstat(file.fileDescriptor, &info) == 0 && info.st_size == size
            && info.st_mtimespec.tv_sec == modified.tv_sec && info.st_mtimespec.tv_nsec == modified.tv_nsec
    }

    var disposition: String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.")
        let nameASCII = name.unicodeScalars.map { safe.contains($0) ? String($0) : "_" }.joined()
        let encoded = name.addingPercentEncoding(withAllowedCharacters: safe) ?? nameASCII
        return "attachment; filename=\"\(nameASCII)\"; filename*=UTF-8''\(encoded)"
    }

    static func cleanName(_ name: String) -> String {
        let leaf = (name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
        let reserved = CharacterSet.controlCharacters.union(.newlines).union(.init(charactersIn: "/:\\"))
        let clean = leaf.components(separatedBy: reserved).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ".")))
        // The sender's name is bounded before decoding. Preserve its suffix until
        // after type selection so long names cannot lose or change their extension.
        return clean.isEmpty ? "File" : clean
    }
}

/// Each approved upload gets a private file. Only a complete, quarantined
/// transfer can appear in the output folder, even if the app stops halfway.
private final class PhoneUpload {
    private let file: FileHandle
    private(set) var received = 0

    init() throws {
        // An anonymous file can disappear on cancellation or process exit.
        // Leave the selected destination untouched until the last byte.
        guard let stream = tmpfile() else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { fclose(stream) }
        let fd = fcntl(fileno(stream), F_DUPFD_CLOEXEC, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func append(_ data: Data) throws {
        try file.write(contentsOf: data)
        received += data.count
    }

    func finish(name: String) throws -> URL {
        let path = name as NSString
        let allowed = Set("jpg jpeg png gif heic heif avif tiff tif bmp webp dng mov mp4 m4v webm mkv avi mp3 m4a flac wav aac ogg pdf txt md csv rtf docx xlsx pptx zip".split(separator: " ").map(String.init))
        let known = allowed.contains(path.pathExtension.lowercased())
        let destination = try Q.uniqueOutput(known ? path.deletingPathExtension : name,
                                              ext: known ? path.pathExtension : "download")
        let stage = try QExportStage(in: destination.deletingLastPathComponent(), access: .ownerOnly)
        let output = try stage.writer()
        try file.seek(toOffset: 0)
        guard fcopyfile(file.fileDescriptor, output.fileDescriptor, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try output.close()
        var staged = stage.dataURL
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "QUANT",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload,
            kLSQuarantineTimeStampKey as String: Date()
        ]
        try staged.setResourceValues(values)
        return try stage.publish(staged, to: destination)
    }
}

private struct PhoneRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let length: Int

    init?(_ data: Data) {
        guard let raw = String(data: data, encoding: .ascii) else { return nil }
        let lines = raw.components(separatedBy: "\r\n")
        guard lines.count <= 80, let line = lines.first else { return nil }
        let parts = line.components(separatedBy: " ")
        guard parts.count == 3, ["GET", "POST"].contains(parts[0]), parts[2] == "HTTP/1.1" else { return nil }
        var fields = [String: String]()
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { return nil }
            let key = line[..<separator].lowercased()
            guard !key.isEmpty, fields[key] == nil,
                  key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard !value.contains(where: { $0.isNewline || $0.asciiValue == 0 }) else { return nil }
            fields[key] = value
        }
        let size = fields["content-length"] ?? "0"
        guard fields["transfer-encoding"] == nil, fields["expect"] == nil,
              size.allSatisfy(\.isNumber), let length = Int(size) else { return nil }
        method = parts[0]
        path = parts[1]
        headers = fields
        self.length = length
    }
}

private final class PhoneClient {
    // Network callbacks look up the client on the server queue. A delayed
    // callback for a closed connection cannot acquire a replacement client.
    let id = UUID()
    let connection: NWConnection
    let peer: String
    var buffer = Data()
    var upload: PhoneUpload?
    var timeout = DispatchTime.now() + 15
    var percent = -1
    var result: String?
    var saved = false

    init(_ connection: NWConnection, peer: String) {
        self.connection = connection
        self.peer = peer
    }
}

struct PhoneTimeouts {
    var consent: TimeInterval = 45
    var approval: TimeInterval = 20
    var inactivity: TimeInterval = 20
}

// One serial queue owns the listener, all connections, permissions and file handles.
// At most one transfer is in progress. A new server always gets a new capability URL.
final class PhoneServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.quant.phone", qos: .userInitiated)
    private let address: String
    private let mode: PhoneTransfer
    private let lifetime: TimeInterval
    private let timeouts: PhoneTimeouts
    private let publish: (PhoneEvent) -> Void
    private let prefix = "/" + UUID().uuidString.lowercased() + "/"
    private let nonce = UUID().uuidString
    private var host = ""
    private var expiry = Date.distantFuture
    private var deadline = DispatchTime.distantFuture
    private var listener: NWListener?
    private var sources = [PhoneSource]()
    private var page = Data()
    private var clients = [UUID: PhoneClient]()
    private var pending: (offer: PhoneOffer, client: PhoneClient)?
    private var grant: (offer: PhoneOffer, token: String, expiry: DispatchTime)?
    private var transfer: PhoneClient?
    private var ended = false

    init(address: String, mode: PhoneTransfer, lifetime: TimeInterval = 600,
         timeouts: PhoneTimeouts = PhoneTimeouts(), event: @escaping (PhoneEvent) -> Void) {
        self.address = address
        self.mode = mode
        self.lifetime = min(lifetime, 600)
        self.timeouts = timeouts
        publish = event
    }

    func start() {
        queue.async {
            guard self.listener == nil, !self.ended else { return }
            do { try self.listen() } catch { self.end(error.localizedDescription) }
        }
    }

    func stop() { queue.async { self.end(String(localized: "Sharing stopped.")) } }

    func answer(_ id: UUID, allow: Bool) {
        queue.async {
            guard self.live() else { return }
            self.expireConsent()
            guard let request = self.pending, request.offer.id == id else { return }
            self.pending = nil
            self.publish(.approval(nil))
            guard allow else {
                self.reject(request.client, "403 Forbidden")
                self.publish(.status(String(localized: "Transfer declined.")))
                return
            }
            let token = UUID().uuidString
            self.grant = (request.offer, token, .now() + self.timeouts.approval)
            self.reply(request.client, body: Data(token.utf8))
            self.publish(.status(String(localized: "Approved. Waiting for the transfer…")))
        }
    }

    private func listen() throws {
        guard let ip = IPv4Address(address), BridgeLAN.isPrivate(ip) || ip == .loopback else {
            throw QError("Choose a private network address.")
        }
        guard BridgeLAN.canListen(on: address) else {
            throw QError("This network address is unavailable. Refresh and try again.")
        }
        switch mode {
        case .files(let urls, let once):
            guard !urls.isEmpty, urls.count <= (once ? 1 : PhoneTransfer.maxFiles) else {
                throw QError("Choose files before starting.")
            }
            sources = try urls.map(PhoneSource.init)
        case .text(let text):
            guard PhoneTransfer.canSend(text) else {
                throw QError("Choose up to 64 KiB of text.")
            }
        default: break
        }
        page = PhonePage.render(mode: mode, sources: sources.map { ($0.name, $0.size) }, nonce: nonce)
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        parameters.includePeerToPeer = false
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(ip), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, !self.ended else { return }
            switch state {
            case .ready:
                guard let port = self.listener?.port, self.host.isEmpty else { return }
                self.host = self.address + ":" + String(port.rawValue)
                self.expiry = Date().addingTimeInterval(self.lifetime)
                self.deadline = .now() + self.lifetime
                let link = PhoneLink(url: "http://" + self.host + self.prefix, expiry: self.expiry)
                self.publish(.ready(link, QRCodeImage.pairing(link.url)))
                self.tick()
            case .failed(let error), .waiting(let error):
                self.end(String(localized: "Cannot start the local link. Check your network and Local Network access. \(error.localizedDescription)"))
            case .cancelled: self.end(String(localized: "Sharing stopped."))
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.live(), self.clients.count < 6,
                  case .hostPort(.ipv4(let remote), _) = connection.endpoint,
                  ip.isLoopback ? remote.isLoopback : BridgeLAN.isPrivate(remote) else {
                connection.cancel()
                return
            }
            let client = PhoneClient(connection, peer: remote.rawValue.map(String.init).joined(separator: "."))
            self.clients[client.id] = client
            connection.stateUpdateHandler = { [weak self, id = client.id] state in
                guard let self, let client = self.clients[id] else { return }
                switch state {
                case .ready:
                    guard case .hostPort(.ipv4(let local), _) = client.connection.currentPath?.localEndpoint,
                          local.rawValue == ip.rawValue else { self.close(client); return }
                    self.readHeaders(client)
                case .failed, .cancelled: self.close(client)
                default: break
                }
            }
            connection.start(queue: self.queue)
        }
        listener.start(queue: queue)
    }

    private func live() -> Bool {
        guard !ended else { return false }
        guard Date() < expiry, DispatchTime.now() < deadline else { end(String(localized: "Link expired.")); return false }
        return true
    }

    // A new request may arrive between a deadline and the next cleanup tick.
    private func expireConsent() {
        let now = DispatchTime.now()
        if let waiting = pending, waiting.client.timeout <= now {
            pending = nil
            publish(.approval(nil))
            publish(.status(String(localized: "Transfer request expired.")))
            reject(waiting.client, "408 Request Timeout")
        }
        if let grant, grant.expiry <= now {
            self.grant = nil
            publish(.status(String(localized: "Approval expired. Request a new transfer on the phone.")))
        }
    }

    private func tick() {
        guard live() else { return }
        expireConsent()
        let now = DispatchTime.now()
        for client in clients.values where client.timeout <= now { close(client) }
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.tick() }
    }

    private func end(_ reason: String) {
        guard !ended else { return }
        ended = true
        listener?.cancel()
        listener = nil
        for client in clients.values {
            client.upload = nil
            client.connection.cancel()
        }
        clients.removeAll()
        pending = nil
        grant = nil
        transfer = nil
        sources.removeAll()
        page.removeAll()
        publish(.ended(reason))
    }

    private func close(_ client: PhoneClient, sent: Bool = false) {
        guard clients.removeValue(forKey: client.id) != nil else { return }
        client.upload = nil
        client.connection.cancel()
        if pending?.client === client {
            pending = nil
            publish(.approval(nil))
            publish(.status(String(localized: "Transfer request expired.")))
        }
        if transfer === client {
            transfer = nil
            let message = (sent || client.saved ? client.result : nil) ?? String(localized: "Transfer interrupted.")
            if mode.singleUse { end(message) } else { publish(.status(message)) }
        }
    }

    private func readHeaders(_ client: PhoneClient) {
        let limit = 16_384
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: limit - client.buffer.count) {
            [weak self, id = client.id] data, _, complete, error in
            guard let self, let client = self.clients[id], self.live() else { return }
            guard error == nil, let data, !data.isEmpty else { self.close(client); return }
            client.buffer.append(data)
            if let end = client.buffer.range(of: Data("\r\n\r\n".utf8)) {
                guard let request = PhoneRequest(client.buffer.prefix(upTo: end.lowerBound)) else {
                    self.reject(client, "400 Bad Request"); return
                }
                client.buffer = Data(client.buffer.suffix(from: end.upperBound))
                self.route(client, request)
            } else if client.buffer.count >= limit || complete {
                self.reject(client, "400 Bad Request")
            } else {
                self.readHeaders(client)
            }
        }
    }

    private func route(_ client: PhoneClient, _ request: PhoneRequest) {
        guard !host.isEmpty, request.headers["host"] == host, request.path.hasPrefix(prefix),
              request.headers["origin"].map({ $0 == "http://" + host }) ?? true else {
            reject(client, "404 Not Found"); return
        }
        guard !mode.singleUse || transfer == nil else { reject(client, "410 Gone"); return }
        expireConsent()
        let route = String(request.path.dropFirst(prefix.count))
        if route == "upload", request.method == "POST", let grant,
           grant.expiry > .now(), grant.offer.peer == client.peer,
           request.headers["x-quant-approval"] == grant.token,
           request.length == grant.offer.size, client.buffer.count <= request.length {
            self.grant = nil
            transfer = client
            publish(.status(String(localized: "Receiving \(grant.offer.name)…")))
            receive(client, offer: grant.offer)
            return
        }
        guard request.length == 0, client.buffer.isEmpty else { reject(client, "400 Bad Request"); return }
        if route.isEmpty, request.method == "GET" {
            reply(client, body: page, type: "text/html; charset=utf-8")
        } else if request.method == "POST", route == "offer", let limit = mode.incomingLimit {
            offer(client, request, limit: limit)
        } else if request.method == "POST", let index = sources.indices.first(where: { route == "download/\($0)" }) {
            download(client, source: sources[index])
        } else {
            reject(client, "404 Not Found")
        }
    }

    private func offer(_ client: PhoneClient, _ request: PhoneRequest, limit: Int) {
        guard pending == nil, grant == nil, transfer == nil else { reject(client, "409 Conflict"); return }
        let fields = request.headers
        let minimum = mode.receivesText ? 1 : 0
        guard let count = fields["x-quant-size"], count.allSatisfy(\.isNumber),
              let size = Int(count), (minimum...limit).contains(size) else {
            reject(client, "413 Payload Too Large"); return
        }
        guard let code = fields["x-quant-code"], code.count == 6, code.allSatisfy(\.isNumber),
              let encoded = fields["x-quant-name"], encoded.utf8.count <= 1024,
              let name = encoded.removingPercentEncoding else { reject(client, "400 Bad Request"); return }
        let offer = PhoneOffer(peer: client.peer, code: code,
                               name: mode.receivesText ? "Text" : PhoneSource.cleanName(name), size: size)
        pending = (offer, client)
        client.timeout = .now() + timeouts.consent
        publish(.status(String(localized: "Approve only if the codes match.")))
        publish(.approval(offer))
        // The offer has no body. A browser that closes the page while approval
        // is pending must release the slot without waiting out the consent timer.
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) {
            [weak self, id = client.id] _, _, _, _ in
            guard let self, let client = self.clients[id], self.pending?.client === client else { return }
            self.pending = nil
            self.publish(.approval(nil))
            self.publish(.status(String(localized: "The sender disconnected. Ready for another request.")))
            self.close(client)
        }
    }

    private func receive(_ client: PhoneClient, offer: PhoneOffer) {
        guard live() else { return }
        do {
            if case .receiveFile = mode {
                if client.upload == nil { client.upload = try PhoneUpload() }
                try client.upload?.append(client.buffer)
                client.buffer = Data()
            }
            let count = client.upload?.received ?? client.buffer.count
            progress(client, bytes: count, total: offer.size)
            let left = offer.size - count
            if left > 0 {
                client.timeout = .now() + timeouts.inactivity
                client.connection.receive(minimumIncompleteLength: 1, maximumLength: min(left, 131_072)) {
                    [weak self, id = client.id] data, _, _, error in
                    guard let self, let client = self.clients[id], self.transfer === client else { return }
                    guard error == nil, let data, !data.isEmpty else { self.close(client); return }
                    if client.upload != nil { client.buffer = data }
                    else { client.buffer.append(data) }
                    self.receive(client, offer: offer)
                }
                return
            }
            switch mode {
            case .receiveFile:
                guard let upload = client.upload, upload.received == offer.size else { close(client); return }
                let url = try upload.finish(name: offer.name)
                client.upload = nil
                publish(.receivedFile(url))
                client.result = String(localized: "File saved in the QUANT output folder.")
            case .receiveText:
                guard let message = String(validating: client.buffer, as: UTF8.self) else {
                    client.result = String(localized: "The received text is not UTF-8.")
                    reject(client, "400 Bad Request"); return
                }
                publish(.receivedText(message))
                client.result = String(localized: "Text received. Review it before copying.")
            default: close(client); return
            }
            client.saved = true
            reply(client, body: Data("Received".utf8))
        } catch {
            client.result = String(localized: "Could not save this file. \(error.localizedDescription)")
            reject(client, "500 Internal Server Error")
        }
    }

    private func download(_ client: PhoneClient, source: PhoneSource) {
        guard transfer == nil else { reject(client, "409 Conflict"); return }
        guard source.unchanged(), (try? source.file.seek(toOffset: 0)) != nil else {
            reject(client, "410 Gone")
            publish(.status(String(localized: "File changed. Stop and choose the file again.")))
            return
        }
        transfer = client
        publish(.status(String(localized: "Sending \(source.name)…")))
        let head = headers("200 OK", type: "application/octet-stream", size: source.size, disposition: source.disposition)
        if source.size == 0 {
            client.result = String(localized: "Sent \(source.name).")
            send(client, data: head)
        } else {
            send(client, data: head) { [weak self] client in self?.stream(client, source, offset: 0) }
        }
    }

    private func stream(_ client: PhoneClient, _ source: PhoneSource, offset: Int) {
        guard live() else { return }
        let count = min(source.size - offset, 131_072)
        guard source.unchanged(), let chunk = try? source.file.read(upToCount: count),
              !chunk.isEmpty, source.unchanged() else { close(client); return }
        let next = offset + chunk.count
        progress(client, bytes: next, total: source.size)
        if next == source.size {
            client.result = String(localized: "Sent \(source.name).")
            send(client, data: chunk)
        } else {
            send(client, data: chunk) { [weak self] client in self?.stream(client, source, offset: next) }
        }
    }

    private func progress(_ client: PhoneClient, bytes: Int, total: Int) {
        let percent = total == 0 ? 100 : 100 * bytes / total
        guard client.percent != percent else { return }
        client.percent = percent
        publish(.progress(Double(percent) / 100))
    }

    private func headers(_ status: String, type: String, size: Int, disposition: String? = nil) -> Data {
        var fields = [
            "HTTP/1.1 \(status)", "Connection: close", "Content-Type: \(type)", "Content-Length: \(size)",
            "Cache-Control: no-store", "X-Content-Type-Options: nosniff", "Referrer-Policy: same-origin",
            "Content-Security-Policy: default-src 'none'; script-src 'nonce-\(nonce)'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; form-action 'self'; base-uri 'none'"
        ]
        if let disposition { fields.append("Content-Disposition: " + disposition) }
        return Data((fields.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    private func reject(_ client: PhoneClient, _ status: String) {
        reply(client, status: status, body: Data(status.utf8))
    }

    private func reply(_ client: PhoneClient, status: String = "200 OK", body: Data,
                       type: String = "text/plain; charset=utf-8") {
        var data = headers(status, type: type, size: body.count)
        data.append(body)
        send(client, data: data)
    }

    private func send(_ client: PhoneClient, data: Data, next: (@Sendable (PhoneClient) -> Void)? = nil) {
        client.timeout = .now() + timeouts.inactivity
        client.connection.send(content: data, contentContext: next == nil ? .finalMessage : .defaultMessage,
                               isComplete: true, completion: .contentProcessed { [weak self, id = client.id] error in
            guard let self, let client = self.clients[id], self.live() else { return }
            if error == nil, let next { next(client) }
            else { self.close(client, sent: error == nil) }
        })
    }
}
