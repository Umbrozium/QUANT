import Foundation
import CoreImage
import ImageIO

extension MacTool {
    /// Only file-based media jobs use the shared converter. Live sources
    /// and file tools in other categories have their own native panels.
    var isMediaExport: Bool { type == "file" && category == "media" }

    func frameTime(_ seconds: Double, locale: Locale? = nil) -> String {
        let ms = (increment * 1000).rounded()
        let format = ms.truncatingRemainder(dividingBy: 10) == 0 ? "%.2f" : "%.3f"
        // Localized printf adds thousands separators that the editor cannot parse.
        let text = String(format: format, locale: Locale(identifier: "en_US_POSIX"), seconds)
        return locale?.decimalSeparator == "," ? text.replacingOccurrences(of: ".", with: ",") : text
    }

    // The Rust CLI uses locale-independent decimal points even on a decimal-comma Mac.
    func mediaOption(_ value: String) -> String? {
        if id == "mega" {
            let pair = value.components(separatedBy: ":")
            return pair.count == 2 && MediaFormats.all.contains(pair[0]) &&
                ["normal", "small", "high"].contains(pair[1]) ? value : nil
        }
        if id == "voicesplit" && value == "stereo" { return value }
        guard number != nil else { return accepts(value) ? value : nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard accepts(text), let n = Double(text) else { return nil }
        if id == "frame" { return frameTime(n) }
        return Int(exactly: n).map(String.init)
    }
}

extension MediaInfo {
    // Sample the frame on screen at the selected instant. Its duration may be very
    // different from the average interval, especially in variable-rate recordings.
    func lastSeekTime(for tool: MacTool) -> Double? {
        guard let start = tool.range?.lowerBound,
              let last = lastSeekTime(from: start, step: tool.increment) else { return nil }
        return (tool.nearestStep(last) * 1000).rounded() / 1000
    }

    // Frame and Library share the picture boundary even when sound continues.
    func lastSeekTime(from start: Double, step: Double, before stop: Double = .infinity) -> Double? {
        guard let video, step > 0, stop > start else { return nil }
        let origin = Double(format?.start_time ?? "") ?? 0
        let first = Double(video.start_time ?? "") ?? origin
        guard first - origin < stop else { return nil }
        let end: Double?
        if let length = Double(video.duration ?? ""), length > 0 {
            end = length + first - origin
        } else if let tag = video.tags?["DURATION"] ?? video.tags?["duration"] {
            // Matroska stores the stream end timestamp here. The container itself
            // can be several seconds longer when the audio outlasts the picture.
            let parts = tag.split(separator: ":").compactMap { Double($0) }
            end = parts.count == 3 ? parts[0] * 3600 + parts[1] * 60 + parts[2] - origin : duration
        } else {
            end = duration
        }
        guard let end, end.isFinite, end > start else { return nil }
        let ticks = max(0, ceil((min(end, stop) - start) / step - 0.000001) - 1)
        return start + ticks * step
    }

    var summary: String {
        var parts = [String]()
        if let size = video?.dimensions { parts.append(size) }
        if video?.hdr == true { parts.append("HDR") }
        if let codec = audio?.codec_name, let count = audio?.channels {
            parts.append(String(localized: "\(codec.uppercased()) · \(count) ch"))
        }
        if let duration { parts.append(duration.formatted(.number.precision(.fractionLength(0...2))) + " s") }
        if let size = Int64(format?.size ?? "") {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.joined(separator: "  ·  ")
    }
}

// A failed local probe is different from an installation without optional
// FFprobe. Batches report individual failures and keep successful exports.
enum MediaInspection {
    case checking, unavailable, unreadable, ready(MediaInfo)

    static func read(_ source: URL) async -> Self {
        guard Q.executable("ffprobe") != nil else { return .unavailable }
        do { return .ready(try await MediaInfo.probe(source)) }
        catch { return .unreadable }
    }

    var info: MediaInfo? {
        if case .ready(let value) = self { return value }
        return nil
    }

    func permitsStart(fileCount: Int) -> Bool {
        guard fileCount == 1 else { return fileCount > 1 }
        switch self {
        case .unavailable, .ready: return true
        case .checking, .unreadable: return false
        }
    }

