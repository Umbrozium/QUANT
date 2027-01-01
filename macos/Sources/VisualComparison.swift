@preconcurrency import class AVFoundation.AVAssetImageGenerator
import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ImageIO

// Decode three bounded, local samples in one FFmpeg process. The PNG strip
// keeps Image I/O and QFPrint's existing sRGB/color comparison on the same path.
enum QFVideoFrames {
    static let extensions: Set<String> = ["mkv", "avi", "webm"]
    static let samples = [0.16, 0.50, 0.84]
    static let maximumBytes: Int64 = 8 * 1024 * 1024 * 1024

    private struct Payload: Sendable {
        let seconds: Double
        let png: Data
    }

    // Cancellation reaches Q's process runner, which terminates the child.
    fileprivate static func within<T: Sendable>(_ duration: Duration,
                                     _ action: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await action() }
            group.addTask {
                try await Task.sleep(for: duration)
                throw QError("Could not sample this image.")
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    // Match AVFoundation's SDR display conversion before comparing sRGB pixels.
    // Unknown SD video conventionally uses SMPTE 170M, and HD uses BT.709.
    private static func colorFilter(_ stream: MediaInfo.Stream) throws -> String {
        if stream.hdr || stream.needsTransfer {
            throw QError("Could not sample this image.")
        }
        let pixel = stream.pix_fmt ?? ""
        if pixel.hasPrefix("rgb") || pixel.hasPrefix("bgr") || pixel.hasPrefix("gbr") {
            let primaries = stream.color_primaries ?? "unknown"
            let transfer = stream.color_transfer ?? "unknown"
            guard ["bt709", "unknown", "unspecified"].contains(primaries),
                  ["iec61966-2-1", "unknown", "unspecified"].contains(transfer)
            else { throw QError("Could not sample this image.") }
            return "scale=128:128:flags=area,format=rgb24"
        }
        let standard: String
        switch stream.color_space {
        case "bt709": standard = "bt709"
        case "smpte170m": standard = "smpte170m"
        case "bt470bg": standard = "bt470bg"
        case "bt2020nc", "bt2020ncl": standard = "bt2020"
        case nil, "unknown", "unspecified":
            standard = (stream.width ?? 0) >= 1280 || (stream.height ?? 0) > 576 ? "bt709" : "smpte170m"
        default: throw QError("Could not sample this image.")
        }
        var color = "colorspace=iall=\(standard)"
        // A 601 matrix alone does not imply gamma 2.8. Use the same
        // SDR fallback for full-range MJPEG and limited-range video.
        if standard == "bt470bg", stream.color_primaries == nil, stream.color_transfer == nil {
            color += ":iprimaries=smpte170m:itrc=bt709"
        }
        if let p = stream.color_primaries, !["unknown", "unspecified"].contains(p) {
            guard ["bt709", "smpte170m", "bt470bg", "bt470m", "bt2020", "smpte240m"].contains(p)
            else { throw QError("Could not sample this image.") }
            color += ":iprimaries=\(p)"
        }
        if let t = stream.color_transfer, !["unknown", "unspecified"].contains(t) {
            guard ["bt709", "smpte170m", "smpte240m", "gamma22", "gamma28",
                   "iec61966-2-1", "bt2020-10", "bt2020-12", "linear"].contains(t)
            else { throw QError("Could not sample this image.") }
            color += ":itrc=\(t)"
        }
        return "scale=128:128:flags=area,\(color):all=bt709:trc=iec61966-2-1:format=yuv444p,scale=in_color_matrix=bt709,format=rgb24"
    }

    private static func load(_ url: URL, demuxer: String) async throws -> Payload {
        let limits = ["-f", demuxer, "-probesize", "8388608", "-analyzeduration", "5000000"]
        let info = try await MediaInfo.probe(input: limits + ["-i", url.path], videoOnly: true)
        guard let video = info.video, let seconds = info.duration, seconds <= 86_400 else {
            throw QError("Missing video duration.")
        }
        let color = try colorFilter(video)
        var args = ["-nostdin", "-v", "error", "-max_alloc", "268435456", "-filter_complex_threads", "1",
                    "-copyts", "-start_at_zero"]
        let times = samples.map { Int((seconds * $0 * 1_000_000).rounded()) }
        // The AVI index rounds to whole ticks. As in the Rust preview,
        // leave one tick of pre-roll or read from the start if unknown.
        let lead = demuxer == "avi" ? video.tickMicros : 0
        for time in times {
            args += ["-protocol_whitelist", "file,pipe"] + limits
            if let lead, time > lead { args += ["-noaccurate_seek", "-ss", "\(time - lead)us"] }
            args += ["-threads", "1", "-i", url.path]
        }
        // As in the Rust preview, request the picture held across the seek.
        // A low-rate file can have no further frames at the 84% point.
        let filters = times.indices.map {
            "[\($0):V:0]settb=AVTB,setpts=PTS-\(times[$0]),fps=1:start_time=0:round=up:eof_action=pass,\(color),setsar=1,trim=end_frame=1[f\($0)]"
        }.joined(separator: ";") + ";[f0][f1][f2]vstack=inputs=3[out]"
        args += ["-filter_complex", filters, "-map", "[out]", "-frames:v", "1",
                 "-threads", "1", "-c:v", "png", "-f", "image2pipe", "pipe:1"]
        return Payload(seconds: seconds, png: try await Q.bytes("ffmpeg", args))
    }

    static func read(_ url: URL, size: Int64) async throws -> (seconds: Double, frames: [CGImage]) {
        try Task.checkCancellation()
        let ext = url.pathExtension.lowercased()
        guard url.isFileURL, extensions.contains(ext), size > 0, size <= maximumBytes,
              Q.executable("ffprobe") != nil, Q.executable("ffmpeg") != nil else {
            throw QError("Could not sample this image.")
        }
        let demuxer = ext == "avi" ? "avi" : "matroska"
        let payload = try await within(.seconds(12)) { try await load(url, demuxer: demuxer) }
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(payload.png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == 128, image.height == 384 else { throw QError("Could not sample this image.") }
        let frames: [CGImage] = try (0..<3).map { index in
            guard let frame = image.cropping(to: CGRect(x: 0, y: index * 128, width: 128, height: 128))
            else { throw QError("Could not sample this image.") }
            return frame
        }
        return (payload.seconds, frames)
    }
}

struct QFPrint: Sendable {
    static let photos: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "bmp", "tiff", "tif", "webp", "avif"]
    static let videos: Set<String> = Set(["mov", "mp4", "m4v"]).union(QFVideoFrames.extensions)
    var duration = 0.0
    struct Frame: Sendable {
        let edges: UInt64
        let rgba: [UInt8]

        func similar(to other: Frame) -> Bool {
            guard (edges ^ other.edges).nonzeroBitCount <= 8 else { return false }
            // Check each frame independently. Equal brightness alone can make
            // completely different colours look identical to the edge hash.
            var delta = 0
            for i in rgba.indices {
                delta += abs(Int(rgba[i]) - Int(other.rgba[i]))
                if delta > rgba.count * 13 { return false }
            }
            return true
        }
    }

    var frames = [Frame]()

    mutating func add(_ image: CGImage) throws {
        var rgba = [UInt8](repeating: 0, count: 9 * 8 * 4)
        try rgba.withUnsafeMutableBytes { raw in
            let layout = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: raw.baseAddress, width: 9, height: 8,
                                          bitsPerComponent: 8, bytesPerRow: 9 * 4,
                                          space: space, bitmapInfo: layout) else {
                throw QError("Could not sample this image.")
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: 9, height: 8))
        }
        let luminance = stride(from: 0, to: rgba.count, by: 4).map { i in
            (54 * Int(rgba[i]) + 183 * Int(rgba[i + 1]) + 19 * Int(rgba[i + 2])) >> 8
        }
        var hash: UInt64 = 0
        for row in 0..<8 {
            for column in 0..<8 {
                let index = row * 9 + column
                hash = (hash << 1) | (luminance[index] > luminance[index + 1] ? 1 : 0)
            }
        }
        frames.append(Frame(edges: hash, rgba: rgba))
    }

    func similar(to other: QFPrint) -> Bool {
        frames.count == other.frames.count && abs(duration - other.duration) <= 0.6
            && zip(frames, other.frames).allSatisfy { $0.similar(to: $1) }
    }

    private static func nativeVideo(_ url: URL) async throws -> QFPrint {
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let seconds = try await withTaskCancellationHandler {
            try await asset.load(.duration).seconds
        } onCancel: { asset.cancelLoading() }
        try Task.checkCancellation()
        guard seconds.isFinite, seconds > 0 else { throw QError("Missing video duration.") }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 128, height: 128)
        let tolerance = CMTime(seconds: min(0.2, seconds / 20), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        // Finish configuration before cancellation can see the generator.
        // Its only cross-task operation is cancelling pending image requests.
        return try await withTaskCancellationHandler(operation: {
            var key = QFPrint()
            key.duration = seconds
            for fraction in QFVideoFrames.samples {
                try Task.checkCancellation()
                let time = CMTime(seconds: seconds * fraction, preferredTimescale: 600)
                let frame = try await generator.image(at: time)
                try key.add(frame.image)
            }
            return key
        }, onCancel: { @Sendable [generator, asset] in
            generator.cancelAllCGImageGeneration()
            asset.cancelLoading()
        })
    }

    static func read(_ entry: QFDuplicates.Entry) async throws -> QFPrint {
        let url = entry.url
        var info = stat()
        guard lstat(url.path, &info) == 0, entry.stamp.matches(info) else { throw QError("File changed.") }
        var key = QFPrint()
        let ext = url.pathExtension.lowercased()
        if videos.contains(ext) {
            if QFVideoFrames.extensions.contains(ext) {
                do {
                    key = try await QFVideoFrames.within(.seconds(4)) { try await nativeVideo(url) }
                } catch {
                    try Task.checkCancellation()
                    let samples = try await QFVideoFrames.read(url, size: entry.stamp.size)
                    key.duration = samples.seconds
                    for frame in samples.frames {
                        try Task.checkCancellation()
                        try key.add(frame)
                    }
                }
            } else {
                key = try await nativeVideo(url)
            }
        } else {
            try autoreleasepool {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 128,
                    kCGImageSourceShouldCache: false
                ]
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                else { throw QError("Could not read this photo.") }
                try key.add(image)
            }
        }
        guard lstat(url.path, &info) == 0, entry.stamp.matches(info) else { throw QError("File changed.") }
        return key
    }
}
