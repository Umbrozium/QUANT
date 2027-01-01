import Darwin
import AVFoundation
import Foundation

/// The URL and the output settings are derived from the same catalog entry.
/// Never forward arbitrary pasteboard text, tracking parameters or filenames to yt-dlp.
struct OnlineTool {
    enum FormatMode {
        case preferred, combined, checked
    }

    enum Site: String {
        case yt, tiktok, twitch, kick, instagram, streamable, dailymotion, twitter

        var name: String {
            switch self {
            case .yt: "YouTube"
            case .tiktok: "TikTok"
            case .twitch: "Twitch"
            case .kick: "Kick"
            case .instagram: "Instagram"
            case .streamable: "Streamable"
            case .dailymotion: "Dailymotion"
            case .twitter: String(localized: "X or Twitter")
            }
        }

        var placeholder: String {
            switch self {
            case .yt: "https://www.youtube.com/watch?v=…"
            case .tiktok: "https://www.tiktok.com/@…/video/…"
            case .twitch: "https://www.twitch.tv/videos/…"
            case .kick: "https://kick.com/…/videos/…"
            case .instagram: "https://www.instagram.com/reel/…"
            case .streamable: "https://streamable.com/…"
            case .dailymotion: "https://www.dailymotion.com/video/…"
            case .twitter: "https://x.com/…/status/…"
            }
        }

        var hint: String {
            switch self {
            case .yt: String(localized: "Use a video or Shorts link. Playlist and start time settings are ignored.")
            case .tiktok: String(localized: "Use a video link or a short link from Share.")
            case .twitch, .kick: String(localized: "Use a clip or a past broadcast. Live streams are excluded.")
            case .instagram: String(localized: "Use a Reel or a video post. Only the first video is saved.")
            case .streamable: String(localized: "Use a link to a single Streamable clip.")
            case .dailymotion: String(localized: "Use a video link from Dailymotion or dai.ly.")
            case .twitter: String(localized: "Use a post link to save the first video, or link directly to a video.")
            }
        }

        // Restrict extraction to this service, including redirects from short links.
        var extractors: String {
            switch self {
            case .yt: "youtube"
            case .tiktok: "tiktok,vm.tiktok"
            case .twitch: "twitch:clips,twitch:vod"
            case .kick: "kick:clip,kick:vod"
            case .instagram: "instagram"
            case .streamable: "streamable"
            case .dailymotion: "dailymotion"
            case .twitter: "twitter"
            }
        }
    }

    let id: String
    let site: Site
    let audio: Bool
    let choices: [String]
    let defaultChoice: String
    private let labels: [String: String]

    init?(_ id: String) {
        guard let tool = ToolCatalog.tool(id) else { return nil }
        self.init(tool)
    }

    init?(_ tool: MacTool) {
        let id = tool.id
        guard tool.type == "url", id.hasSuffix("audio") || id.hasSuffix("video"),
              let service = Site(rawValue: String(id.dropLast(5))) else { return nil }
        self.id = id
        site = service
        audio = id.hasSuffix("audio")
        choices = tool.keys
        labels = tool.options ?? [:]
        defaultChoice = tool.opt ?? ""
        // Only reviewed option kinds can reach a format selector.
        if !audio && site == .tiktok {
            guard Set(choices) == ["auto", "clean"] else { return nil }
        } else if !audio && site == .instagram {
            guard choices.isEmpty, defaultChoice.isEmpty else { return nil }
        } else {
            guard !choices.isEmpty, choices.allSatisfy({ key in
                guard let n = Int(key), String(n) == key else { return false }
                return audio ? (32...320).contains(n) : (1...4320).contains(n)
            }) else { return nil }
        }
    }

    var fileExtension: String { audio ? "mp3" : "mp4" }
    func label(_ choice: String) -> String { labels[choice].map(QLanguage.catalog) ?? choice }

    struct Plan: Decodable {
        let url: String
        let preferred, combined, checked: [String]
    }