    // Informative only. Mixing to mono is already an explicit user choice.
    func downmixesSurround(for tool: MacTool, option: String) -> Bool {
        guard let channels = info?.audio?.channels, channels > 2 else { return false }
        switch tool.id {
        case "extract", "mega": return option == "mp3"
        case "mono", "voicesplit": return false
        default: return tool.group == "audio"
        }
    }

    // The encoder maps tracks by position. Its first audio stream may
    // be different from the one a player selects by default. Only the
    // first input of a batch is probed, so describe the policy for all.
    func trackNote(for tool: MacTool, option: String, batch: Bool) -> String? {
        let streams = info?.streams ?? []
        func multiple(_ kind: String) -> Bool {
            streams.lazy.filter { $0.codec_type == kind && $0.disposition?.attached_pic != 1 }.prefix(2).count > 1
        }
        if tool.group == "audio" {
            guard batch || multiple("audio") else { return nil }
            return String(localized: "Uses the first audio track, even if your player selects another one.")
        }
        if tool.id == "mega", !MediaFormats.video.contains(option) || option == "gif" { return nil }
        guard !["gif", "frame"].contains(tool.id) else { return nil }
        let extra = batch || multiple("video") || streams.contains { $0.codec_type == "subtitle" }
        if tool.id == "mute" {
            return extra ? String(localized: "Keeps only the first video track. Subtitles are left out.") : nil
        }
        guard extra || multiple("audio") else { return nil }
        return String(localized: "Exports the first video track and the first audio track, if present. Other tracks, including subtitles, are left out.")
    }

    func reducesHDR(for tool: MacTool, option: String) -> Bool {
        guard info?.video?.hdr == true, tool.group == "video", tool.id != "frame" else { return false }
        if tool.id == "mega" { return MediaFormats.video.contains(option) }
        return true
    }

    func warning(for tool: MacTool, option: String, valid: String) -> String? {
        guard let info else { return nil }
        if tool.group == "video", tool.id != "mega", info.video == nil {
            return String(localized: "Choose a file that contains a video track.")
        }
        if tool.id == "frame", let end = info.lastSeekTime(for: tool), let seconds = Double(valid), seconds > end {
            return String(localized: "Choose a time before the end of the video.")
        }
        if tool.group == "audio" && info.audio == nil { return String(localized: "This file has no audio track.") }
        if tool.id == "voicesplit" && valid == "stereo" && info.audio?.channels != 2 {
            return String(localized: "The dialogue filter needs a stereo track. Choose Spleeter for this file.")
        }
        if tool.id == "mono", option == "right", (info.audio?.channels ?? 0) < 2 {
            return String(localized: "This file has no right channel. Choose Mix.")
        }
        if tool.id == "mega", MediaFormats.audio.contains(option), info.audio == nil {
            return String(localized: "Choose a different output format. This file has no audio track.")
        }
        if tool.id == "mega", MediaFormats.subtitle.contains(option), !info.mayHaveTextSubtitles {
            return String(localized: "Choose a file with a text subtitle track or select a different output format.")
        }
        return nil
    }
}

// A later publication can fail or be cancelled after an earlier file was saved.
// Keep those paths available to the caller so the user can find the outputs.
struct MediaPartialExport: LocalizedError {
    let files: [URL]
    let total: Int
    let cause: Error
    let cancelled: Bool

    var errorDescription: String? {
        if cancelled {
            return String(localized: "Cancelled after saving \(files.count) of \(total) files. The remaining files were not saved.")
        }
        return String(localized: "Saved \(files.count) of \(total) files. The remaining files could not be saved. \(cause.localizedDescription)")
    }
}

struct MediaJob {
    let tool: MacTool
    let source: URL
    let value: String
    let output: URL
    var preserveHEVC = true
    // A frame tool job can instead cover fixed areas throughout the video.
    // Keep the frame timestamp for preview only.
    var cover: VideoCover? = nil

    private static let ffmpeg = ["-nostdin", "-hide_banner", "-loglevel", "error", "-n", "-protocol_whitelist", "file,pipe"]

    struct Preview: Equatable {
        let source: URL
        let kind: String
        let option: String
        var endFallback: String? = nil

