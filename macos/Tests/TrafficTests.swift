import Foundation

// Virtual clock, no sockets, user traffic, network settings or approval dialogs.
@main
enum TrafficTests {
    static func main() {
        let limits = TrafficBudget.rates
        for rate in [Int.min, 0, limits.lowerBound - 1, limits.upperBound + 1, Int.max] {
            precondition(TrafficBudget(rate: rate, process: 0, uid: 501) == nil)
        }
        for process: Int32 in [-1, 1] {
            precondition(TrafficBudget(rate: limits.lowerBound, process: process, uid: 501) == nil)
        }
        let app = TrafficBudget(rate: 125_000, process: 456, uid: 501)!
        precondition(app.includes((456, 501)))
        precondition(!app.includes((123, 501)))
        precondition(!app.includes((456, 502)))
        precondition(!app.includes(nil))

        // Selection is tied to both the process and its owner. Missing source
        // information must never broaden a one-app limit to the whole Mac.
        for pid: Int32 in [2, 456, Int32.max] {
            for uid: uid_t in [0, 501, uid_t.max] {
                let selected = TrafficBudget(rate: limits.lowerBound, process: pid, uid: uid)!
                precondition(selected.includes((pid, uid)))
                precondition(!selected.includes((pid == 2 ? 3 : 2, uid)))
                precondition(!selected.includes((pid, uid == 0 ? 501 : 0)))
                precondition(!selected.includes(nil))
            }
        }
        for rate in [limits.lowerBound, limits.upperBound] {
            let wholeMac = TrafficBudget(rate: rate, process: 0, uid: 501)!
            precondition(wholeMac.includes(nil))
            precondition(wholeMac.includes((456, 501)))
            precondition(wholeMac.includes((456, 502)))
        }

        // 8 simultaneous TCP flows sharing a 1 Mbit/s budget. No per-flow burst.
        var aggregate = TrafficBudget(rate: 125_000, process: 0, uid: 501)!
        precondition(aggregate.includes((789, 502)) && aggregate.includes(nil))
        var clocks = Array(repeating: 100.0, count: 8)
        var bytes = 0
        for _ in 0..<125 {
            for i in clocks.indices {
                let grant = aggregate.reserve(bytes: 32_768, datagram: false, now: clocks[i])!
                precondition(grant.bytes == 2_500)
                bytes += grant.bytes
                clocks[i] += grant.wait
            }
        }
        let elapsed = clocks.max()! - 100
        precondition(bytes == 2_500_000 && abs(elapsed - 20) < 0.000_001)
        let idle = aggregate.reserve(bytes: 16_384, datagram: false, now: 250)!
        precondition(abs(idle.wait - 0.02) < 0.000_001)

        // Never split a datagram, never charge a rejected reservation, and
        // leave room for macOS's UDP pause deadline when the link is saturated.
        var slow = TrafficBudget(rate: limits.lowerBound, process: 0, uid: 501)!
        let packet = slow.reserve(bytes: 65_507, datagram: true, now: 3)!
        precondition(packet.bytes == 65_507 && packet.wait > 5 && packet.wait < 6)
        for size in [-1, 0, 65_507, Int.max] {
            precondition(slow.reserve(bytes: size, datagram: true, now: 3) == nil)
        }
        let tail = slow.reserve(bytes: 125, datagram: true, now: 3)!
        precondition(abs(tail.wait - packet.wait - 0.01) < 0.000_001)
        var fresh = TrafficBudget(rate: limits.upperBound, process: 0, uid: 501)!
        let tiny = fresh.reserve(bytes: 1, datagram: false, now: 0)!
        precondition(tiny.wait > 0 && tiny.wait < 0.001)

        // A rejected or empty request must leave the shared schedule intact.
        // The seven-second ceiling is exclusive, including on an idle budget.
        var ceiling = TrafficBudget(rate: 12_500, process: 456, uid: 501)!
        for size in [-1, 0, 87_500, Int.max] {
            precondition(ceiling.reserve(bytes: size, datagram: true, now: 0) == nil)
        }
        precondition(ceiling.reserve(bytes: 12_500, datagram: true, now: 0)
                     == TrafficBudget.Grant(bytes: 12_500, wait: 1))
        precondition(ceiling.reserve(bytes: 75_000, datagram: true, now: 0) == nil)
        precondition(ceiling.reserve(bytes: 12_500, datagram: true, now: 0)
                     == TrafficBudget.Grant(bytes: 12_500, wait: 2))
        precondition(ceiling.reserve(bytes: 12_500, datagram: true, now: 10)
                     == TrafficBudget.Grant(bytes: 12_500, wait: 1))
        let slice = ceiling.reserve(bytes: 32_768, datagram: false, now: 11)!
        precondition(slice.bytes == 256 && abs(slice.wait - 256.0 / 12_500) < 0.000_001)
        print("PASS: traffic scope, aggregate 1 Mbit/s across 8 simulated flows, reset, idle, UDP and overload")
    }
}
