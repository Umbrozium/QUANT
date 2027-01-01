import Combine
import Foundation
import QuartzCore

/// A short, opt-in measurement on the user's actual connection. Only
/// timings and format counters live here. No pixels, host names or device IDs.
struct BridgeMotionSample {
    static let duration: CFTimeInterval = 10
    let start: CFTimeInterval
    private(set) var updates = 0
    private var last: CFTimeInterval
    private var maximumGap: CFTimeInterval = 0
    private(set) var seconds = [Int](repeating: 0, count: Int(duration))
    private var resolutions = [Int: Int]()
    private var codecs = Set<BridgeCameraFrame.Codec>()

    init(start: CFTimeInterval) {
        self.start = start
        last = start
    }

    mutating func record(at now: CFTimeInterval, shortEdge: Int, codec: BridgeCameraFrame.Codec) {
        guard now > last, now <= start + Self.duration else { return }
        maximumGap = max(maximumGap, now - last)
        last = now
        updates += 1
        let bucket = min(seconds.count - 1, Int(ceil(now - start)) - 1)
        seconds[bucket] += 1
        resolutions[shortEdge, default: 0] += 1
        codecs.insert(codec)
    }

    var rate: Double { Double(updates) / Self.duration }
    var longestPause: Int { Int((1000 * max(maximumGap, start + Self.duration - last)).rounded()) }

    // Weight each displayed frame equally. If two sizes tie, report the lower one.
    var format: String {
        guard let low = resolutions.keys.min(), let high = resolutions.keys.max(),
              let common = resolutions.max(by: { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value })
        else { return String(localized: "No frames displayed") }
        let codec = codecs.map(\.rawValue).sorted().joined(separator: " + ")
        if low == high { return "\(codec) · \(low)p" }
        // A resolution is a label (1080p), not a locale-grouped quantity.
        return String(localized: "\(codec) · most common \(String(common.key))p · \(String(low))p–\(String(high))p")
    }

    var timing: String {
        String(format: String(localized: "%.1f fps · longest gap %d ms"), locale: Locale.current, rate, longestPause)
    }

    var summary: String {
        let counts = seconds.map(String.init).joined(separator: ", ")
        return String(localized: "QUANT · 10 s camera preview\n\(format)\n\(timing)\nFrames per second · \(counts)")
    }
}

@MainActor
final class BridgeMotionCheck: ObservableObject {
    @Published private(set) var started: CFTimeInterval?
    @Published private(set) var result: BridgeMotionSample?
    private var measurement: BridgeMotionSample?
    private var timer: Task<Void, Never>?

    func begin() {
        cancel()
        let now = CACurrentMediaTime()
        measurement = BridgeMotionSample(start: now)
        started = now
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(BridgeMotionSample.duration)) } catch { return }
            self?.finish()
        }
    }

    func display(at now: CFTimeInterval, frame: BridgeCameraFrame) {
        measurement?.record(at: now, shortEdge: min(frame.width, frame.height), codec: frame.codec)
    }

    func finish() {
        guard let sample = measurement else { return }
        cancel()
        result = sample
    }

    func cancel() {
        timer?.cancel()
        timer = nil
        started = nil
        measurement = nil
        result = nil
    }
}
