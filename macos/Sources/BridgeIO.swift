import AppKit
import Darwin
import Foundation
import ImageIO

struct BridgeInput: Decodable {
    let k: String
    let x: Int?
    let y: Int?
    let text: String?
}

struct BridgeSpeakerReport: Decodable, Equatable {
    enum State: String, Decodable {
        case starting, waiting, silent, playing, interrupted, failed, stopped
    }
    let state: State
    let peak: Int
    let bufferMs: Int
    let seq: Int

    var valid: Bool {
        (0...100).contains(peak) && (0...1000).contains(bufferMs) && (1...2_147_483_647).contains(seq)
    }
}

enum BridgeJPEGReason: String {
    case api, setup, profile, startup, input, encoder, output, bitstream
    case timeout, stalled, slow, network, decoder, order, transport, `extension`

    var message: String {
        switch self {
        case .api: return String(localized: "This browser does not expose the video encoding APIs.")
        case .setup: return String(localized: "The phone could not set up H.264 in time.")
        case .profile: return String(localized: "The browser does not support the requested H.264 profile.")
        case .startup: return String(localized: "The phone could not start the H.264 encoder.")
        case .input: return String(localized: "The encoder could not read the camera frame.")
        case .encoder: return String(localized: "The phone’s H.264 encoder stopped.")
        case .output: return String(localized: "The encoder returned an invalid or oversized frame.")
        case .bitstream: return String(localized: "The phone sent an incompatible H.264 format.")
        case .timeout: return String(localized: "The first H.264 frame took too long.")
        case .stalled: return String(localized: "The H.264 encoder stopped responding.")
        case .slow: return String(localized: "H.264 encoding was too slow on this phone.")
        case .network: return String(localized: "Video uploads took too long. Try a stronger Wi-Fi signal.")
        case .decoder: return String(localized: "The Mac could not decode this H.264 stream.")
        case .order: return String(localized: "Video packets arrived too far out of order.")
        case .transport: return String(localized: "The H.264 connection was interrupted.")
        case .extension: return String(localized: "This copy of the app is missing its H.264 camera script.")
        }
    }
}

enum BridgeEvent {
    case ticket(String, String, String, CGImage?)
    case pair(String, String)
    case ready, clear, closed, mirrorPaused, mirror(UInt32, BridgeMirrorEncoder.Profile)
    case camera(BridgeCameraFrame), snapshot(UInt32)
    case jpegReason(BridgeJPEGReason)
    case relay(BridgeCameraRelay.Status), relayJPEG(UInt32)
    case speaker(BridgeSpeakerReport)
    case pcm(Data)
    case input(BridgeInput)
    case failure(String)
}