        func image(png: Bool = false) async throws -> Data {
            let flag = png ? "--thumbnail-png" : "--thumbnail"
            func sample(_ time: String) async throws -> Data {
                let data = try await Q.bytes("quant-mac-engine", [flag, kind, source.path, time])
                try Task.checkCancellation()
                guard !data.isEmpty else { throw QError("FFmpeg produced an empty file.") }
                return data
            }
            do { return try await sample(option) }
            catch let error as QError {
                guard let endFallback else { throw error }
                try Task.checkCancellation()
                return try await sample(endFallback)
            }
        }

        private static let renderer = CIContext(options: [.cacheIntermediates: false])

        /// Apply the display transform only to the small, tagged preview.
        /// The export path keeps its own transfer function and pixel format.
        func displayImage(hdr: Bool) async throws -> CGImage? {
            let bytes = try await image(png: hdr)
            if hdr, let input = CIImage(data: bytes, options: [.toneMapHDRtoSDR: true]),
               let srgb = CGColorSpace(name: CGColorSpace.sRGB),
               let image = Self.renderer.createCGImage(input, from: input.extent, format: .RGBA8, colorSpace: srgb) {
                return image
            }
            guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
    }

    var preview: Preview? {
        guard !MediaFormats.audioInput.contains(source.pathExtension.lowercased()),
              !MediaFormats.subtitleInput.contains(source.pathExtension.lowercased()) else { return nil }
        // Unrelated sliders should not trigger another frame decode.
        if ["frame", "turn", "vcrop", "reframe"].contains(tool.id) {
            guard let option = tool.mediaOption(value) else { return nil }
            return Preview(source: source, kind: tool.id, option: option)
        }
        return Preview(source: source, kind: tool.id, option: "")
    }

    // Snapshot one batch before starting. A bad input must not suppress the remaining files,
    // but cancelling the batch must prevent any subsequent process from being started.
    @MainActor static func runBatch(_ commands: [MediaJob],
                                    onStart: (Int) -> Void,
                                    finished: (URL, Result<[URL], Error>) -> Void) async {
        for (index, command) in commands.enumerated() {
            if Task.isCancelled { break }
            onStart(index + 1)
            do {
                let files = try await command.export()
                finished(command.source, .success(files))
            } catch let partial as MediaPartialExport {
                finished(command.source, .failure(partial))
                if partial.cancelled || Task.isCancelled { break }
            } catch {
                if Task.isCancelled { break }
                finished(command.source, .failure(error))
            }
        }
    }

    func export() async throws -> [URL] {
        try Task.checkCancellation()
        guard source.isFileURL, (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw QError("Choose an existing local file.")
        }
        guard let option = tool.mediaOption(value) else { throw QError("Check the export settings.") }
        if let cover {
            guard tool.id == "frame" else { throw QError("Check the export settings.") }
            return try await Self.engineExport("cover-video", source: source, option: cover.option(), output: output)
        }
        if tool.id == "voicesplit", option == "stereo" { return try await stereoSplit() }
        guard Q.executable("quant-mac-engine") != nil else {
            throw QError("The QUANT media engine is missing. Check the tools in Settings or reinstall QUANT.")
        }
        if tool.id == "mute", ["mp4", "mov", "m4v", "mkv"].contains(source.pathExtension.lowercased()),
           let info = try? await MediaInfo.probe(source),
           info.video?.canCopyToSilentMP4(preserveHEVC: preserveHEVC) == true {
            try Task.checkCancellation()
            let args = Self.ffmpeg + ["-abort_on", "empty_output", "-i", source.path, "-map", "0:V:0",
                                      "-an", "-sn", "-dn", "-c:v", "copy", "-map_metadata", "-1",
                                      "-map_chapters", "-1", "-movflags", "+faststart"]
            do {
                return try await render(args, tracks: [("mute", "")], ext: "mp4")
            } catch is QError {
                // A compatible-looking stream may still have unusable timestamps.
                // Let the regular encoder try after the private staging area closes.
                try Task.checkCancellation()
            }
        }
        if tool.id == "mono", option == "right", let info = try? await MediaInfo.probe(source),
           (info.audio?.channels ?? 0) < 2 { throw QError("This file has no right channel. Choose Mix.") }
        try Task.checkCancellation()

        if tool.id == "voicesplit" {
            return try await split(three: option == "three", stage: stage(folder: "Audio"))
        }
        return try await runConverter {
            try await Self.engineExport(tool.id, source: source, option: option, output: output)
        }
    }

