import Darwin
import Foundation
import Network

/// Both phone servers bind a single active private IPv4 address. Loopback is
/// reserved for local diagnostics and never appears in the network pickers.
struct BridgeLAN: Identifiable {
    static let loopback = "127.0.0.1"
    let name: String
    let id: String

    static func isPrivate(_ ip: IPv4Address) -> Bool {
        let b = Array(ip.rawValue)
        return b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
    }

    static func isPrivate(_ host: String) -> Bool {
        // Only accept a canonical dotted quad, even if a parser accepts a suffix.
        guard let ip = IPv4Address(host), isPrivate(ip) else { return false }
        return ip.rawValue.map(String.init).joined(separator: ".") == host
    }

    init?(name: String, host: String, flags: UInt32) {
        guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
              Self.isPrivate(host) else { return nil }
        self.name = name
        id = host
    }

    static func selection(keeping previous: String, from available: [Self] = list()) -> ([Self], String) {
        let ordered = available.sorted {
            if $0.name.hasPrefix("en") != $1.name.hasPrefix("en") { return $0.name.hasPrefix("en") }
            if $0.name == $1.name { return $0.id < $1.id }
            return $0.name.compare($1.name, options: .numeric) == .orderedAscending
        }
        var seen = Set<String>()
        let unique = ordered.filter { seen.insert($0.id).inserted }
        return (unique, seen.contains(previous) ? previous : unique.first?.id ?? "")
    }

    static func canListen(on host: String) -> Bool {
        host == loopback || list().contains { $0.id == host }
    }

    private static func list() -> [Self] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return [] }
        defer { freeifaddrs(head) }
        return sequence(first: head, next: { $0.pointee.ifa_next }).compactMap { pointer in
            let item = pointer.pointee
            guard let address = item.ifa_addr, address.pointee.sa_family == AF_INET else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            let host = buffer.withUnsafeBytes { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            return Self(name: String(cString: item.ifa_name), host: host, flags: item.ifa_flags)
        }
    }
}