enum BridgeProtocol {
    /// The short-lived private key is piped directly to Node, never written to disk or arguments.
    static func identity(for ip: String, timeout: DispatchTimeInterval = .seconds(10),
                         launch: (Process) throws -> Void = { try $0.run() }) throws -> (cert: String, key: String) {
        guard ip == BridgeLAN.loopback || BridgeLAN.isPrivate(ip) else { throw QError("Choose a private LAN address.") }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.environment = [:]
        process.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                             "-sha256", "-subj", "/CN=QUANT", "-addext", "subjectAltName=IP:\(ip)",
                             "-addext", "basicConstraints=critical,CA:FALSE", "-addext", "extendedKeyUsage=serverAuth",
                             "-keyout", "/dev/stdout", "-out", "/dev/stdout"]
        process.standardOutput = pipe
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try launch(process)
        // Keep the key on a pipe. A stalled generator must not hold the bridge
        // writer queue (and its pending Stop) indefinitely.
        let deadline = DispatchSource.makeTimerSource()
        deadline.schedule(deadline: .now() + timeout)
        deadline.setEventHandler { [weak process] in
            guard let process, process.isRunning else { return }
            QLaunchedProcess(process).signal(SIGKILL)
        }
        deadline.resume()
        defer { deadline.cancel() }
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        let pem = String(decoding: output, as: UTF8.self)
        guard process.terminationStatus == 0, let split = pem.range(of: "-----BEGIN CERTIFICATE-----"),
              pem[..<split.lowerBound].contains("PRIVATE KEY-----") else {
            throw QError("Could not create the temporary HTTPS certificate.")
        }
        return (String(pem[split.lowerBound...]), String(pem[..<split.lowerBound]))
    }

    /// One explicit integration point. Neither JS formatting nor the position
    /// of an HTML row determines which controls are available on the phone.
    static func mobilePage(_ html: String, mode: BridgeMode, typing: Bool,
                           script: String? = nil, german: [String: String]? = nil) throws -> String {
        let marker = "/*__QUANT_HOST__*/"
        let parts = html.components(separatedBy: marker)
        guard parts.count == 2, ["__API__", "__MODE__", "__LANG__"].allSatisfy({
            html.components(separatedBy: $0).count == 2
        }) else { throw QError("The bundled phone page is missing.") }

        let labels = german ?? ["Virtual Microphone": "Phone Microphone", "Virtual Display": "Mirror Display"]
        let config: [String: Any] = ["lang": german == nil ? "en" : "de", "labels": labels,
                                     "typing": mode == .touchpad && typing]
        let bytes = try JSONSerialization.data(withJSONObject: config, options: .sortedKeys)
        // Keep translations inside the script, and leave the template keys
        // for the local bridge alone even if a string contains a literal key.
        let json = String(decoding: bytes, as: UTF8.self)
            .replacingOccurrences(of: "<", with: #"\u003c"#)
            .replacingOccurrences(of: "__", with: #"\u005f\u005f"#)
        return parts[0] + "const quantMac=" + json + ";\n" + (script ?? "") + "\n" + parts[1]
    }

    static func phoneLabels() -> [String: String]? {
        guard Bundle.main.preferredLocalizations.first == "de",
              let url = Bundle.main.url(forResource: "Phone", withExtension: "strings"),
              let data = try? Data(contentsOf: url),
              var labels = try? PropertyListDecoder().decode([String: String].self, from: data) else { return nil }
        for title in ["Remote Touchpad", "Wi-Fi Speaker", "Virtual Camera"] { labels[title] = QLanguage.catalog(title) }
        labels["Virtual Display"] = QLanguage.catalog("Mirror Display")
        labels["Virtual Microphone"] = QLanguage.catalog("Phone Microphone")
        return labels
    }

    static func cameraJPEG(_ data: Data, fps: Int) -> BridgeCameraFrame? {
        guard data.count <= 640_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, (1...1280).contains(w),
              let h = props[kCGImagePropertyPixelHeight] as? Int, (1...1280).contains(h) else { return nil }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: BridgeCameraFrame.maxPreviewEdge
        ] as CFDictionary) else { return nil }
        return BridgeCameraFrame(image: image, width: w, height: h, codec: .jpeg, fps: fps)
    }

    private struct Reply: Decodable {
        let url: String?, obs: String?, fingerprint: String?
        let pair: String?, ip: String?, ready: Bool?, clear: Bool?, snapshot: UInt32?, mirror: UInt32?
        let mirrorLevel: BridgeMirrorEncoder.Profile?, mirrorPaused: Bool?
        let jpeg: Data?, fps: Int?, pcm: Data?, input: BridgeInput?, jpegReason: String?
        let speaker: BridgeSpeakerReport?
        let relay: BridgeCameraRelay.Status?, relayJPEG: UInt32?
    }

    static func event(_ line: Data, mode: BridgeMode, ip: String) -> BridgeEvent? {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: line) else { return nil }
        if let address = reply.url, let fingerprint = reply.fingerprint {
            guard address.hasPrefix("https://\(ip):"), address.utf8.count < 150,
                  let url = URL(string: address), url.host == ip, url.port != nil else { return nil }
            let obs = reply.obs ?? ""
            if mode == .camera {
                guard let browser = URL(string: obs), browser.scheme == "http", browser.host == BridgeLAN.loopback,
                      browser.port != nil, browser.user == nil, browser.password == nil else { return nil }
            }
            return .ticket(address, obs, fingerprint, QRCodeImage.pairing(address))
        }
        if let code = reply.pair, let peer = reply.ip,
           code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) {
            guard ip == BridgeLAN.loopback ? peer == ip : BridgeLAN.isPrivate(peer) else {
                return .failure(String(localized: "The phone must be on your private network."))
            }
            return .pair(code, peer)
        }
        if reply.ready == true { return .ready }
        switch mode {
        case .speaker:
            if let report = reply.speaker, report.valid { return .speaker(report) }
        case .mirror:
            if reply.mirrorPaused == true { return .mirrorPaused }
            if let generation = reply.mirror { return .mirror(generation, reply.mirrorLevel ?? .full) }
        case .camera:
            if reply.clear == true { return .clear }
            if let state = reply.relay { return .relay(state) }
            if let id = reply.relayJPEG { return .relayJPEG(id) }
            if let raw = reply.jpegReason, let reason = BridgeJPEGReason(rawValue: raw) { return .jpegReason(reason) }
            if let session = reply.snapshot { return .snapshot(session) }
            if let jpeg = reply.jpeg, let frame = cameraJPEG(jpeg, fps: reply.fps ?? 0) { return .camera(frame) }
        case .microphone:
            if let data = reply.pcm, !data.isEmpty, data.count <= 16_384, data.count.isMultiple(of: 2) {
                return .pcm(data)
            }
        case .touchpad:
            if let input = reply.input { return .input(input) }
        }
        return nil
    }

    /// FileHandle.read(upToCount:) can wait for an entire block on a macOS
    /// pipe. A single POSIX read delivers even a short pairing line immediately.
    static func lines(from source: FileHandle, image: ((Data, Int) -> Void)? = nil,
                      video: ((BridgeVideoPacket) -> Void)? = nil, receive: (Data) -> Void) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let size = Darwin.read(source.fileDescriptor, &chunk, chunk.count)
            if size < 0 && errno == EINTR { continue }
            guard size > 0 else { return }
            buffer.append(contentsOf: chunk.prefix(size))
            while let first = buffer.first {
                let start = buffer.startIndex
                if first <= 6 {
                    // One kind byte, a 24-bit payload size and fps. AVC adds
                    // a session number so a delayed OBS reply cannot cross Stop.
                    let header = first == 0 ? 5 : 9
                    guard buffer.count >= header else { break }
                    let length = buffer.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) & 0x00ff_ffff) }
                    guard (4...640_000).contains(length) else { return }
                    guard buffer.count >= header + length else { break }
                    let fps = Int(buffer[start + 4])
                    autoreleasepool {
                        let bytes = buffer.subdata(in: start+header..<start+header+length)
                        if first == 0 {
                            image?(bytes, fps)
                        } else if (first & 3) == 1 || (first & 3) == 2 {
                            let session = buffer.withUnsafeBytes {
                                UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 5, as: UInt32.self))
                            }
                            video?(BridgeVideoPacket(data: bytes, fps: fps, session: session,
                                                     key: first & 3 == 1, viewer: first & 4 != 0))
                        }
                    }
                    discard(header + length, from: &buffer)
                } else {
                    guard let end = buffer.firstIndex(of: 10) else {
                        if buffer.count > 1_048_576 { return }
                        break
                    }
                    guard end - start <= 1_048_576 else { return }
                    autoreleasepool { receive(buffer.subdata(in: start..<end)) }
                    discard(end - start + 1, from: &buffer)
                }
            }
        }
    }

    /// Data.removeFirst advances a slice's start index. Appending to the
    /// same slice can retain the entire session, even when its count hits
    /// zero. Rebase periodically, keeping only the unfinished packet.
    static func discard(_ count: Int, from buffer: inout Data) {
        buffer.removeFirst(count)
        if buffer.startIndex >= 65_536 {
            buffer = buffer.subdata(in: buffer.indices)
        }
    }
}

