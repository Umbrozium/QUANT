import Foundation
import Network
import NetworkExtension

/// Dispatches decisions about inbound lengths only. The system holds data
/// while a flow is paused. Never copy, log or forward the supplied payload.
@objc(DownloadFilter)
final class DownloadFilter: NEFilterDataProvider, NSXPCListenerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var listener: NSXPCListener?
    private var owner: NSXPCConnection?
    private var budget: TrafficBudget?
    private var paused: [UUID: NEFilterFlow] = [:]
    private let clock = DispatchQueue(label: "org.quant-community.mac.traffic.release", qos: .userInitiated)

    override func startFilter(completionHandler: @escaping (Error?) -> Void) {
        guard let service = TrafficService() else {
            completionHandler(CocoaError(.fileReadCorruptFile))
            return
        }
        let listener = NSXPCListener(machServiceName: service.name)
        listener.setConnectionCodeSigningRequirement(service.requirement(for: TrafficService.hostID))
        listener.delegate = self
        lock.withLock { self.listener = listener }
        listener.resume()
        completionHandler(nil)
    }

    override func stopFilter(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        let (endpoint, client) = lock.withLock {
            let pair = (listener, owner)
            listener = nil
            return pair
        }
        endpoint?.invalidate()
        if let client { disconnect(client) }
        completionHandler()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection client: NSXPCConnection) -> Bool {
        client.exportedInterface = NSXPCInterface(with: TrafficControl.self)
        client.exportedObject = TrafficLease(provider: self, connection: client)
        client.invalidationHandler = { [weak self, weak client] in
            if let client { self?.disconnect(client) }
        }
        client.interruptionHandler = client.invalidationHandler
        return lock.withLock {
            guard self.listener === listener, owner == nil else { return false }
            owner = client
            client.resume()
            return true
        }
    }

    fileprivate func start(_ client: NSXPCConnection, rate: Int, process: Int32) -> Bool {
        lock.withLock {
            guard listener != nil, owner === client, budget == nil else { return false }
            budget = TrafficBudget(rate: rate, process: process, uid: client.effectiveUserIdentifier)
            return budget != nil
        }
    }

    private func disconnect(_ client: NSXPCConnection) {
        let flows = lock.withLock { () -> [NEFilterFlow] in
            guard owner === client else { return [] }
            owner = nil
            budget = nil
            let flows = Array(paused.values)
            paused.removeAll()
            return flows
        }
        for flow in flows { resumeFlow(flow, with: NEFilterDataVerdict.allow()) }
        client.invalidate()
    }

    private static func source(_ flow: NEFilterFlow) -> (Int32, uid_t)? {
        guard let data = flow.sourceAppAuditToken, data.count == MemoryLayout<audit_token_t>.size else { return nil }
        let token = data.withUnsafeBytes { $0.loadUnaligned(as: audit_token_t.self) }
        return (audit_token_to_pid(token), audit_token_to_euid(token))
    }

    // A socket created with protocol 0 selects the default for its type.
    // The local capture, camera and OBS loops must keep their own timing.
    static func transport(family: Int32, type: Int32, proto: Int32, endpoint: Network.NWEndpoint?) -> Int32? {
        guard family == AF_INET || family == AF_INET6 else { return nil }
        if case let .hostPort(host, _) = endpoint {
            switch host {
            case .ipv4(let address):
                guard address.rawValue.first != 127 else { return nil }
            case .ipv6(let address):
                guard !address.isLoopback, !(address.isIPv4Mapped && address.asIPv4?.rawValue.first == 127) else { return nil }
            case .name(let name, _):
                guard !["localhost", "localhost."].contains(name.lowercased()) else { return nil }
            @unknown default: return nil
            }
        }
        // Unconnected UDP may only supply an endpoint at data time.
        if type == SOCK_DGRAM && (proto == 0 || proto == IPPROTO_UDP) { return IPPROTO_UDP }
        if type == SOCK_STREAM && (proto == 0 || proto == IPPROTO_TCP) { return IPPROTO_TCP }
        return nil
    }

    private static func transport(_ socket: NEFilterSocketFlow) -> Int32? {
        transport(family: socket.socketFamily, type: socket.socketType,
                  proto: socket.socketProtocol, endpoint: socket.remoteFlowEndpoint)
    }

    override func handleNewFlow(_ flow: NEFilterFlow) -> NEFilterNewFlowVerdict {
        guard let current = lock.withLock({ budget }), let socket = flow as? NEFilterSocketFlow,
              Self.transport(socket) != nil, current.includes(Self.source(flow)) else { return .allow() }
        return .filterDataVerdict(withFilterInbound: true, peekInboundBytes: Int.max,
                                  filterOutbound: false, peekOutboundBytes: 0)
    }

    override func handleInboundData(from flow: NEFilterFlow, readBytesStartOffset offset: Int,
                                    readBytes: Data) -> NEFilterDataVerdict {
        guard let socket = flow as? NEFilterSocketFlow, let proto = Self.transport(socket),
              !readBytes.isEmpty else { return .allow() }
        let origin = Self.source(flow)
        return lock.withLock {
            guard let current = budget, current.includes(origin) else { return .allow() }
            guard paused.count < 512,
                  let grant = budget?.reserve(bytes: readBytes.count, datagram: proto == IPPROTO_UDP,
                                              now: ProcessInfo.processInfo.systemUptime) else {
                // Relieve overload without exempting a long-lived flow forever.
                return NEFilterDataVerdict(passBytes: readBytes.count, peekBytes: Int.max)
            }
            if grant.wait < 0.001 { return NEFilterDataVerdict(passBytes: grant.bytes, peekBytes: Int.max) }
            let key = UUID()
            paused[key] = flow
            clock.asyncAfter(deadline: .now() + grant.wait) { [weak self] in
                guard let self, let saved = self.lock.withLock({ self.paused.removeValue(forKey: key) }) else { return }
                self.resumeFlow(saved, with: NEFilterDataVerdict(passBytes: grant.bytes, peekBytes: Int.max))
            }
            return .pause()
        }
    }

    override func handleInboundDataComplete(for flow: NEFilterFlow) -> NEFilterDataVerdict { .allow() }
}

/// A disappearing app loses its lease. The filter never persists an active
/// rate, even if the user leaves the extension installed across reboots.
private final class TrafficLease: NSObject, TrafficControl {
    private weak var provider: DownloadFilter?
    private weak var connection: NSXPCConnection?

    init(provider: DownloadFilter, connection: NSXPCConnection) {
        self.provider = provider
        self.connection = connection
    }

    func begin(bytesPerSecond: Int, process: Int32, reply: @escaping (Bool) -> Void) {
        guard let provider, let connection else { reply(false); return }
        reply(provider.start(connection, rate: bytesPerSecond, process: process))
    }
}