    /// The same parser and format selectors used on Windows and Linux.
    /// No network request is made. Only the canonical URL reaches yt-dlp.
    func plan(for text: String, choice: String) async throws -> Plan {
        guard choices.isEmpty ? choice.isEmpty : choices.contains(choice) else {
            throw QError("Choose a supported quality.")
        }
        let invalid = QError("Enter a link to a single public video on \(site.name).")
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, input.utf8.count <= 8192 else { throw invalid }
        let reply = try await Q.run("quant-mac-engine", ["--download-plan", id, choice], input: Data(input.utf8))
        guard let plan = try JSONDecoder().decode(Plan?.self, from: Data(reply.utf8)) else { throw invalid }
        return plan
    }

    func arguments(for plan: Plan, ffmpeg: URL, node: URL?, mode: FormatMode = .preferred) -> [String] {
        var arguments = [
            "--ignore-config", "--no-plugin-dirs", "--no-remote-components", "--no-cache-dir",
            "--no-cookies", "--no-cookies-from-browser", "--no-mark-watched",
            "--use-extractors", site.extractors, "--no-playlist", "--playlist-items", "1",
            "--match-filters", "!is_live", "--no-overwrites", "--socket-timeout", "20",
            "--retries", "2", "--fragment-retries", "2", "--extractor-retries", "1",
            "--abort-on-unavailable-fragments", "--color", "never",
            "--no-simulate", "--no-quiet", "--print", "before_dl:TRANSFER:%(duration)s",
            "--print", #"before_dl:FORMATS:{"ids":%(formats.:2.format_id)j,"selected":%(format_id)j}"#,
            "--print", "after_move:TITLE:%(title)j",
            "--progress", "--newline", "--progress-delta", "0.5",
            "--progress-template", OnlineTransferProgress.template,
            "--progress-template", "postprocess:PROCESSING",
            "--ffmpeg-location", ffmpeg.path, "--no-js-runtimes", "-o", "media.%(ext)s"
        ]
        if let node { arguments += ["--js-runtimes", "node:\(node.path)"] }
        switch mode {
        case .preferred: arguments += plan.preferred
        case .combined: arguments += plan.combined
        case .checked: arguments += plan.checked
        }
        return arguments + ["--", plan.url]
    }
}

/// A split download reports separate video and audio totals. A stream without
/// Content-Length can report a misleading zero percent until the final packet.
struct OnlineTransferProgress {
    static let template = "download:QUANT:%(progress.status)s|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s|%(progress.speed)s|%(info.vcodec)s|%(info.acodec)s"
    let label: String
    let percent: Double?

    init?(_ line: String) {
        guard line.hasPrefix("QUANT:") else { return nil }
        let fields = line.dropFirst(6).split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count == 7, fields[0] == "downloading" || fields[0] == "finished" else { return nil }
        let amount = max(0, Int64(fields[1]) ?? 0)
        let total = Double(fields[2]) ?? Double(fields[3]) ?? 0
        if fields[0] == "finished" { percent = 100 }
        else if total.isFinite && total > 0 { percent = min(99, 100 * Double(amount) / total) }
        else { percent = nil }
        var text = fields[5] == "none" ? String(localized: "Downloading audio") : fields[6] == "none" ? String(localized: "Downloading video") : String(localized: "Downloading")
        if amount > 0 {
            text += " · " + ByteCountFormatter.string(fromByteCount: amount, countStyle: .file)
        }
        if let speed = Double(fields[4]), speed >= 1, speed < Double(Int64.max) {
            text += " · " + ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s"
        }
        label = text
    }
}

/// Keep jobs alive here until cleanup finishes, even after SwiftUI releases their views.
@MainActor
enum OnlineJobs {
    private struct Entry {
        let task: Task<Void, Never>
        var stage: QExportStage?
    }
    private static var jobs = [UUID: Entry]()
    private static var quitting = false

    static func start(_ operation: @escaping @MainActor (UUID) async -> Void) -> Task<Void, Never>? {
        guard !quitting else { return nil }
        let id = UUID()
        let task = Task {
            defer { jobs.removeValue(forKey: id) }
            await operation(id)
        }
        jobs[id] = Entry(task: task)
        return task
    }

    static func track(_ stage: QExportStage, id: UUID) {
        jobs[id]?.stage = stage
    }

