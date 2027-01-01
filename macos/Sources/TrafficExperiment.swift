#if QUANT_EXPERIMENTAL_LIMITER
import Foundation
import os

/// One local connection per approval. Only an explicit session approval can
/// outlive a limit. All blocking I/O stays off the UI thread.
final class TrafficExperiment: Sendable {
    enum Update: Sendable {
        case ready(waitingForPorts: Bool)
        case paused(String)
        case ended(String)
    }

    private struct Limit: Sendable {
        let rate: Int
        let selected: TrafficAppPorts.Selection?

        init(rate: Int, app: pid_t?) throws {
            guard TrafficHelper.rates.contains(rate) else {
                throw QError("The temporary limit supports up to 2,000 Mbps or 250 MB/s.")
            }
            self.rate = rate
            do { selected = try app.map { try TrafficAppPorts.select(pid: $0) } }
            catch { throw QError("Couldn’t read this app’s connections. Choose another app or limit one file.") }
        }
    }

    private enum Request: Sendable { case run(Limit), pause, finish }
    private let request: OSAllocatedUnfairLock<Request>
    private let changed = DispatchSemaphore(value: 0)
    private let unavailable = QError("Couldn’t open the local connection for the temporary limit.")
    let reusable: Bool

    init(rate: Int, app: pid_t?, reusable: Bool) throws {
        self.reusable = reusable
        request = OSAllocatedUnfairLock(initialState: .run(try Limit(rate: rate, app: app)))
    }

    func start(onUpdate: @escaping @MainActor @Sendable (Update) -> Void) {
        DispatchQueue.global(qos: .utility).async { [self] in
            let notify: @Sendable (Update) -> Void = { update in
                DispatchQueue.main.async { onUpdate(update) }
            }
            do { notify(.ended(try run(notify))) }
            catch { notify(.ended(error.localizedDescription)) }
        }
    }

    func resume(rate: Int, app: pid_t?) throws {
        let limit = try Limit(rate: rate, app: app)
        let accepted = request.withLock { state in
            guard reusable, case .pause = state else { return false }
            state = .run(limit)
            return true
        }
        guard accepted else { throw QError("The limiter session has ended. Start a new limit.") }
        changed.signal()
    }

    func pause() {
        request.withLock { state in
            if case .run = state { state = reusable ? .pause : .finish }
        }
        changed.signal()
    }

    func stop() {
        request.withLock { $0 = .finish }
        changed.signal()
    }