    // The helper may write reports and incomplete media. Library cuts and
    // catalog jobs both finish in private staging before a verified move.
    static func engineExport(_ id: String, source: URL, option: String, output: URL,
                             validate: ([URL]) async throws -> Void = { _ in }) async throws -> [URL] {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let stage = try QExportStage(in: output)
        let files = try await QEngine.export(id, source: source, option: option, in: stage.workspace)
        try await validate(files)
        // Keep the engine's choice of category, filename and extension.
        let category = files[0].deletingLastPathComponent().lastPathComponent
        let folder = output.appendingPathComponent(category, isDirectory: true)
        return try Self.publishNamed(files, filenames: files.map(\.lastPathComponent), directory: folder) {
            _ = try stage.publishInCategory($0, to: $1)
        }
    }

    func stage(folder: String) throws -> QExportStage {
        let directory = output.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try QExportStage(in: directory, allowAlias: false)
    }

    // Keep multi-track exports out of the selected directory until every
    // file has been produced, checked and is ready to publish.
    func split(three: Bool, stage: QExportStage) async throws -> [URL] {
        let files = try await runConverter {
            try await QEngine.export(tool.id, source: source, option: three ? "3" : "2", in: stage.workspace)
        }
        return try Self.publishSplit(files, three: three, stage: stage)
    }

    private static func nonempty(_ file: URL) -> Bool {
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
        return info.isRegularFile == true && (info.fileSize ?? 0) > 0
    }

    private func runConverter<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            let details = error.localizedDescription
            if tool.id == "mega", MediaFormats.subtitle.contains(String(value.prefix { $0 != ":" })),
               details.contains("needed track") || details.contains("no decoder found") {
                throw QError("Choose a file with a text subtitle track or select a different output format.")
            }
            if tool.id == "normalize", details.hasPrefix("Could not measure loudness.") || details == "The result is empty." {
                throw QError("Could not measure loudness. Choose a longer recording with audible sound.")
            }
            if tool.id == "tempo", details == "The result is empty." {
                throw QError("This clip is too short to change its tempo. Choose a longer recording.")
            }
            if details.localizedCaseInsensitiveContains("invalid data found when processing input") {
                throw QError("Could not read this file. It may be damaged or use an unsupported format.")
            }
            if details.localizedCaseInsensitiveContains("output file is empty") ||
                details.localizedCaseInsensitiveContains("empty output stream") {
                if tool.id == "voicesplit" { throw QError("This track contains no audio samples. Choose another recording.") }
                if tool.id == "silence" { throw QError("No audio remains. Try a lower setting or choose another recording.") }
                if tool.id == "frame" { throw QError("Choose an earlier time in the video.") }
            }
            throw error
        }
    }

    // Stage FFmpeg outputs in a private folder. Publish only finished files without replacing existing exports.
    private func render(_ args: [String], tracks: [(name: String, map: String)], ext: String) async throws -> [URL] {
        let stage = try stage(folder: MediaFormats.folder(for: ext))
        let scratch = stage.workspace
        var arguments = args
        let files = tracks.map { scratch.appendingPathComponent("\($0.name).\(ext)") }
        for (track, file) in zip(tracks, files) {
            if !track.map.isEmpty { arguments += ["-map", track.map, "-c:a", "flac"] }
            arguments.append(file.path)
        }
        _ = try await runConverter { try await Q.run("ffmpeg", arguments) }
        try Task.checkCancellation()
        guard files.allSatisfy(Self.nonempty) else {
            throw QError(tool.id == "frame" ? "Choose an earlier time in the video." : "FFmpeg produced an empty file.")
        }
        return try Self.publish(files, names: tracks.map(\.name), source: source, directory: stage.directory, ext: ext) {
            _ = try stage.publish($0, to: $1)
        }
    }

    // Keep previously published files even when a later move fails. Never remove a
    // file after publication because another process may already have modified it.
    static func publish(_ files: [URL], names: [String], source: URL, directory: URL, ext: String,
                        move: (URL, URL) throws -> Void) throws -> [URL] {
        var stem = source.deletingPathExtension().lastPathComponent
        while stem.utf8.count > 180 { stem.removeLast() }
        let filenames = names.map { "\(stem.isEmpty ? "QUANT" : stem) - \($0).\(ext)" }
        return try publishNamed(files, filenames: filenames, directory: directory, move: move)
    }