/// One short-lived Node child for the chosen mode. The upstream script exits
/// on stdin EOF, disconnection, inactivity, or the two-hour session limit.
final class BridgeLink: @unchecked Sendable {
    private let writer = DispatchQueue(label: "quant.bridge.write", qos: .userInitiated)
    private let outgoing = DispatchSemaphore(value: 3)
    private let incoming = DispatchSemaphore(value: 8)
    private let lock = NSLock()
    private let input = Pipe()
    private var child: Process?
    private var stopped = false
    private var microphone: (@Sendable (Data) -> Void)?
    private var lastSound = Date.distantPast
    private var latestScreenFrame: String?
    private var pendingImage: BridgeEvent?
    private var cameraGeneration = 0
    private let receive: @MainActor (BridgeEvent) -> Void

    init(receive: @escaping @MainActor (BridgeEvent) -> Void) {
        self.receive = receive
    }

    var receivedAt: Date { lock.withLock { lastSound } }

    // Audio has its own render queue. A drag or resize on the main thread
    // must not postpone speech and then replay old packets in a burst.
    func routeMicrophone(_ sink: @escaping @Sendable (Data) -> Void) {
        lock.withLock {
            if !stopped { microphone = sink }
        }
    }

    // Generation and relay run in sequence. Stop owns whichever is active.
    func launchChild(_ process: Process) throws {
        try lock.withLock {
            guard !stopped, child?.isRunning != true else { throw CancellationError() }
            try process.run()
            child = process
        }
    }