    private func run(_ notify: @Sendable (Update) -> Void) throws -> String {
        let folder = "/private/tmp/quant-limit-" + UUID().uuidString
        let path = folder + "/control"
        guard mkdir(folder, 0o700) == 0 else { throw unavailable }
        defer { unlink(path); rmdir(folder) }
        let listener = try openSocket(path)
        defer { close(listener) }
        guard case .run(let first) = request.withLock({ $0 }) else {
            return String(localized: "Temporary limit cancelled.")
        }
        let tool = TrafficHelper.command(socket: path, rate: first.rate, oneApp: first.selected != nil,
                                         reusable: reusable)
        let result = Pipe()
        tool.standardOutput = result
        // Wake a parked worker if macOS ends the helper on its own.
        tool.terminationHandler = { [weak self] _ in self?.stop() }
        try tool.run()

        // No changes are made until a connected helper receives a valid first
        // request. Closing the listener also invalidates a late approval.
        let deadline = ContinuousClock.now + .seconds(120)
        var readFailed = false
        var connected = false
        while tool.isRunning {
            if changed.wait(timeout: .now()) == .success || ContinuousClock.now >= deadline {
                tool.terminate()
                return String(localized: "Temporary limit cancelled.")
            }
            guard let peer = acceptHelper(listener) else { continue }
            connected = true
            readFailed = exchange(peer, notify)
            close(peer)
            break
        }

        // The helper reports its outcome only after releasing its own resources.
        let until = ContinuousClock.now + .seconds(8)
        while tool.isRunning && ContinuousClock.now < until { Thread.sleep(forTimeInterval: 0.05) }
        let code = tool.isRunning ? "" : String(decoding: (try? result.fileHandleForReading.readToEnd()) ?? Data(),
                                               as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !connected && code != "cancelled" {
            return String(localized: "The administrator helper didn’t start. No network changes were made.")
        }
        switch code {
        case "stopped":
            if readFailed { return String(localized: "Couldn’t read this app’s connections. Choose another app or limit one file.") }
            return reusable ? String(localized: "Limiter session ended.") : String(localized: "Limit stopped.")
        case "cancelled": return String(localized: "Temporary limit cancelled.")
        case "conflict": return String(localized: "Another bandwidth limit or network rule is in use. QUANT stopped setup.")
        case "unsupported": return String(localized: "The current network configuration doesn’t support this temporary limit.")
        case "disconnected", "failed": return String(localized: "Temporary limit interrupted. No limit is being maintained.")
        default: return String(localized: "QUANT couldn’t confirm the network state. Check your connection before trying again.")
        }
    }

    private func openSocket(_ path: String) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8) + [UInt8(0)]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw unavailable }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw unavailable }
        let bound = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0, listen(fd, 1) == 0 else {
            close(fd)
            throw unavailable
        }
        return fd
    }

    private func acceptHelper(_ fd: Int32) -> Int32? {
        var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard Darwin.poll(&entry, 1, 150) > 0 else { return nil }
        let peer = accept(fd, nil, nil)
        guard peer >= 0 else { return nil }
        var uid = uid_t.max, gid = gid_t.max
        var yes: Int32 = 1
        var timeout = timeval(tv_sec: 8, tv_usec: 0)
        guard getpeereid(peer, &uid, &gid) == 0, uid == 0,
              fcntl(peer, F_SETFD, FD_CLOEXEC) == 0, fcntl(peer, F_SETFL, 0) == 0,
              setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0,
              setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
            close(peer)
            return nil
        }
        return peer
    }

    private func acknowledged(_ line: String, on peer: Int32) -> Bool {
        let message = Array((line + "\n").utf8)
        guard message.withUnsafeBytes({ send(peer, $0.baseAddress, $0.count, 0) }) == message.count else { return false }
        var reply = [UInt8](repeating: 0, count: 3)
        return recv(peer, &reply, 3, MSG_WAITALL) == 3 && reply == Array("ok\n".utf8)
    }

    /// Only advertise an idle session after the helper has confirmed cleanup.
    /// In this state both sides block, without polling ports or keeping rules.
    private func exchange(_ peer: Int32, _ notify: @Sendable (Update) -> Void) -> Bool {
        var waiting: Bool?
        var idle = false
        var readFailed = false
        var delay = 0
        while true {
            _ = changed.wait(timeout: idle ? .distantFuture : .now() + .milliseconds(delay))
            switch request.withLock({ $0 }) {
            case .finish:
                _ = "STOP\n".withCString { send(peer, $0, 5, 0) }
                return readFailed
            case .pause:
                guard !idle else { continue }
                guard acknowledged("PAUSE", on: peer) else { return false }
                idle = true
                waiting = nil
                notify(.paused(readFailed
                    ? String(localized: "Couldn’t read this app’s connections. Choose another app or limit one file.")
                    : String(localized: "Limit stopped.")))
                readFailed = false
            case .run(let limit):
                if idle {
                    let scope = limit.selected == nil ? "mac" : "app"
                    guard acknowledged("START \(scope) \(limit.rate * 8)", on: peer) else { return false }
                    idle = false
                }
                let line: String
                if let selected = limit.selected {
                    guard let ports = try? TrafficAppPorts.read(selected) else {
                        readFailed = true
                        pause()
                        continue
                    }
                    line = ports.request
                } else {
                    line = "ALL"
                }
                guard case .run = request.withLock({ $0 }) else { continue }
                guard acknowledged(line, on: peer) else { return false }
                let noPorts = line == "NONE"
                if waiting != noPorts {
                    notify(.ready(waitingForPorts: noPorts))
                    waiting = noPorts
                }
                delay = limit.selected == nil ? 1000 : 250
            }
        }
    }
}
#endif