    static func prepareForQuit() async {
        quitting = true
        for job in jobs.values { job.task.cancel() }
        // The process escalates after 500 ms. Allow normal cleanup first, then make
        // a bounded best effort if a file handle is still waiting for EOF.
        let clock = ContinuousClock()
        let start = clock.now
        var cleaning = false
        while !jobs.isEmpty && clock.now < start + .seconds(2) {
            if !cleaning && clock.now >= start + .seconds(1) {
                cleaning = true
                let pending = jobs.values.compactMap(\.stage)
                DispatchQueue.global(qos: .userInitiated).async { pending.forEach { $0.discard() } }
            }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { break }
        }
    }
}

struct OnlineDownload {
    let tool: OnlineTool
    let choice: String
    let report: @MainActor @Sendable (String, Double?) -> Void

    private struct Retry: Error {
        let message: QError
        let skip: String?
    }

    func save(_ jobID: UUID, plan: OnlineTool.Plan) async throws -> URL {
        try Task.checkCancellation()
        guard let downloader = Q.executable("yt-dlp"), let ffmpeg = Q.executable("ffmpeg"),
              Q.executable("ffprobe") != nil else {
            throw QError("This tool needs yt-dlp, FFmpeg and ffprobe. Check the tools in Settings.")
        }
        let node = Q.executable("node")
        let args = tool.arguments(for: plan, ffmpeg: ffmpeg, node: node)
        // Audio has no useful combined-video first fallback. For video, try
        // a single combined stream before checking individual formats.
        let modes: [OnlineTool.FormatMode] = tool.audio ? [.checked] : [.combined, .checked]
        let fallbacks = modes.map { tool.arguments(for: plan, ffmpeg: ffmpeg, node: node, mode: $0) }
        return try await receive(jobID, from: downloader, arguments: args, in: Q.outputDirectory,
                                 fallbacks: fallbacks)
    }

    func receive(_ jobID: UUID, from downloader: URL, arguments args: [String], in folder: URL,
                 fallbacks: [[String]] = []) async throws -> URL {
        let attempts = [args] + fallbacks.prefix(2)
        var exclusions = ""
        for (index, arguments) in attempts.enumerated() {
            try Task.checkCancellation()
            var command = arguments
            // The final selector handles both split and combined streams.
            // Keep the Rust quality limits and skip known broken renditions.
            if !exclusions.isEmpty, var checked = attempts.last,
               let flag = checked.firstIndex(of: "-f"), flag + 1 < checked.count {
                checked[flag + 1] = "(\(checked[flag + 1]))" + exclusions
                command = checked
            }
            do {
                return try await receiveOnce(jobID, from: downloader, arguments: command, in: folder)
            } catch let failure as Retry {
                guard index + 1 < attempts.count else { throw failure.message }
                if let id = failure.skip { exclusions += "[format_id!=\(id)]" }
                try Task.checkCancellation()
                await report(String(localized: "Trying another available format…"), nil)
            }
        }
        throw QError("Couldn’t download the video.")
    }

    private func receiveOnce(_ jobID: UUID, from downloader: URL, arguments args: [String], in folder: URL) async throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let working = try QExportStage(in: folder)
        defer { working.discard() }
        await OnlineJobs.track(working, id: jobID)
        try Task.checkCancellation()
        // The system can recycle a replacement directory name after
        // cleanup. Give every downloader attempt a fresh working path.
        let stage = working.workspace.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try QOwnerAccess.makeDirectory(at: stage)