    func start(mode: BridgeMode, ip: String, typing: Bool, relay: BridgeCameraRelay? = nil) {
        writer.async { [self] in
            guard !lock.withLock({ stopped }) else { return }
            do {
                guard BridgeLAN.canListen(on: ip) else {
                    throw QError("This network address is unavailable. Refresh and try again.")
                }
                guard let node = Q.executable("node") else { throw QError("Node.js is missing. Check Tools in Settings.") }
                guard let ui = Bundle.main.resourceURL?.appendingPathComponent("ui") else {
                    throw QError("The bundled phone page is missing.")
                }
                let html = try String(contentsOf: ui.appendingPathComponent("mobile.html"), encoding: .utf8)
                let extensions: [BridgeMode: String] = [.camera: "mac-camera.js", .mirror: "mac-mirror.js"]
                let script = extensions[mode].flatMap { try? String(contentsOf: ui.appendingPathComponent($0), encoding: .utf8) }
                let page = try BridgeProtocol.mobilePage(html, mode: mode, typing: typing, script: script,
                                                         german: BridgeProtocol.phoneLabels())
                let tls = try BridgeProtocol.identity(for: ip, launch: launchChild)
                var config: [String: Any] = ["mode": mode.rawValue, "ip": ip, "cert": tls.cert, "key": tls.key,
                                            "binaryPreview": mode == .camera, "videoMirror": mode == .mirror,
                                            "mirrorLevels": BridgeMirrorEncoder.Profile.allCases.count,
                                            "shortAudio": mode == .speaker,
                                            "cameraExtensionMissing": mode == .camera && script == nil,
                                            "en": true, "html": page]
                if mode == .camera, let relay {
                    config["lemur"] = ["port": relay.port, "token": relay.token] as [String: Any]
                }
                var line = try JSONSerialization.data(withJSONObject: config)
                line.append(10)
                let process = Process(), output = Pipe()
                process.executableURL = node
                process.arguments = [ui.appendingPathComponent("bridge.cjs").path]
                process.environment = ["PATH": "/usr/bin:/bin"]
                process.standardOutput = output
                process.standardInput = input
                process.standardError = FileHandle.nullDevice
                _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                try launchChild(process)
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    read(output.fileHandleForReading, mode: mode, ip: ip)
                }
                try input.fileHandleForWriting.write(contentsOf: line)
            } catch {
                post(.failure(error.localizedDescription))
            }
        }
    }

    private func read(_ source: FileHandle, mode: BridgeMode, ip: String) {
        let decoder = mode == .camera ? BridgeVideoReceiver() : nil
        // The helper forwards phone H.264 unchanged. Only a connected RTSP
        // viewer of a JPEG-only phone needs VideoToolbox on the Mac.
        var relayJPEG: (id: UInt32, encoder: BridgeJPEGRelay)?
        let jpegWriter = DispatchSemaphore(value: 1)
        var traffic = BridgeCameraTraffic()
        var lastCodec: BridgeCameraFrame.Codec?
        func present(_ picture: BridgeCameraFrame, bytes: Int) {
            var frame = picture
            if lastCodec != frame.codec { traffic = BridgeCameraTraffic() }
            lastCodec = frame.codec
            frame.megabits = traffic.record(bytes, at: ProcessInfo.processInfo.systemUptime)
            post(.camera(frame))
        }
        BridgeProtocol.lines(from: source, image: { data, fps in
            if let decoder, let frame = BridgeProtocol.cameraJPEG(data, fps: fps) {
                decoder.reset()
                present(frame, bytes: data.count)
                if let output = relayJPEG, jpegWriter.wait(timeout: .now()) == .success {
                    let bytes = try? output.encoder.encode(frame.image)
                    let packet = String(output.id) + ":" + (bytes?.base64EncodedString() ?? "")
                    if bytes == nil { relayJPEG = nil }
                    self.writer.async { [self] in
                        defer { jpegWriter.signal() }
                        guard !self.lock.withLock({ self.stopped }) else { return }
                        self.write("relayVideo", value: packet)
                    }
                }
            }
        }, video: { [self] packet in
            decoder?.receive(packet, preview: { present($0, bytes: packet.data.count) }, send: send)
        }) { line in
            guard let event = BridgeProtocol.event(line, mode: mode, ip: ip) else { return }
            if case .pcm(let bytes) = event {
                let sink = lock.withLock {
                    lastSound = Date()
                    return microphone
                }
                if let sink {
                    sink(bytes)
                    return
                }
            }
            if case .relayJPEG(let id) = event {
                relayJPEG = id == 0 ? nil : (id, BridgeJPEGRelay())
                return
            }
            if case .snapshot(let session) = event {
                decoder?.snapshot(session, send: send)
                return
            }
            if case .clear = event { decoder?.reset(); lastCodec = nil }
            post(event)
        }
        post(.closed)
    }

    private func post(_ event: BridgeEvent) {
        let streaming: Bool
        switch event {
        case .camera:
            // Redraw the most recent image after a busy UI frame. Do not
            // replay a FIFO of obsolete frames or delay Stop behind them.
            let ticket: Int? = lock.withLock {
                guard !stopped else { return nil }
                let shouldSchedule = pendingImage == nil
                pendingImage = event
                return shouldSchedule ? cameraGeneration : nil
            }
            guard let ticket else { return }
            DispatchQueue.main.async { [self] in
                let latest: BridgeEvent? = lock.withLock {
                    guard !stopped, ticket == cameraGeneration else { return nil }
                    defer { pendingImage = nil }
                    return pendingImage
                }
                if let latest { receive(latest) }
            }
            return
        case .clear:
            lock.withLock { pendingImage = nil; cameraGeneration &+= 1 }
            streaming = false
        case .pcm, .input, .speaker: streaming = true
        default: streaming = false
        }
        if streaming, incoming.wait(timeout: .now()) != .success { return }
        DispatchQueue.main.async { [self] in
            defer { if streaming { incoming.signal() } }
            guard !lock.withLock({ stopped }) else { return }
            receive(event)
        }
    }

    func send(_ field: String, value: String) {
        if field == "frame" || field == "obsFrame" {
            // At most one screen image can wait behind a blocked pipe write.
            let schedule = lock.withLock {
                guard !stopped else { return false }
                let needsWriter = latestScreenFrame == nil
                latestScreenFrame = value
                return needsWriter
            }
            guard schedule else { return }
            writer.async { [self] in
                let latest = lock.withLock {
                    defer { latestScreenFrame = nil }
                    return stopped ? nil : latestScreenFrame
                }
                if let latest { write(field, value: latest) }
            }
            return
        }
        if field == "mirrorError" || field == "videoError" {
            writer.async { [self] in
                guard !lock.withLock({ stopped }) else { return }
                write(field, value: value)
            }
        } else if outgoing.wait(timeout: .now()) == .success {
            writer.async { [self] in
                defer { outgoing.signal() }
                guard !lock.withLock({ stopped }) else { return }
                write(field, value: value)
            }
        }
    }

    /// One predictive picture in flight. Its producer can coalesce raw
    /// pictures while the pipe drains, before they enter the reference chain.
    func writeMirrorVideo(_ value: String, thenOn queue: DispatchQueue,
                          _ ready: @escaping @Sendable () -> Void) {
        writer.async { [self] in
            guard !lock.withLock({ stopped }) else { return }
            write("mirrorVideo", value: value)
            queue.async(execute: ready)
        }
    }

    private func write(_ field: String, value: String) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            var data = try encoder.encode([field: value])
            data.append(10)
            try input.fileHandleForWriting.write(contentsOf: data)
        } catch { post(.closed) }
    }

    func stop() {
        lock.withLock {
            stopped = true
            microphone = nil
            latestScreenFrame = nil
            pendingImage = nil
            if let child, child.isRunning { child.terminate() }
            child = nil
        }
        writer.async { [input] in try? input.fileHandleForWriting.close() }
    }
}