    private static func publishNamed(_ files: [URL], filenames: [String], directory: URL,
                                     move: (URL, URL) throws -> Void) throws -> [URL] {
        guard files.count == filenames.count else { throw QError("The export file list is incomplete.") }
        var published = [URL]()
        do {
            for (file, name) in zip(files, filenames) {
                let stem = (name as NSString).deletingPathExtension
                let ext = (name as NSString).pathExtension
                for suffix in 1...9999 {
                    try Task.checkCancellation()
                    let dest = directory.appendingPathComponent(suffix == 1 ? name : "\(stem) (\(suffix)).\(ext)")
                    do {
                        try move(file, dest)
                        published.append(dest)
                        break
                    } catch let error as CocoaError where error.code == .fileWriteFileExists && suffix < 9999 {
                        continue
                    }
                }
            }
        } catch {
            if !published.isEmpty {
                throw MediaPartialExport(files: published, total: files.count, cause: error,
                                         cancelled: error is CancellationError || Task.isCancelled)
            }
            throw error
        }
        return published
    }

    // A successful helper response must contain the expected regular files in its
    // private Audio subfolder. Reject duplicates, links and paths outside staging.
    static func publishSplit(_ files: [URL], three: Bool, stage: QExportStage) throws -> [URL] {
        let names = three ? ["Voice", "Music", "Effects"] : ["Voice", "Background"]
        let parent = stage.workspace.resolvingSymlinksInPath().appendingPathComponent("Audio", isDirectory: true).standardizedFileURL.path
        let paths = files.map { $0.resolvingSymlinksInPath().path }
        guard files.count == names.count, Set(paths).count == names.count,
              zip(files, names).allSatisfy({ file, name in
                  let values = try? file.resourceValues(forKeys: [.isSymbolicLinkKey])
                  return file.lastPathComponent.hasSuffix(" - \(name).flac") && values?.isSymbolicLink == false &&
                      file.deletingLastPathComponent().resolvingSymlinksInPath().path == parent && nonempty(file)
              }) else {
            throw QError("The voice split did not create all expected files.")
        }
        // Preserve the helper's naming policy, including its source-name limit.
        return try publishNamed(files, filenames: files.map(\.lastPathComponent), directory: stage.directory) {
            _ = try stage.publish($0, to: $1)
        }
    }

    private func stereoSplit() async throws -> [URL] {
        if let info = try? await MediaInfo.probe(source), info.audio?.channels != 2 {
            throw QError("The dialogue filter needs a stereo audio track. Use Spleeter for other channel layouts.")
        }
        // FFmpeg emits L, R and a detected dialogue channel. Subtract the estimate from both
        // original channels to retain the stereo residual, including sounds outside the center.
        // Flush the filter's 1,536-sample delay at 48 kHz, then remove its initial padding.
        // Without this, both tracks begin late and lose the final 32 ms of the original.
        // FLAC can emit a header packet even for zero samples. Require one PCM frame
        // after trimming the padding, so an empty split fails before either file is published.
        let filter = "[0:a:0]aresample=48000,apad=pad_len=1536,dialoguenhance=original=0:enhance=1:voice=2," +
            "atrim=start_sample=1536,asetpts=PTS-STARTPTS,asplit=3[v][r][check];" +
            "[v]pan=mono|c0=FC[dialogue];[r]pan=stereo|c0=FL-FC|c1=FR-FC[rest]"
        return try await render(Self.ffmpeg + ["-abort_on", "empty_output_stream"] + MediaFormats.input(source) +
                                ["-filter_complex", filter, "-map", "[check]", "-frames:a", "1", "-f", "null", "-"],
                                tracks: [("Dialogue", "[dialogue]"), ("Background", "[rest]")], ext: "flac")
    }
}

extension MediaJob {
    // The stereo dialogue filter is native. Other exports use the packaged engine.
    static func needsEngine(for id: String, option: String) -> Bool {
        id != "voicesplit" || option != "stereo"
    }
}
