import Foundation

// Shared only by the app and its optional Network Extension. No addresses,
// content or persistent settings cross the connection.
@objc(QUANTTrafficControl) protocol TrafficControl {
    func begin(bytesPerSecond: Int, process: Int32, reply: @escaping (Bool) -> Void)
}

struct TrafficService: Sendable {
    static let hostID = "org.quant-community.mac.alpha"
    static let filterID = hostID + ".traffic-filter"
    let name: String
    let team: String

    init?(bundle: Bundle = .main) {
        guard let group = bundle.object(forInfoDictionaryKey: "QUANTTrafficGroup") as? String,
              let prefix = group.split(separator: ".").first, prefix.utf8.count == 10,
              prefix.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
              group == prefix + ".org.quant-community.mac.traffic" else { return nil }
        name = group + ".service"
        team = String(prefix)
    }

    func requirement(for identifier: String) -> String {
        "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    }
}

/// All eligible flows draw from one download budget. Give a new connection no
/// private initial burst. Bound both queued work and the time a flow is paused.
struct TrafficBudget {
    static let rates = 12_500...1_250_000_000  // bytes/s, same as a direct download
    let rate: Int
    let process: Int32 // 0 = This Mac, positive = one running app
    let uid: uid_t
    private var next: TimeInterval = 0

    init?(rate: Int, process: Int32, uid: uid_t) {
        guard Self.rates.contains(rate), process == 0 || process > 1 else { return nil }
        self.rate = rate
        self.process = process
        self.uid = uid
    }

    func includes(_ source: (pid: Int32, uid: uid_t)?) -> Bool {
        if process == 0 { return true }
        return source?.pid == process && source?.uid == uid
    }

    struct Grant: Equatable {
        let bytes: Int
        let wait: TimeInterval
    }

    // Only the length enters this calculation. Pass a bounded slice of a TCP
    // stream at a time, but never split a UDP datagram. Under extreme backlog
    // fail open rather than risking a frozen flow or macOS's UDP pause timeout.
    mutating func reserve(bytes: Int, datagram: Bool, now: TimeInterval) -> Grant? {
        guard bytes > 0 else { return nil }
        let count = datagram ? bytes : min(bytes, max(256, rate / 50))
        let deadline = max(now, next) + Double(count) / Double(rate)
        guard deadline - now < 7 else { return nil }
        next = deadline
        return Grant(bytes: count, wait: deadline - now)
    }
}