        let transfer: Transfer
        do {
            transfer = try await fetch(downloader, args, in: stage)
        } catch let failure as Retry {
            // A retry must never reuse partial files or accumulate failed stages.
            working.discard()
            guard !working.isOriginal else { throw QError("Could not remove the temporary download folder.") }
            throw failure
        }
        try Task.checkCancellation()
        await report("Checking the downloaded file…", nil)
        var file = stage.appendingPathComponent("media.\(tool.fileExtension)")
        guard working.isOriginal,
              let attributes = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink != true, (attributes.fileSize ?? 0) > 0 else {
            throw QError("No media was saved. Check that the link is public and the broadcast has ended.")
        }
        let probe = try await verify(file)
        if transfer.unknownLength {
            let incomplete = QError("The transfer ended before the file was complete. Check your connection and try again.")
            // An extractor can turn a partial source into a valid, shorter MP3.
            // Allow rounding and codec delay in the advertised duration.
            if let expected = transfer.expectedDuration, expected.isFinite,
               let actual = Double(probe.format.duration ?? ""), actual + max(2, expected * 0.02) < expected {
                throw incomplete
            }
            // A fast-start MP4 can retain a complete index even after an early EOF.
            // Check for a readable tail before encoding or publishing the download.
            do {
                _ = try await Q.run("ffmpeg", [
                    "-nostdin", "-v", "error", "-xerror", "-abort_on", "empty_output",
                    "-sseof", "-1", "-protocol_whitelist", "file,pipe", "-i", file.path,
                    "-map", tool.audio ? "0:a:0" : "0:V:0", "-c", "copy", "-copyinkf", "-f", "null", "-"
                ])
            } catch {
                try Task.checkCancellation()
                throw incomplete
            }
        }
        if tool.audio, let rate = Int(choice), let track = probe.audio, !track.withinBitrateLimit(rate) {
            // yt-dlp copies existing MP3s. Avoid another lossy encode unless they exceed the cap.
            await report("Encoding MP3 at \(rate) kb/s…", nil)
            let encoded = stage.appendingPathComponent("encoded.mp3")
            _ = try await Q.run("ffmpeg", [
                "-nostdin", "-hide_banner", "-v", "error", "-n", "-protocol_whitelist", "file,pipe",
                "-i", file.path, "-map", "0:a:0", "-vn", "-c:a", "libmp3lame", "-b:a", "\(rate)k", encoded.path
            ])
            guard try await verify(encoded).audio?.withinBitrateLimit(rate) == true else {
                throw QError("Could not encode the selected MP3 bitrate.")
            }
            file = encoded
        } else if !tool.audio {
            file = try await prepareVideo(file, probe: probe)
        }
        try Task.checkCancellation()
        // Only a verified file leaves the private working folder. Q sanitizes the display title.
        let output = try Q.uniqueOutput(transfer.title ?? tool.site.name, ext: tool.fileExtension, in: folder)
        var info = stat()
        guard working.isOriginal, lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1 else { throw QError("The temporary media file changed unexpectedly.") }
        try Q.markWebDownload(file)
        try Task.checkCancellation()
        return try working.publish(file, to: output)
    }

    private func prepareVideo(_ file: URL, probe: Probe) async throws -> URL {
        let limit = Int(choice).flatMap { probe.videoHeight > $0 ? $0 : nil }
        // Remuxing WebM into an MP4 container does not guarantee QuickTime playback.
        // Leave playable files alone unless they exceed the selected display height.
        if limit == nil, (try? await AVURLAsset(url: file).load(.isPlayable)) == true { return file }
        try Task.checkCancellation()
        await report(limit.map { "Resizing to \($0)p…" } ?? "Converting for Mac playback…", nil)
        let output = file.deletingLastPathComponent().appendingPathComponent("converted.mp4")
        var arguments = [
            "-nostdin", "-hide_banner", "-v", "error", "-n", "-protocol_whitelist", "file,pipe",
            "-i", file.path, "-map", "0:V:0", "-map", "0:a:0?", "-vf",
            limit.map { "scale=-2:\($0)" } ?? "pad=ceil(iw/2)*2:ceil(ih/2)*2",
            "-c:v", "libx264", "-preset", "veryfast", "-threads", "2", "-crf", "19", "-pix_fmt", "yuv420p"
        ]
        arguments += probe.audio?.codec_name == "aac" ? ["-c:a", "copy"] : ["-c:a", "aac", "-b:a", "192k"]
        _ = try await Q.run("ffmpeg", arguments + ["-movflags", "+faststart", output.path])
        let result = try await verify(output)
        guard result.videoHeight <= (limit ?? Int.max), probe.audio == nil || result.audio != nil,
              (try? await AVURLAsset(url: output).load(.isPlayable)) == true else {
            throw QError("Could not prepare a playable MP4 at the requested resolution.")
        }
        return output
    }

    private struct Probe: Decodable {
        struct Format: Decodable {
            let format_name: String
            let duration: String?
        }
        struct Track: Decodable {
            struct Transform: Decodable { let rotation: Int? }
            struct Flags: Decodable { let attached_pic: Int? }
            let codec_type: String
            let codec_name: String?
            let width, height: Int?
            let bit_rate: String?
            let side_data_list: [Transform]?
            let disposition: Flags?

            func withinBitrateLimit(_ kbps: Int) -> Bool {
                guard let bps = Double(bit_rate ?? ""), bps > 0 else { return false }
                return (bps / 1_000).rounded() <= Double(kbps)
            }
        }
        let streams: [Track]
        let format: Format
        var audio: Track? { streams.first { $0.codec_type == "audio" } }
        var videoHeight: Int {
            guard let video = streams.first(where: { $0.codec_type == "video" && $0.disposition?.attached_pic != 1 })
                else { return 0 }
            let angle = video.side_data_list?.compactMap(\.rotation).first ?? 0
            return (abs(angle % 180) == 90 ? video.width : video.height) ?? 0
        }
    }

    private func verify(_ file: URL) async throws -> Probe {
        let result = try await Q.run("ffprobe", [
            "-v", "error", "-protocol_whitelist", "file,pipe",
            "-show_entries", "stream=codec_type,codec_name,width,height,bit_rate:stream_side_data=rotation:stream_disposition=attached_pic:format=format_name,duration",
            "-of", "json", "-i", file.path
        ])
        let probe = try JSONDecoder().decode(Probe.self, from: Data(result.utf8))
        guard tool.audio ? probe.audio != nil : probe.videoHeight > 0 else {
            throw QError(tool.audio ? "The post has no audio track." : "The post has no video track.")
        }
        guard probe.format.format_name.split(separator: ",").contains(Substring(tool.fileExtension)),
              !tool.audio || probe.audio?.codec_name == "mp3" else {
            throw QError("The service returned a file that isn’t a valid \(tool.fileExtension.uppercased()).")
        }
        return probe
    }

    private struct Transfer {
        var title: String?
        var expectedDuration: Double?
        var unknownLength = false
        var selection: Selection?
    }

    private struct Selection: Decodable {
        let ids: [String]
        let selected: String

        // Never interpolate a merged stream ("137+140") or a selector
        // expression into -f. Unknown IDs keep the usual recovery order.
        var simpleID: String? {
            guard ids.count == 2, (1...64).contains(selected.utf8.count),
                  selected.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
            else { return nil }
            return selected
        }
    }

    // FileHandle.bytes can serialize blocking reads across unrelated pipes.
    // Give each process its own reader so a stalled transfer cannot delay another.
    private static func lines(_ handle: FileHandle) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(256)) { continuation in
            DispatchQueue.global(qos: .utility).async {
                defer { try? handle.close() }
                var buffer = [UInt8](repeating: 0, count: 8192)
                var line: [UInt8] = []
                func emit() {
                    if !line.isEmpty { continuation.yield(String(decoding: line, as: UTF8.self)) }
                    line.removeAll(keepingCapacity: true)
                }
                while true {
                    let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
                    if count == 0 { emit(); continuation.finish(); return }
                    if count < 0 {
                        if errno == EINTR { continue }
                        continuation.finish(throwing: QError("Could not read the download status."))
                        return
                    }
                    for byte in buffer.prefix(count) {
                        if byte == 10 || byte == 13 { emit() }
                        else if line.count < 8192 { line.append(byte) }
                    }
                }
            }
        }
    }

    private func fetch(_ executable: URL, _ args: [String], in stage: URL) async throws -> Transfer {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.currentDirectoryURL = stage
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        process.environment = [
            "PATH": ([executable.deletingLastPathComponent().path] + Q.folders).joined(separator: ":"),
            "HOME": stage.path, "LANG": "en_US.UTF-8", "TMPDIR": stage.path + "/"
        ]
        try Task.checkCancellation()
        // Register before launch so a fast exit cannot be missed while the final
        // progress messages are being drained on a different executor.
        let finished = DispatchGroup()
        finished.enter()
        process.terminationHandler = { _ in finished.leave() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            finished.leave()
            throw error
        }
        let child = QLaunchedProcess(process)
        @Sendable func stop() {
            finished.enter()
            child.signal(SIGTERM)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.5) {
                child.signal(SIGKILL)
                finished.leave()
            }
        }
        return try await withTaskCancellationHandler {
            var transfer = Transfer()
            var diagnostic = ""
            var terminalDiagnostic: String?
            var readError: Error?
            do {
                for try await line in Self.lines(pipe.fileHandleForReading) {
                    try Task.checkCancellation()
                    if let progress = OnlineTransferProgress(line) {
                        if progress.percent == nil { transfer.unknownLength = true }
                        await report(progress.label, progress.percent)
                    } else if line.hasPrefix("FORMATS:") {
                        transfer.selection = try? JSONDecoder().decode(Selection.self, from: Data(line.dropFirst(8).utf8))
                    } else if line.hasPrefix("TRANSFER:") {
                        transfer.expectedDuration = Double(line.dropFirst("TRANSFER:".count))
                        await report(String(localized: "Connecting to the media server…"), nil)
                    } else if line == "PROCESSING" {
                        await report(String(localized: "Preparing \(tool.fileExtension.uppercased())…"), nil)
                    } else if line.hasPrefix("TITLE:") {
                        transfer.title = try? JSONDecoder().decode(String.self, from: Data(line.dropFirst(6).utf8))
                    } else if (line.hasPrefix("WARNING:") || line.hasPrefix("[download]")) && line.contains("Retrying") {
                        await report(String(localized: "Connection interrupted. Retrying…"), nil)
                    } else if line.hasPrefix("ERROR") || line.contains("error:") {
                        diagnostic = String(line.prefix(2000)).lowercased()
                        if terminalDiagnostic == nil && Self.isTerminal(diagnostic) { terminalDiagnostic = diagnostic }
                    }
                }
            } catch {
                if !Task.isCancelled { stop() }
                readError = error
            }
            await withCheckedContinuation { continuation in
                finished.notify(queue: .global(qos: .utility)) { continuation.resume() }
            }
            try Task.checkCancellation()
            if let readError { throw readError }
            guard process.terminationStatus == 0 else {
                let detail = terminalDiagnostic ?? diagnostic
                let error = message(for: detail)
                guard process.terminationReason == .exit, terminalDiagnostic == nil else { throw error }
                if detail.contains("fragment") && (detail.contains("not found") || detail.contains("unavailable")) {
                    // The segment retries are exhausted. Don't repeat a lone playlist.
                    if let selection = transfer.selection, selection.ids == [selection.selected] { throw error }
                    throw Retry(message: error, skip: transfer.selection?.simpleID)
                }
                if detail.contains("unable to download video data")
                    && (detail.contains("http error 404") || detail.contains("http error 410")) {
                    throw Retry(message: error, skip: nil)
                }
                throw error
            }
            return transfer
        } onCancel: {
            stop()
        }
    }

    // Retry only failed media renditions. Access restrictions, rate limits,
    // invalid choices and local failures must never trigger another request.
    private static func isTerminal(_ detail: String) -> Bool {
        ["sign in", "login", "log in", "private video", "cookies", "drm", "http error 401",
         "http error 403", "429", "too many requests", "no space", "permission denied",
         "access is denied", "access denied", "copyright", "removed", "unsupported url",
         "unavailable in your country", "not available in your country", "video unavailable",
         "requested format", "no such option", "unrecognized option"].contains(where: detail.contains)
    }

    // Extractor diagnostics can contain signed media URLs or instructions to import cookies.
    // Report useful causes without exposing those details or asking for credentials.
    private func message(for detail: String) -> QError {
        if ["sign in", "login", "log in", "private video", "cookies", "drm"].contains(where: detail.contains) {
            return QError("This video requires access or is protected. Choose a public video that plays without signing in.")
        }
        if detail.contains("requested format") {
            if choice == "clean" {
                return QError("No unmarked version was available. Try Best available.")
            }
            return QError("The requested format isn’t available for this video. Try another quality or link.")
        }
        if detail.contains("429") || detail.contains("too many requests") {
            return QError("The service is limiting requests. Try again later.")
        }
        if detail.contains("no space left") { return QError("Free some space on the output disk and try again.") }
        if detail.contains("timed out") || detail.contains("network") {
            return QError("Couldn’t reach \(tool.site.name). Check your connection and try again.")
        }
        if detail.contains("no such option") || detail.contains("unrecognized option") {
            return QError("This version of yt-dlp is incompatible. Check the tools in Settings.")
        }
        return QError("Couldn’t download the video. Check that it plays publicly on \(tool.site.name) and try again.")
    }
}
