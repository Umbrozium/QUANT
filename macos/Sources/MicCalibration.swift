import Foundation

/// One 10 ms RMS value per block, taken before the EQ's gain and processing.
struct MicGainBlocks {
    static let framesPerBlock = 480
    static let count = 500
    private(set) var blocks = [Float](repeating: 0, count: count)
    private(set) var peak: Float = 0
    private(set) var filled = 0
    private(set) var invalid = false
    private var frames = 0
    private var squares = 0.0

    mutating func append(_ samples: UnsafeBufferPointer<Float>) {
        guard !invalid, filled < Self.count else { return }
        for x in samples {
            guard x.isFinite else { invalid = true; return }
            peak = max(peak, abs(x))
            squares += Double(x) * Double(x)
            frames += 1
            if frames == Self.framesPerBlock {
                blocks[filled] = Float(sqrt(squares / Double(Self.framesPerBlock)))
                filled += 1
                frames = 0
                squares = 0
                if filled == Self.count { return }
            }
        }
    }
}

struct MicGainSample: Sendable, Encodable {
    let blocks: [Float]
    let peak: Float
}

enum MicGainSuggestion {
    static func tune(_ sample: MicGainSample) async throws -> Float {
        let reply = try await Q.run("quant-mac-engine", ["--tune-narration"], input: JSONEncoder().encode(sample))
        try Task.checkCancellation()
        switch reply {
        case "clipped": throw QError("The input clipped. Lower the microphone level and try again.")
        case "insufficient": throw QError("Could not measure a stable speech level. Speak normally for five seconds and try again.")
        default:
            guard let gain = Float(reply), gain.isFinite, (-20...24).contains(gain) else {
                throw QError("Could not calculate a suggested gain. Try again.")
            }
            return gain
        }
    }
}
