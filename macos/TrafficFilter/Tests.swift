import Foundation
import Network
import Security

// Reads the inspection copy only. Neither executable in that copy is launched.
@main
enum FilterTests {
    static func main() {
        let host = Bundle(path: CommandLine.arguments[1])!
        let path = host.bundleURL.appendingPathComponent("Contents/Library/SystemExtensions")
            .appendingPathComponent(TrafficService.filterID + ".systemextension")
        let provider = Bundle(url: path)!
        let service = TrafficService(bundle: host)!
        let filter = TrafficService(bundle: provider)!
        let config = provider.infoDictionary!["NetworkExtension"] as! [String: Any]
        precondition(host.bundleIdentifier == TrafficService.hostID)
        precondition(provider.bundleIdentifier == TrafficService.filterID)
        precondition(service.name == filter.name && config["NEMachServiceName"] as? String == service.name)
        let providers = config["NEProviderClasses"] as! [String: String]
        precondition(providers["com.apple.networkextension.filter-data"] == NSStringFromClass(DownloadFilter.self))
        for id in [TrafficService.hostID, TrafficService.filterID] {
            var requirement: SecRequirement?
            precondition(SecRequirementCreateWithString(service.requirement(for: id) as CFString,
                                                       [], &requirement) == errSecSuccess)
        }

        func transport(_ host: String?, _ type: Int32, _ proto: Int32, family: Int32 = AF_INET) -> Int32? {
            let endpoint = host.map { NWEndpoint.hostPort(host: .init($0), port: 8080) }
            return DownloadFilter.transport(family: family, type: type, proto: proto, endpoint: endpoint)
        }
        for loopback in ["127.0.0.1", "127.0.1.1", "127.255.255.254", "::1", "0:0:0:0:0:0:0:1",
                         "::ffff:127.0.0.1", "::ffff:127.255.255.254", "LOCALHOST", "localhost."] {
            precondition(transport(loopback, SOCK_STREAM, IPPROTO_TCP) == nil, loopback)
            precondition(transport(loopback, SOCK_DGRAM, IPPROTO_UDP) == nil, loopback)
        }
        for host in ["192.0.2.1", "2001:db8::1", "example.invalid"] {
            precondition(transport(host, SOCK_DGRAM, 0) == IPPROTO_UDP)
            precondition(transport(host, SOCK_STREAM, IPPROTO_TCP, family: AF_INET6) == IPPROTO_TCP)
        }
        precondition(transport(nil, SOCK_STREAM, 0) == IPPROTO_TCP)
        precondition(transport(nil, SOCK_DGRAM, IPPROTO_UDP) == IPPROTO_UDP)
        precondition(transport(nil, SOCK_STREAM, 0, family: AF_UNIX) == nil)
        precondition(transport(nil, SOCK_STREAM, 0, family: AF_UNSPEC) == nil)
        precondition(transport(nil, SOCK_RAW, IPPROTO_ICMP) == nil)
        precondition(transport(nil, SOCK_DGRAM, IPPROTO_TCP) == nil)
        precondition(transport(nil, SOCK_STREAM, IPPROTO_UDP) == nil)
        for family in [AF_INET, AF_INET6] {
            precondition(transport(nil, SOCK_STREAM, IPPROTO_TCP, family: family) == IPPROTO_TCP)
            precondition(transport(nil, SOCK_DGRAM, IPPROTO_UDP, family: family) == IPPROTO_UDP)
        }
        print("PASS: bundle and service identifiers, signing rules syntax, IPv4/IPv6 loopback exclusions and transports")
    }
}
