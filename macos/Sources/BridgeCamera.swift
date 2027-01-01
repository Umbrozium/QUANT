import CoreGraphics
import Foundation
import Combine
import QuartzCore

/// Label the decoded stream. Its small display image can have a very different size.
struct BridgeCameraFrame {
    static let maxPreviewEdge = 960
    enum Codec: String { case jpeg = "JPEG", h264 = "H.264" }
    let image: CGImage
    let width: Int
    let height: Int
    let codec: Codec
    let fps: Int
    var megabits: Double?

    var resolution: String { "\(min(width, height))p" }
    var dimensions: String { "\(width) × \(height)" }
}

/// Count compressed bytes before the main thread coalesces preview frames.
struct BridgeCameraTraffic {
    private var start: CFTimeInterval?
    private var last: CFTimeInterval?
    private var bytes = 0
    private var rate: Double?

    mutating func record(_ count: Int, at now: CFTimeInterval) -> Double? {
        defer { last = now }
        guard let start, let last, now >= last, now - last < 1.5 else {
            self.start = now
            bytes = 0
            rate = nil
            return nil
        }
        bytes += count
        if now - start >= 1 {
            rate = Double(bytes) * 8 / (now - start) / 1_000_000
            self.start = now
            bytes = 0
        }
        return rate
    }
}

/// Count distinct layer updates, using the intervals between them. The time
/// spent scanning a QR code or waiting for camera permission is never sampled.
struct BridgeFrameRate {
    private var samples = [CFTimeInterval]()

    mutating func record(at now: CFTimeInterval) {
        if let last = samples.last, now <= last || now - last >= 1.5 { samples.removeAll() }
        samples.append(now)
        while let first = samples.first, now - first > 1.5 || samples.count > 180 { samples.removeFirst() }
    }

    func value(at now: CFTimeInterval) -> Int? {
        guard let first = samples.first, let last = samples.last, now - last < 1.5,
              last - first >= 0.6 else { return nil }
        return Int((Double(samples.count - 1) / (last - first)).rounded())
    }
}

/// Keep frame changes local to the display layer. In particular, assigning a
/// CGImage must not invalidate the pairing UI or lay out the entire tool panel.
@MainActor
final class BridgeCameraFeed {
    @Published private(set) var preview: CGImage?
    let motion = BridgeMotionCheck()
    var jpegReason: BridgeJPEGReason?
    private(set) var stream: BridgeCameraFrame?
    var incoming: Int { stream?.fps ?? 0 }
    var codec: String { stream?.codec.rawValue ?? "" }
    private(set) var displayed = BridgeFrameRate()
    private var lastArrival: CFTimeInterval?
    let activityChanged = PassthroughSubject<Void, Never>()

    func ingest(_ frame: BridgeCameraFrame, at now: CFTimeInterval = CACurrentMediaTime()) {
        let resumed = stream == nil || stalled(at: now)
        if resumed || stream?.codec != frame.codec { displayed = BridgeFrameRate() }
        if frame.codec == .h264 { jpegReason = nil }
        lastArrival = now
        stream = frame
        preview = frame.image
        if resumed { activityChanged.send() }
    }

    func didDisplay() {
        let now = CACurrentMediaTime()
        displayed.record(at: now)
        if let stream { motion.display(at: now, frame: stream) }
    }

    func stalled(at now: CFTimeInterval) -> Bool {
        lastArrival != nil && nextRefresh(at: now) == nil
    }

    // Only the status text and overlay need a clock. Stop at the same
    // inactivity boundary as OBS and wait for an actual frame to resume.
    func nextRefresh(at now: CFTimeInterval) -> TimeInterval? {
        guard let lastArrival, now < lastArrival + 1.5 else { return nil }
        return min(0.5, lastArrival + 1.5 - now)
    }

    func clear() {
        motion.cancel()
        lastArrival = nil
        displayed = BridgeFrameRate()
        stream = nil
        jpegReason = nil
        preview = nil
        activityChanged.send()
    }
}
