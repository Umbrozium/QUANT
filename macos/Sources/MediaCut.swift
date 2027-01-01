import Foundation

/// A trim is a Library action. The existing engine owns seeking, encoding and
/// container selection. Milliseconds keep the editor and CLI on the same grid.
struct MediaCut {
    let source: URL
    let info: MediaInfo
    let duration: Int
    private let original: QFStamp
    private static let minimum = 500 // milliseconds

    static func supports(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext != "gif" && MediaFormats.videoInput.contains(ext)
    }
    var canCopy: Bool { ["mp4", "mov", "mkv", "webm"].contains(source.pathExtension.lowercased()) }

    init(_ url: URL) async throws {
        guard url.isFileURL, Self.supports(url) else { throw QError("Choose a local video.") }
        guard ["ffmpeg", "ffprobe", "quant-mac-engine"].allSatisfy({ Q.executable($0) != nil }) else {
            throw QError("Trimming needs FFmpeg and ffprobe. Check the tools in Settings.")
        }
        let stamp = try Self.stamp(url)
        let info = try await MediaInfo.probe(url)
        guard info.video != nil, let length = info.duration else {
            throw QError("Choose a video with a known duration.")
        }
        guard (0.5...86_400).contains(length) else {
            throw QError("Choose a video between half a second and 24 hours long.")
        }
        self.source = url
        self.original = stamp
        self.info = info
        self.duration = Int((length * 1000).rounded())
        try verify()
    }

    private static func stamp(_ file: URL) throws -> QFStamp {
        var item = stat()
        guard lstat(file.path, &item) == 0, QFStamp.isLocalFile(item) else {
            throw QError("Choose a video stored locally on this Mac.")
        }
        return QFStamp(item)
    }

    private func verify() throws {
        try Task.checkCancellation()
        guard try Self.stamp(source) == original else { throw QError("The video changed. Open it again in Library.") }
    }

    static func time(_ ms: Int, locale: Locale = .current) -> String {
        let hours = ms / 3_600_000
        let prefix = hours > 0 ? "\(hours):" : ""
        let separator = locale.decimalSeparator == "," ? "," : "."
        return prefix + String(format: "%02d:%02d", ms / 60_000 % 60, ms / 1000 % 60)
            + separator + String(format: "%03d", ms % 1000)
    }

    // Accept seconds, mm:ss or hh:mm:ss. Reject half-typed numbers and
    // silently rounded values outside the displayed precision.
    static func milliseconds(_ text: String) -> Int? {
        guard text.utf8.count <= 64 else { return nil }
        let fields = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ":")
        guard fields.count <= 3, let last = fields.last else { return nil }
        func digits(_ s: String) -> Int? {
            guard s.utf8.count <= 5, s.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(s)
        }
        let parts = last.replacingOccurrences(of: ",", with: ".").components(separatedBy: ".")
        guard parts.count <= 2, let seconds = digits(parts[0]), fields.count == 1 || seconds < 60 else { return nil }
        var ms = seconds * 1000
        if parts.count == 2 {
            guard parts[1].utf8.count <= 3, let n = digits(parts[1]) else { return nil }
            ms += n * [100, 10, 1][parts[1].utf8.count - 1]
        }
        if fields.count >= 2 {
            guard let m = digits(fields[fields.count - 2]), fields.count == 2 || m < 60 else { return nil }
            ms += m * 60_000
        }
        if fields.count == 3 {
            guard let h = digits(fields[0]) else { return nil }
            ms += h * 3_600_000
        }
        return ms <= 86_400_000 ? ms : nil
    }

    func range(from: String, to: String) -> Range<Int>? {
        guard let a = Self.milliseconds(from), let b = Self.milliseconds(to),
              b <= duration, b - a >= Self.minimum else { return nil }
        return a..<b
    }

    // Keep full precision at both ends. While the other field is being
    // typed, still let this control choose any independently valid time.
    func limits(last: Bool, opposite: String) -> ClosedRange<Int> {
        let other = Self.milliseconds(opposite)
        if last {
            let start = other.flatMap { $0 <= duration - Self.minimum ? $0 : nil } ?? 0
            return (start + Self.minimum)...duration
        }
        let end = other.flatMap { (Self.minimum...duration).contains($0) ? $0 : nil } ?? duration
        return 0...(end - Self.minimum)
    }

    // Require a picture somewhere in the selection, preserving leading
    // and trailing audio even when the picture occupies only part of it.
    func lastPicture(in interval: Range<Int>) -> Double? {
        info.lastSeekTime(from: Double(interval.lowerBound) / 1000, step: 0.001,
                          before: Double(interval.upperBound) / 1000)
    }

    func preview(_ interval: Range<Int>, last: Bool) -> MediaJob.Preview? {
        guard let final = lastPicture(in: interval) else { return nil }
        func option(_ time: Double) -> String {
            String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), time)
        }
        let start = interval.lowerBound
        var request = MediaJob.Preview(source: source, kind: "frame", option: option(last ? final : Double(start) / 1000))
        // Matroska can report a stream end one millisecond past the last
        // decodable frame. Retry only the final thumbnail, inside the selection.
        if last, start < duration, final == lastPicture(in: start..<duration),
           let previous = lastPicture(in: start..<Int((final * 1000).rounded())) {
            request.endFallback = option(previous)
        }
        return request
    }

    func export(_ interval: Range<Int>, copy: Bool, to output: URL) async throws -> URL {
        guard interval.lowerBound >= 0, interval.upperBound <= duration, interval.count >= Self.minimum, !copy || canCopy else {
            throw QError("Check the start and end times.")
        }
        guard lastPicture(in: interval) != nil else {
            throw QError("This part of the file has no video. Move the start or end time.")
        }
        try verify()
        let option = "\(copy ? "copy" : "mp4"):\(interval.lowerBound):\(interval.upperBound)"
        let files = try await MediaJob.engineExport("trim", source: source, option: option, output: output) { files in
            let result = try await MediaInfo.probe(files[0])
            guard result.video != nil, result.duration != nil else {
                throw QError("No video could be saved in this range. Try different start and end times.")
            }
            try verify()
        }
        return files[0]
    }
}
