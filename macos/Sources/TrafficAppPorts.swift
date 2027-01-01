#if QUANT_EXPERIMENTAL_LIMITER
import Darwin

/// Reads local ports belonging to a single, already-selected process.
/// No host lookup or network activity is performed.
enum TrafficAppPorts {
    private enum ReadFailure: Error {
        case invalidProcess
        case processUnavailable
        case descriptorListUnavailable
        case descriptorListTooLarge
        case malformedDescriptorList
        case socketUnavailable(Int32)
        case tooManyPorts
    }

    struct Selection: Equatable, Sendable {
        let pid: pid_t
        let seconds: UInt64
        let microseconds: UInt64
    }

    struct Ports: Sendable {
        var tcp = Set<UInt16>()
        var udp = Set<UInt16>()

        var request: String {
            guard !tcp.isEmpty || !udp.isEmpty else { return "NONE" }
            return [tcp, udp].map { $0.sorted().map(String.init).joined(separator: " ") }
                .joined(separator: "|")
        }
    }

    static func select(pid: pid_t) throws -> Selection {
        guard pid > 1 else { throw ReadFailure.invalidProcess }

        var processInfo = proc_bsdinfo()
        let processInfoSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &processInfo, processInfoSize) == processInfoSize,
              processInfo.pbi_uid == getuid() else {
            throw ReadFailure.processUnavailable
        }

        return Selection(pid: pid, seconds: processInfo.pbi_start_tvsec, microseconds: processInfo.pbi_start_tvusec)
    }

    static func read(_ selected: Selection) throws -> Ports {
        let pid = selected.pid
        guard try select(pid: pid) == selected else { throw ReadFailure.processUnavailable }
        let descriptorStride = MemoryLayout<proc_fdinfo>.stride
        let maximumDescriptorCount = 65_536
        var descriptorCapacity = 64
        var descriptors: [proc_fdinfo]

        while true {
            var buffer = Array(repeating: proc_fdinfo(), count: descriptorCapacity)
            let byteCapacity = buffer.count * descriptorStride
            let bytesRead: Int32 = buffer.withUnsafeMutableBufferPointer { pointer -> Int32 in
                guard let baseAddress = pointer.baseAddress else { return 0 }
                return proc_pidinfo(pid, PROC_PIDLISTFDS, 0, baseAddress, Int32(byteCapacity))
            }
            guard bytesRead > 0 else { throw ReadFailure.descriptorListUnavailable }
            let byteCount = Int(bytesRead)
            guard byteCount % descriptorStride == 0, byteCount <= byteCapacity else {
                throw ReadFailure.malformedDescriptorList
            }

            if byteCount < byteCapacity {
                descriptors = Array(buffer.prefix(byteCount / descriptorStride))
                break
            }
            guard descriptorCapacity < maximumDescriptorCount else {
                throw ReadFailure.descriptorListTooLarge
            }
            descriptorCapacity = min(descriptorCapacity * 2, maximumDescriptorCount)
        }

        var ports = Ports()
        for descriptor in descriptors where descriptor.proc_fdtype == PROX_FDTYPE_SOCKET {
            var socketInfo = socket_fdinfo()
            let expectedSize = Int32(MemoryLayout<socket_fdinfo>.stride)
            let bytesRead = proc_pidfdinfo(
                pid,
                descriptor.proc_fd,
                PROC_PIDFDSOCKETINFO,
                &socketInfo,
                expectedSize
            )
            guard bytesRead == expectedSize else {
                // The selected app may close a connection between the two calls.
                if errno == EBADF || errno == ENOENT { continue }
                throw ReadFailure.socketUnavailable(descriptor.proc_fd)
            }

            let socket = socketInfo.psi
            guard socket.soi_family == AF_INET || socket.soi_family == AF_INET6 else { continue }
            guard Int32(socket.soi_state) & SOI_S_ISCONNECTED != 0 else { continue }

            let ipInfo: in_sockinfo
            if socket.soi_kind == SOCKINFO_TCP,
               socket.soi_protocol == IPPROTO_TCP,
               socket.soi_type == SOCK_STREAM {
                let tcpInfo = socket.soi_proto.pri_tcp
                guard tcpInfo.tcpsi_state == TSI_S_ESTABLISHED
                    || tcpInfo.tcpsi_state == TSI_S__CLOSE_WAIT
                    || tcpInfo.tcpsi_state == TSI_S_FIN_WAIT_1
                    || tcpInfo.tcpsi_state == TSI_S_FIN_WAIT_2
                    || tcpInfo.tcpsi_state == TSI_S_CLOSING
                    || tcpInfo.tcpsi_state == TSI_S_LAST_ACK else {
                    continue
                }
                ipInfo = tcpInfo.tcpsi_ini
            } else if socket.soi_kind == SOCKINFO_IN,
                      socket.soi_protocol == IPPROTO_UDP,
                      socket.soi_type == SOCK_DGRAM {
                ipInfo = socket.soi_proto.pri_in
            } else {
                continue
            }

            let localPort = UInt16(bigEndian: UInt16(truncatingIfNeeded: ipInfo.insi_lport))
            let remotePort = UInt16(bigEndian: UInt16(truncatingIfNeeded: ipInfo.insi_fport))
            guard localPort != 0, remotePort != 0,
                  hasUsableNonLoopbackRemoteAddress(socket: socket, ipInfo: ipInfo) else {
                continue
            }

            if socket.soi_protocol == IPPROTO_TCP { ports.tcp.insert(localPort) }
            else { ports.udp.insert(localPort) }
            guard ports.tcp.count + ports.udp.count <= 512 else { throw ReadFailure.tooManyPorts }
        }

        guard try select(pid: pid) == selected else { throw ReadFailure.processUnavailable }
        return ports
    }

    private static func hasUsableNonLoopbackRemoteAddress(socket: socket_info, ipInfo: in_sockinfo) -> Bool {
        switch socket.soi_family {
        case AF_INET:
            let address = UInt32(bigEndian: ipInfo.insi_faddr.ina_46.i46a_addr4.s_addr)
            return address != 0 && (address & 0xFF00_0000) != 0x7F00_0000
        case AF_INET6:
            let address = ipInfo.insi_faddr.ina_6
            return withUnsafeBytes(of: address) { bytes in
                guard bytes.count == 16 else { return false }
                let octets = bytes.bindMemory(to: UInt8.self)
                let isUnspecified = (0..<16).allSatisfy { octets[$0] == 0 }
                let isLoopback = (0..<15).allSatisfy { octets[$0] == 0 } && octets[15] == 1
                let isMappedIPv4Loopback = (0..<10).allSatisfy { octets[$0] == 0 }
                    && octets[10] == 0xFF
                    && octets[11] == 0xFF
                    && octets[12] == 127
                return !isUnspecified && !isLoopback && !isMappedIPv4Loopback
            }
        default:
            return false
        }
    }
}
#endif
