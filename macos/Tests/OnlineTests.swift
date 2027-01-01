import Darwin
import AVFoundation
import Foundation

/// Offline only. Packaged builds exercise yt-dlp from local manifests and synthetic media.
@main
enum OnlineTests {
    struct Entry: Decodable {
        let type, id: String
        let options: [String: String]?
        let opt, action: String?
    }

    private struct Links: Decodable {
        struct Link: Decodable { let platform, input, expected: String }
        let valid: [Link]
        let invalid: [String]
    }

    private static let fixtures = try! JSONDecoder().decode(Links.self,
        from: Data(contentsOf: URL(fileURLWithPath: "tests/public_links.json")))
    private static let links = fixtures.valid
    private static let rejected = fixtures.invalid + ["youtu.be/abcdefghijk?x=" + String(repeating: "a", count: 8192)]

    @MainActor private final class RetryObserver {
        var task: Task<URL, Error>?
    }

    @MainActor
    private static func checkFallbacks() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("retry-fixture-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let downloads = root.appendingPathComponent("downloads", isDirectory: true)
        try fm.createDirectory(at: downloads, withIntermediateDirectories: false)
        let log = root.appendingPathComponent("attempts")
        let script = #"""
        printf '%s|%s\n' "${PWD##*/}" "$2" >> "$1"
        echo partial > media.mp4.part
        case "$2" in
          single) echo 'FORMATS:{"ids":["hls"],"selected":"hls"}'; echo 'ERROR: fragment 2 not found, unable to continue' >&2 ;;
          multiple) echo 'FORMATS:{"ids":["hls","360"],"selected":"hls-5"}'; echo 'ERROR: fragment 2 not found, unable to continue' >&2 ;;
          unsafe) echo 'FORMATS:{"ids":["a","b"],"selected":"a]/b"}'; echo 'ERROR: fragment 2 not found, unable to continue' >&2 ;;
          pair) echo 'FORMATS:{"ids":["hls","360"],"selected":"137+201"}'; echo 'ERROR: fragment 2 not found, unable to continue' >&2 ;;
          inspect) printf '%s\n' "$4" >> "$1"; echo 'ERROR: unable to download video data: HTTP Error 404' >&2 ;;
          again) printf '%s\n' "$4" >> "$1"
                 echo 'FORMATS:{"ids":["low","mid"],"selected":"mid"}'
                 echo 'ERROR: fragment 2 not found, unable to continue' >&2 ;;
          unknown) echo 'FORMATS:NA'; echo 'ERROR: fragment 2 not found, unable to continue' >&2 ;;
          blocked) echo 'ERROR: unable to download video data: HTTP Error 404' >&2
                   echo 'ERROR: HTTP Error 429' >&2 ;;
          restricted) echo 'ERROR: Sign in, cookies=SECRET' >&2 ;;
          format) echo 'ERROR: Requested format is not available' >&2 ;;
          space) echo 'ERROR: No space left on device' >&2 ;;
          network) echo 'ERROR: network timed out' >&2 ;;
          *) echo 'ERROR: unable to download video data: HTTP Error 404' >&2 ;;
        esac
        exit 1
        """#
        func args(_ mode: String) -> [String] { ["-c", script, "fixture", log.path, mode] }
        func attempts() throws -> [String] {
            try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
        }
        func checkClean() throws {
            guard try fm.contentsOfDirectory(atPath: downloads.path).isEmpty else {
                throw QError("A failed retry left temporary files")
            }
        }
        let request = OnlineDownload(tool: OnlineTool("ytvideo")!, choice: "720") { _, _ in }
        let shell = URL(fileURLWithPath: "/bin/sh")
        try Data().write(to: log)
        do {
            _ = try await request.receive(UUID(), from: shell, arguments: args("preferred"), in: downloads,
                                          fallbacks: [args("combined"), args("checked"), args("extra")])
            throw QError("A failed transfer was published")
        } catch {
            guard error.localizedDescription.contains("Couldn’t download") else { throw error }
        }
        let lines = try attempts()
        let stages = lines.map { $0.components(separatedBy: "|").first ?? "" }
        let modes = lines.map { $0.components(separatedBy: "|").last ?? "" }
        guard Set(stages).count == 3, modes == ["preferred", "combined", "checked"] else {
            throw QError("Retries did not use three separate bounded stages")
        }
        try checkClean()
        // Skip exactly one known broken rendition. Do not copy composite
        // or untrusted IDs into yt-dlp's format expression.
        let selector = "bv[height<=720]+ba/b"
        for rendition in ["multiple", "unknown", "unsafe", "pair"] {
            try Data().write(to: log)
            do {
                _ = try await request.receive(UUID(), from: shell, arguments: args(rendition), in: downloads,
                                              fallbacks: [args("inspect") + ["-f", selector]])
                throw QError("A failed transfer was published")
            } catch {
                guard error.localizedDescription.contains("Couldn’t download") else { throw error }
            }
            let expected = rendition == "multiple" ? "(\(selector))[format_id!=hls-5]" : selector
            let commands = try attempts()
            guard commands.count == 3, commands.last == expected else {
                throw QError("Unexpected alternative format selection")
            }
            try checkClean()
        }
        try Data().write(to: log)
        do {
            _ = try await request.receive(UUID(), from: shell, arguments: args("multiple"), in: downloads,
                                          fallbacks: [args("combined"), args("again") + ["-f", selector]])
            throw QError("A failed transfer was published")
        } catch {
            guard error.localizedDescription.contains("Couldn’t download") else { throw error }
        }
        let retried = try attempts()
        let first = "(\(selector))[format_id!=hls-5]"
        guard retried.count == 5, retried[2] == first, retried[4] == first + "[format_id!=mid]" else {
            throw QError("The recovery selector chose a broken rendition again")
        }
        try checkClean()
        for (mode, expected) in [("single", "Couldn’t download"), ("blocked", "limiting requests"), ("restricted", "protected"),
                                 ("format", "requested format"), ("space", "Free some space"),
                                 ("network", "Couldn’t reach")] {
            try Data().write(to: log)
            do {
                _ = try await request.receive(UUID(), from: shell, arguments: args(mode), in: downloads,
                                              fallbacks: [args("combined"), args("checked")])
                throw QError("A failed transfer was published")
            } catch {
                guard error.localizedDescription.contains(expected), !error.localizedDescription.contains("SECRET") else {
                    throw error
                }
            }
            guard try attempts().count == 1 else { throw QError("A terminal error triggered a retry") }
            try checkClean()
        }

        try Data().write(to: log)
        let observer = RetryObserver()
        let cancelled = OnlineDownload(tool: OnlineTool("ytvideo")!, choice: "720") { status, _ in
            if status.hasPrefix("Trying another") { observer.task?.cancel() }
        }
        observer.task = Task {
            try await cancelled.receive(UUID(), from: shell, arguments: args("preferred"), in: downloads,
                                        fallbacks: [args("combined")])
        }
        do {
            _ = try await observer.task!.value
            throw QError("A cancelled retry completed")
        } catch is CancellationError {
            guard try attempts().count == 1 else { throw QError("Cancellation launched another attempt") }
        }
        observer.task = nil
        try checkClean()
        print("Verified bounded retries, isolated stages, terminal errors and cancellation.")
    }

    @MainActor
    private static func checkIndependentProgress(_ folder: URL) async throws {
        let marker = folder.appendingPathComponent("finish")
        var started = false
        let slow = OnlineDownload(tool: OnlineTool("ytvideo")!, choice: "720") { status, percent in
            if status.hasPrefix("Downloading video ·") && percent == nil { started = true }
        }
        let shell = URL(fileURLWithPath: "/bin/sh")
        let script = """
        echo 'QUANT:downloading|512|NA|NA|1000|h264|none'
        i=0
        while [ ! -f "$1" ] && [ "$i" -lt 200 ]; do /bin/sleep 0.05; i=$((i+1)); done
        """
        let stalled = Task {
            try? await slow.receive(UUID(), from: shell, arguments: ["-c", script, "test", marker.path], in: folder)
        }
        defer { stalled.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !started && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        guard started else { throw QError("Missing byte counts for a stream without a declared size") }

        var retry = false
        var advanced = false
        let fast = OnlineDownload(tool: OnlineTool("ytaudio")!, choice: "128") { status, percent in
            if status.contains("Retrying") { retry = true }
            if status.hasPrefix("Downloading audio ·") && percent == 25 { advanced = true }
        }
        let independent = Task {
            try? await fast.receive(UUID(), from: shell, arguments: [
                "-c", "echo '[download] Got error: test. Retrying (1/2)...'; echo 'QUANT:downloading|500|NA|2000.0|500|none|aac'"
            ], in: folder)
        }
        while !advanced && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let independentUpdates = advanced && retry
        try Data().write(to: marker)
        _ = await independent.value
        _ = await stalled.value
        try FileManager.default.removeItem(at: marker)
        guard independentUpdates else { throw QError("A stalled transfer blocked another job's progress") }
    }

    @MainActor
    private static func checkCancellation() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("online-fixture-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let downloads = root.appendingPathComponent("downloads", isDirectory: true)
        try fm.createDirectory(at: downloads, withIntermediateDirectories: false)
        let saved = downloads.appendingPathComponent("completed.mp4")
        let original = Data("existing download".utf8)
        try original.write(to: saved)

        try ACLFixture.allow(downloads, inheritable: true)
        let shared = try QExportStage(in: downloads)
        let partial = shared.workspace.appendingPathComponent("media.mp4.part")
        try original.write(to: partial)
        guard try !ACLFixture.present(shared.workspace), try !ACLFixture.present(partial),
              try ACLFixture.present(downloads) else {
            throw QError("Download staging inherited the output folder's sharing rules")
        }
        shared.discard()
        let replaced = try QExportStage(in: root)
        try fm.moveItem(at: replaced.workspace, to: root.appendingPathComponent("moved"))
        try fm.createSymbolicLink(at: replaced.workspace, withDestinationURL: downloads)
        defer { _ = unlink(replaced.workspace.path) }
        replaced.discard()
        guard !replaced.isOriginal, try fm.destinationOfSymbolicLink(atPath: replaced.workspace.path) == downloads.path,
              try Data(contentsOf: saved) == original else { throw QError("Followed a replacement symlink") }

        // A process can exit before the consumer starts reading stdout. Cover that
        // race without any packaged dependency, including on the minimal CI build.
        var exits = 0
        let empty = OnlineDownload(tool: OnlineTool("ytvideo")!, choice: "720") { _, _ in }
        for _ in 0..<12 {
            guard OnlineJobs.start({ id in
                do {
                    _ = try await empty.receive(id, from: URL(fileURLWithPath: "/usr/bin/true"),
                                                arguments: [], in: downloads)
                } catch {
                    if error.localizedDescription.contains("No media was saved") { exits += 1 }
                }
            }) != nil else { throw QError("Could not register fast-exit fixture") }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while exits < 12 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        guard exits == 12, try fm.contentsOfDirectory(atPath: downloads.path) == ["completed.mp4"] else {
            throw QError("Concurrent process exits did not finish cleanly")
        }
        try await checkIndependentProgress(downloads)

        for quitting in [false, true] {
            // First both ignore TERM, then the launcher exits early and leaves its child holding stdout.
            let fixture = quitting
                ? #"trap 'exit 0' TERM; (trap '' TERM; /bin/sleep 0.1; echo 'QUANT:downloading|175|1000|NA|50|h264|none'; exec /bin/sleep 7) & echo "$$ $!" > media.mp4.part; wait"#
                : #"trap '' TERM; /bin/sleep 7 & echo "$$ $!" > media.mp4.part; echo 'QUANT:downloading|175|1000|NA|50|h264|none'; wait"#
            let location = root.appendingPathComponent("stage-\(UUID().uuidString)")
            var received = false
            var cancelled = false
            let operation = OnlineDownload(tool: OnlineTool("ytvideo")!, choice: "720") { _, percent in
                if percent == 17.5 { received = true }
            }
            guard let task = OnlineJobs.start({ id in
                do {
                    _ = try await operation.receive(id, from: URL(fileURLWithPath: "/bin/sh"),
                                                    arguments: ["-c", #"pwd -P > "$1"; "# + fixture, "fixture", location.path], in: downloads)
                } catch is CancellationError {
                    cancelled = true
                } catch {
                    print("Unexpected error in offline fixture: \(error)")
                }
            }) else { throw QError("Job registration failed") }
            defer { task.cancel() }
            let clock = ContinuousClock()
            let started = clock.now
            while !received && clock.now < started + .seconds(2) { try await Task.sleep(for: .milliseconds(20)) }
            guard received else { throw QError("Missing synthetic progress") }
            let stage = URL(fileURLWithPath: try String(contentsOf: location, encoding: .utf8)
                .trimmingCharacters(in: .newlines), isDirectory: true)
            guard UUID(uuidString: stage.lastPathComponent) != nil, try !ACLFixture.present(stage),
                  try !ACLFixture.present(stage.appendingPathComponent("media.mp4.part")) else {
                throw QError("Download attempt did not have a private workspace")
            }
            let ids = try String(contentsOf: stage.appendingPathComponent("media.mp4.part"), encoding: .utf8)
                .split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
            guard ids.count == 2, ids.allSatisfy({ $0 > 1 }) else { throw QError("Missing child PIDs") }
            try fm.createSymbolicLink(at: stage.appendingPathComponent("link"), withDestinationURL: saved)
            let stopped = clock.now
            if quitting { await OnlineJobs.prepareForQuit() }
            else { task.cancel() }
            while clock.now < stopped + .milliseconds(2400) && (!cancelled || ids.contains { kill($0, 0) == 0 }) {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard cancelled, clock.now < stopped + .milliseconds(2500),
                  ids.allSatisfy({ kill($0, 0) == -1 && errno == ESRCH }),
                  !fm.fileExists(atPath: stage.path), try Data(contentsOf: saved) == original else {
                throw QError("A synthetic subprocess or partial download survived cancellation")
            }
        }
        guard OnlineJobs.start({ _ in }) == nil else { throw QError("Accepted work during shutdown") }
        print("Verified 12 concurrent exits, independent progress, cancellation, quit and safe cleanup.")
    }

    private struct Probe: Decodable {
        struct Track: Decodable {
            let codec_name: String
            let bit_rate: String?
            let width, height: Int?
        }
        struct Container: Decodable { let format_name, duration: String }
        let streams: [Track]
        let format: Container
    }

    /// Decode the result independently of the downloader. A one-second source changes
    /// from red to blue after six frames. Seeded white noise ends before the midpoint.
    private static func checkContent(_ file: URL, tool: OnlineTool, choice: String, scratch: URL) async throws -> String {
        let json = try await Q.run("ffprobe", [
            "-v", "error", "-protocol_whitelist", "file,pipe", "-show_entries",
            "stream=codec_name,bit_rate,width,height:format=format_name,duration", "-of", "json", file.path
        ])
        let info = try JSONDecoder().decode(Probe.self, from: Data(json.utf8))
        guard let duration = Double(info.format.duration), abs(duration - 1) < 0.1,
              info.format.format_name.split(separator: ",").contains(Substring(tool.fileExtension)) else {
            throw QError("Unexpected duration or container for \(file.lastPathComponent)")
        }
        let input = ["-v", "error", "-nostdin", "-n", "-protocol_whitelist", "file,pipe", "-i", file.path]
        let sound = scratch.appendingPathComponent("audio.pcm")
        _ = try await Q.run("ffmpeg", input + ["-map", "0:a:0", "-ac", "1", "-ar", "8000", "-f", "s16le", sound.path])
        let samples = try Data(contentsOf: sound).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        func amplitude(_ range: Range<Int>) -> Int {
            samples[range].reduce(0) { $0 + abs(Int($1)) } / range.count
        }
        guard (7_200...8_800).contains(samples.count), amplitude(500..<2500) > 300,
              amplitude(5500..<7000) < 10 else { throw QError("Wrong audio envelope") }
        if tool.audio {
            guard info.streams.count == 1, let track = info.streams.first, track.codec_name == "mp3",
                  let rate = Int(track.bit_rate ?? ""), rate == (Int(choice) ?? 0) * 1_000 else {
                throw QError("MP3 bitrate did not match \(choice) kb/s")
            }
            return "MP3 \(rate / 1_000) kb/s, noise→silence"
        }
        let height = choice == "360" ? 360 : 432
        guard info.streams.count == 2, info.streams.contains(where: { $0.codec_name == "aac" }),
              let track = info.streams.first(where: { $0.codec_name == "h264" }),
              track.height == height, track.width == height * 16 / 9 else {
            throw QError("Wrong video dimensions or missing audio")
        }
        let frames = scratch.appendingPathComponent("video.raw")
        _ = try await Q.run("ffmpeg", input + [
            "-map", "0:v:0", "-vf", "scale=1:1", "-pix_fmt", "rgb24", "-f", "rawvideo", frames.path
        ])
        let pixels = try Data(contentsOf: frames)
        guard pixels.count == 36 else { throw QError("Expected 12 frames") }
        for n in 0..<12 {
            let offset = n * 3
            guard pixels[offset + (n < 6 ? 0 : 2)] > 200, pixels[offset + 1] < 30,
                  pixels[offset + (n < 6 ? 2 : 0)] < 30 else { throw QError("Wrong color in frame \(n)") }
        }
        return "MP4 \(height)p, 12 red→blue frames + AAC"
    }

    /// --list-extractors performs local URL matching and exits before extraction.
    private static func checkExtractors() async throws {
        let lines = try await Q.run("yt-dlp", [
            "--ignore-config", "--no-plugin-dirs", "--no-remote-components", "--no-cache-dir",
            "--list-extractors", "--proxy", "http://127.0.0.1:1", "--"
        ] + links.map(\.expected))
        var matches: [String: Set<String>] = [:]
        var name = ""
        for line in lines.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("  ") {
                matches[String(line.dropFirst(2)), default: []].insert(name)
            } else {
                name = line.lowercased()
            }
        }
        for link in links {
            let (site, url) = (link.platform, link.expected)
            let supported = OnlineTool(site + "video")!.site.extractors.components(separatedBy: ",")
            guard !(matches[url] ?? []).isDisjoint(with: supported) else {
                throw QError("No matching packaged extractor for \(url)")
            }
        }
        print("Packaged yt-dlp recognized all \(links.count) canonical links offline.")
    }

    @MainActor
    private static func checkTransfer(_ entry: Entry, scratch: URL) async throws {
        let tool = OnlineTool(entry.id)!
        let link = links.first { $0.platform == tool.site.rawValue }!
        let choices = [
            "ytvideo": "360", "tiktokvideo": "clean", "tiktokaudio": "128", "twitchaudio": "320",
            "kickvideo": "360", "instagramaudio": "128", "streamableaudio": "320", "dailymotionvideo": "720"
        ]
        let choice = choices[entry.id] ?? tool.defaultChoice
        let folder = scratch.appendingPathComponent(entry.id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        var progress = [Double]()
        var phases = [String]()
        let request = OnlineDownload(tool: tool, choice: choice) { status, percent in
            if let percent { progress.append(percent) }
            phases.append(status)
        }
        guard let downloader = Q.executable("yt-dlp"), let ffmpeg = Q.executable("ffmpeg") else {
            throw QError("Missing packaged media helpers")
        }
        let plan = try await tool.plan(for: link.input, choice: choice)
        var args = tool.arguments(for: plan, ffmpeg: ffmpeg, node: Q.executable("node"))
        guard args.suffix(2) == ["--", link.expected], !args.contains("--enable-file-urls") else {
            throw QError("Incorrect production URL or protocol settings")
        }

        // Keep the command options but replace the service call with local metadata.
        // File URLs are enabled only by this test, only after removing the public URL.
        let source = scratch.appendingPathComponent("source file.mp4")
        let full: [String: Any] = [
            "url": source.absoluteString, "ext": "mp4", "format_id": "full", "height": 432, "width": 768,
            "vcodec": "avc1.4d401f", "acodec": "mp4a.40.2"
        ]
        var formats = [full]
        if entry.id == "tiktokvideo" {
            var marked = full
            marked["url"] = scratch.appendingPathComponent("marked.mp4").absoluteString
            marked["format_id"] = "marked"
            marked["width"] = 1280
            marked["height"] = 720
            marked["format_note"] = "watermarked"
            formats.append(marked)
        } else if entry.id == "streamableaudio" || entry.id == "tiktokaudio" {
            let mp3 = entry.id == "streamableaudio" ? "low.mp3" : "high.mp3"
            formats = [[
                "url": scratch.appendingPathComponent(mp3).absoluteString, "ext": "mp3",
                "format_id": "mp3", "vcodec": "none", "acodec": "mp3"
            ]]
        } else if entry.id == "ytvideo" {
            var video = full
            video["url"] = scratch.appendingPathComponent("silent.mp4").absoluteString
            video["acodec"] = "none"
            formats = [video, [
                "url": scratch.appendingPathComponent("noise.m4a").absoluteString, "ext": "m4a",
                "format_id": "audio", "vcodec": "none", "acodec": "mp4a.40.2"
            ]]
        }
        var manifest: [String: Any] = [
            "id": entry.id, "title": "Fixture / Clip: red → blue", "is_live": false, "duration": 1,
            "extractor": tool.site.rawValue, "formats": formats
        ]
        if tool.site == .instagram || tool.site == .twitter {
            var other = manifest
            other["title"] = "Unwanted second clip"
            other["id"] = "second"
            manifest = [
                "_type": "playlist", "id": "carousel", "title": "Two videos",
                "extractor": tool.site.rawValue, "extractor_key": tool.site.rawValue.capitalized,
                "entries": [manifest, other]
            ]
        }
        let metadata = folder.appendingPathComponent("source.info.json")
        try JSONSerialization.data(withJSONObject: manifest).write(to: metadata)
        args.removeLast(2)
        // Retain carousel entries when importing the synthetic metadata.
        args += ["--no-clean-info-json", "--enable-file-urls", "--load-info-json", metadata.path]
        var result: Result<URL, Error>?
        guard let task = OnlineJobs.start({ id in
            do {
                result = .success(try await request.receive(id, from: downloader, arguments: args, in: Q.outputDirectory))
            } catch { result = .failure(error) }
        }) else { throw QError("Transfer registration failed") }
        await task.value
        guard let result else { throw QError("Missing result for \(entry.id)") }
        let output = try result.get()
        guard try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil else {
            throw QError("Missing download metadata for \(entry.id)")
        }
        guard output.deletingLastPathComponent().path == Q.outputDirectory.path,
              output.lastPathComponent.hasPrefix("Fixture - Clip- red → blue-"),
              output.pathExtension == tool.fileExtension, progress.contains(100),
              phases.contains(where: { $0.hasPrefix("Preparing ") }),
              phases.contains(where: { $0.hasPrefix("Resizing ") }) == (choice == "360"),
              phases.contains(where: { $0.hasPrefix("Encoding MP3 ") }) == (entry.id == "tiktokaudio") else {
            throw QError(verbatim: "Unexpected file name or phases for \(entry.id): \(output.lastPathComponent) \(phases)")
        }
        if entry.id == "streamableaudio",
           try Data(contentsOf: output) != Data(contentsOf: scratch.appendingPathComponent("low.mp3")) {
            throw QError("Re-encoded a low-bitrate MP3 unnecessarily")
        }
        if entry.id == "ytvideo" {
            guard phases.contains(where: { $0.hasPrefix("Downloading video") }),
                  phases.contains(where: { $0.hasPrefix("Downloading audio") }) else {
                throw QError("Separate video and audio transfers were indistinguishable")
            }
        }
        let expected = entry.id == "streamableaudio" ? "64" : choice
        let content = try await checkContent(output, tool: tool, choice: expected, scratch: folder)
        if entry.id == "twitchvideo" {
            manifest["is_live"] = true
            try JSONSerialization.data(withJSONObject: manifest).write(to: metadata)
            do {
                _ = try await request.receive(UUID(), from: downloader, arguments: args, in: Q.outputDirectory)
                throw QError("Accepted a live broadcast")
            } catch {
                guard error.localizedDescription.contains("No media was saved") else { throw error }
            }
        }
        print("\(entry.id) 100% \(content)")
    }

    @MainActor
    private static func checkPlaybackAndTruncation(_ scratch: URL) async throws {
        let source = scratch.appendingPathComponent("source file.mp4")
        let folder = Q.outputDirectory
        let ffmpeg = ["-nostdin", "-v", "error", "-n", "-threads", "1"]
        let task = OnlineDownload(tool: OnlineTool("streamablevideo")!, choice: "720") { _, _ in }
        let copy = URL(fileURLWithPath: "/bin/cp")
        let rotated = scratch.appendingPathComponent("rotated.mp4")
        _ = try await Q.run("ffmpeg", ffmpeg + [
            "-display_rotation:v:0", "90", "-i", source.path, "-c", "copy", rotated.path
        ])
        let upright = try await task.receive(UUID(), from: copy, arguments: [rotated.path, "media.mp4"], in: folder)
        let size = try await Q.run("ffprobe", [
            "-v", "error", "-show_entries", "stream=width,height", "-select_streams", "V:0", "-of", "csv=p=0", upright.path
        ]).split(separator: ",").compactMap { Int($0) }
        guard size.count == 2, size[0] < size[1], size[1] == 720 else {
            throw QError("Applied the resolution cap to the stored orientation instead of the display height")
        }

        let remuxed = scratch.appendingPathComponent("remuxed.mp4")
        _ = try await Q.run("ffmpeg", ffmpeg + [
            "-i", source.path, "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8",
            "-threads", "1", "-c:a", "libopus", remuxed.path
        ])
        let playable = try await task.receive(UUID(), from: copy, arguments: [remuxed.path, "media.mp4"], in: folder)
        guard try await AVURLAsset(url: playable).load(.isPlayable) else {
            throw QError("An MP4 remuxed from VP9/Opus cannot be played on this Mac")
        }

        // A fast-start file retains duration and dimensions in its header even if
        // the connection ends halfway through the media payload.
        let stream = scratch.appendingPathComponent("fast-start.mp4")
        _ = try await Q.run("ffmpeg", ffmpeg + [
            "-stream_loop", "5", "-i", source.path, "-c", "copy", "-movflags", "+faststart", stream.path
        ])
        let bytes = try Data(contentsOf: stream)
        try bytes.prefix(bytes.count / 2).write(to: stream)
        let before = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        let audio = OnlineDownload(tool: OnlineTool("ytaudio")!, choice: "192") { _, _ in }
        let short = scratch.appendingPathComponent("low.mp3")
        let shell = URL(fileURLWithPath: "/bin/sh")
        let script = #"/bin/cp "$1" "$2"; echo "TRANSFER:$3"; echo 'QUANT:downloading|512|NA|NA|500|h264|aac'"#
        // The second output is a valid one-second MP3 extracted from an interrupted
        // transfer. Its readable tail alone cannot detect the missing five seconds.
        for (request, sample, name) in [(task, stream, "media.mp4"), (audio, short, "media.mp3")] {
            do {
                _ = try await request.receive(UUID(), from: shell, arguments: [
                    "-c", script, "test", sample.path, name, "6.0"
                ], in: folder)
                throw QError("Published truncated media")
            } catch {
                guard error.localizedDescription.contains("before the file was complete"),
                      try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == before else { throw error }
            }
        }
        _ = try await audio.receive(UUID(), from: shell, arguments: [
            "-c", script, "test", short.path, "media.mp3", "1.5"
        ], in: folder)
        print("Verified rotation, Mac playback, truncated MP4 and MP3 rejection and duration rounding.")
    }

    @MainActor
    private static func checkFailures(_ scratch: URL) async throws {
        let task = OnlineDownload(tool: OnlineTool("tiktokvideo")!, choice: "clean") { _, _ in }
        let wrong = scratch.appendingPathComponent("wrong-container.mp4")
        _ = try await Q.run("ffmpeg", [
            "-v", "error", "-nostdin", "-n", "-i", scratch.appendingPathComponent("source file.mp4").path,
            "-c", "copy", "-f", "matroska", wrong.path
        ])
        let folder = Q.outputDirectory
        let before = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        for (script, expected) in [
            ("echo partial > media.mp4.part; echo 'ERROR: Sign in, cookies=SECRET' >&2; exit 1", "protected"),
            ("echo 'ERROR: HTTP 429' >&2; exit 1", "limiting requests"),
            ("echo 'ERROR: Requested format is not available' >&2; exit 1", "unmarked version"),
            ("exit 0", "No media was saved"),
            (#"/bin/ln -s "$1" media.mp4"#, "No media was saved"),
            (#"/bin/cp "$1" media.mp4"#, "valid MP4")
        ] {
            do {
                _ = try await task.receive(UUID(), from: URL(fileURLWithPath: "/bin/sh"),
                                           arguments: ["-c", script, "test", wrong.path], in: folder)
                throw QError("Published invalid content")
            } catch {
                guard error.localizedDescription.contains(expected), !error.localizedDescription.contains("SECRET") else {
                    throw error
                }
            }
            guard try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == before else {
                throw QError("Failure changed a completed download or left partial files")
            }
        }
        let audio = OnlineDownload(tool: OnlineTool("tiktokaudio")!, choice: "128") { _, _ in }
        do {
            _ = try await audio.receive(UUID(), from: URL(fileURLWithPath: "/bin/cp"),
                                        arguments: [scratch.appendingPathComponent("noise.m4a").path, "media.mp3"],
                                        in: folder)
            throw QError("Published AAC with a false MP3 extension")
        } catch {
            guard error.localizedDescription.contains("valid MP3"),
                  try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == before else { throw error }
        }
        print("Verified restricted, rate-limited, unavailable, missing, symlink and mislabeled MP3/MP4 results.")
    }

    @MainActor
    private static func checkMedia(_ entries: [Entry], scratch: URL) async throws {
        let folder = scratch.appendingPathComponent("Saved", isDirectory: true)
        guard Q.outputDirectory.path == folder.path else { throw QError("Missing isolated output path") }
        try await checkExtractors()
        let source = scratch.appendingPathComponent("source file.mp4")
        let ffmpeg = ["-v", "error", "-nostdin", "-n"]
        _ = try await Q.run("ffmpeg", ffmpeg + [
            "-f", "lavfi", "-i", "color=c=red:s=768x432:r=12:d=1,drawbox=w=iw:h=ih:color=blue:t=fill:enable='gte(t,0.5)'",
            "-f", "lavfi", "-i", "anoisesrc=d=0.45:r=48000:a=0.2:c=white:s=42,apad=whole_dur=1",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k", source.path
        ])
        let original = try Data(contentsOf: source)
        for (name, args) in [
            ("silent.mp4", ["-an", "-c:v", "copy"]),
            ("noise.m4a", ["-vn", "-c:a", "copy"]),
            ("low.mp3", ["-vn", "-ar", "22050", "-c:a", "libmp3lame", "-b:a", "64k"]),
            ("high.mp3", ["-vn", "-c:a", "libmp3lame", "-b:a", "320k"]),
            ("marked.mp4", ["-vf", "scale=1280:720,drawbox=w=iw:h=ih:color=green:t=fill", "-c:v", "libx264",
                            "-preset", "ultrafast", "-c:a", "copy"])
        ] {
            _ = try await Q.run("ffmpeg", ffmpeg + ["-i", source.path] + args + [scratch.appendingPathComponent(name).path])
        }
        for offset in stride(from: 0, to: entries.count, by: 2) {
            async let video: Void = checkTransfer(entries[offset], scratch: scratch)
            async let audio: Void = checkTransfer(entries[offset + 1], scratch: scratch)
            _ = try await (video, audio)
        }
        let outputs = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        guard outputs.count == entries.count, outputs.allSatisfy({ !$0.hasPrefix(".") }),
              try Data(contentsOf: source) == original else { throw QError("Collision or partial media remained") }
        print("Verified split tracks, first carousel item, live filtering, clean source and MP3 limits.")
        try await checkFailures(scratch)
        try await checkPlaybackAndTruncation(scratch)
        try await checkRecoveredMedia(source, scratch: scratch, folder: folder)
    }

    @MainActor
    private static func checkRecoveredMedia(_ source: URL, scratch: URL, folder: URL) async throws {
        let log = scratch.appendingPathComponent("retry-attempts")
        try Data().write(to: log)
        let script = #"""
        printf '%s|%s\n' "${PWD##*/}" "$2" >> "$1"
        if [ "$2" = preferred ]; then
            echo partial > media.mp4.part
            echo 'ERROR: unable to download video data: HTTP Error 404' >&2
            exit 1
        fi
        if [ -e media.mp4.part ]; then exit 2; fi
        /bin/cp "$3" media.mp4 || exit 3
        echo 'TITLE:"Recovered fixture"'
        """#
        func args(_ mode: String) -> [String] { ["-c", script, "fixture", log.path, mode, source.path] }
        let request = OnlineDownload(tool: OnlineTool("ytvideo")!, choice: "720") { _, _ in }
        let output = try await request.receive(UUID(), from: URL(fileURLWithPath: "/bin/sh"),
            arguments: args("preferred"), in: folder, fallbacks: [args("combined"), args("checked")])
        defer { try? FileManager.default.removeItem(at: output) }
        let lines = try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline)
        let stages = lines.map { $0.components(separatedBy: "|").first ?? "" }
        guard lines.count == 2, Set(stages).count == 2,
              output.lastPathComponent.hasPrefix("Recovered fixture-"),
              try Data(contentsOf: output) == Data(contentsOf: source) else {
            throw QError("Recovered media or stage isolation was incorrect")
        }
        guard let downloader = Q.executable("yt-dlp"), let ffmpeg = Q.executable("ffmpeg") else {
            throw QError("Missing packaged media helpers")
        }
        let metadata = scratch.appendingPathComponent("fallback.info.json")
        let manifest: [String: Any] = [
            "id": "fallback", "title": "Local fallback", "is_live": false, "duration": 1,
            "extractor": "youtube",
            "formats": [["url": source.absoluteString, "ext": "mp4", "format_id": "combined",
                         "width": 768, "height": 432, "vcodec": "avc1.4d401f", "acodec": "mp4a.40.2"]]
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: metadata)
        for mode in [OnlineTool.FormatMode.combined, .checked] {
            let plan = try await request.tool.plan(for: "youtu.be/abcdefghijk", choice: "720")
            var args = request.tool.arguments(for: plan, ffmpeg: ffmpeg,
                                                  node: nil, mode: mode)
            args.removeLast(2)
            // Replace the public URL with a generated file-only manifest.
            args += ["--enable-file-urls", "--proxy", "http://127.0.0.1:1", "--load-info-json", metadata.path]
            let local = try await request.receive(UUID(), from: downloader, arguments: args, in: folder)
            guard try local.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 > 0 else {
                throw QError("Fallback selector produced an empty file")
            }
            try FileManager.default.removeItem(at: local)
        }
    }

    @MainActor static func main() async throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "ui/en.json"))
        let entries = try JSONDecoder().decode([Entry].self, from: data).filter { $0.type == "url" }
        precondition(entries.count == 16 && Set(entries.map(\.id)).count == 16)
        if CommandLine.arguments.dropFirst().first == "--local-manifests" {
            try await checkMedia(entries, scratch: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
            return
        }
        precondition(OnlineTool("mega") == nil && OnlineTool("unknownvideo") == nil)

        let ffmpeg = URL(fileURLWithPath: "/Example Tools/ffmpeg")
        let node = URL(fileURLWithPath: "/Example Tools/node")
        var count = 0
        for entry in entries {
            guard let tool = OnlineTool(entry.id) else { fatalError("Missing tool \(entry.id)") }
            let platform = tool.site.rawValue
            precondition(entry.action == "Download \(tool.fileExtension.uppercased())")
            precondition((entry.opt ?? "") == tool.defaultChoice)
            precondition((entry.options ?? [:]) == Dictionary(uniqueKeysWithValues: tool.choices.map { ($0, tool.label($0)) }))

            for link in links {
                let (source, input, expected) = (link.platform, link.input, link.expected)
                let actual = try? await tool.plan(for: input, choice: tool.defaultChoice).url
                precondition(actual == (platform == source ? expected : nil), "\(entry.id) mishandled \(input)")
                if let actual {
                    let canonical = try await tool.plan(for: actual, choice: tool.defaultChoice).url
                    precondition(canonical == actual)
                }
            }
            for bad in rejected {
                let disallowed = try? await tool.plan(for: bad, choice: tool.defaultChoice)
                precondition(disallowed == nil, "\(entry.id) accepted \(bad)")
            }

            let sample = links.first { $0.platform == platform }!
            for choice in tool.choices.isEmpty ? [""] : tool.choices {
                let plan = try await tool.plan(for: sample.input, choice: choice)
                let args = tool.arguments(for: plan, ffmpeg: ffmpeg, node: node)
                func value(_ option: String) -> String {
                    guard let index = args.firstIndex(of: option), index + 1 < args.count else {
                        fatalError("Missing \(option) in \(entry.id)")
                    }
                    return args[index + 1]
                }
                precondition(args.suffix(2) == ["--", sample.expected])
                precondition(args.filter { $0.hasPrefix("https://") }.count == 1)
                precondition(value("--ffmpeg-location") == ffmpeg.path && value("--js-runtimes") == "node:\(node.path)")
                precondition(value("--playlist-items") == "1" && value("--match-filters") == "!is_live")
                precondition(value("--use-extractors") == tool.site.extractors && value("-o") == "media.%(ext)s")
                for flag in ["--ignore-config", "--no-playlist", "--no-cookies", "--no-cookies-from-browser",
                             "--no-plugin-dirs", "--no-remote-components", "--no-cache-dir", "--no-mark-watched",
                             "--no-overwrites", "--progress", "--newline"] {
                    precondition(args.contains(flag))
                }
                for flag in ["--cookies", "--cookies-from-browser", "--netrc", "--exec", "--username", "--password"] {
                    precondition(!args.contains(flag))
                }
                if tool.audio {
                    precondition(value("--audio-format") == "mp3" && value("--audio-quality") == "\(choice)K")
                    precondition(args.contains("-x") && value("-f") == "ba/b")
                } else {
                    precondition(value("-t") == "mp4")
                    if Int(choice) != nil { precondition(value("-f").contains("[height<=\(choice)]")) }
                    if choice == "clean" {
                        precondition(value("-f").split(separator: "/").allSatisfy { $0.contains("[format_note!*=?watermarked]") })
                    }
                }
                for mode in [OnlineTool.FormatMode.combined, .checked] {
                    let fallback = tool.arguments(for: plan, ffmpeg: ffmpeg, node: node, mode: mode)
                    func fallbackValue(_ option: String) -> String? {
                        guard let i = fallback.firstIndex(of: option), i + 1 < fallback.count else { return nil }
                        return fallback[i + 1]
                    }
                    precondition(fallback.suffix(2) == ["--", sample.expected])
                    precondition(fallbackValue("--use-extractors") == tool.site.extractors)
                    precondition(fallbackValue("--match-filters") == "!is_live")
                    precondition(fallback.contains("--check-formats") == (mode == .checked))
                    precondition(fallback.contains("--no-cookies") && fallback.contains("--no-cookies-from-browser"))
                    if tool.audio {
                        precondition(fallbackValue("--audio-quality") == choice + "K")
                    } else {
                        let selector = fallbackValue("-f") ?? ""
                        if Int(choice) != nil { precondition(selector.contains("[height<=\(choice)]")) }
                        if choice == "clean" {
                            precondition(selector.split(separator: "/").allSatisfy {
                                $0.contains("[format_note!*=?watermarked]")
                            })
                        }
                    }
                }
                count += 1
            }
            for bad in ["720;foo", "--exec", "NaN", "9999", "128\n-o"] {
                let invalid = try? await tool.plan(for: sample.input, choice: bad)
                precondition(invalid == nil)
            }
            let invalid = try? await tool.plan(for: "https://example.invalid", choice: tool.defaultChoice)
            precondition(invalid == nil)
        }
        print("Verified \(entries.count) online tools, \(count) quality choices and \(links.count + rejected.count) URL fixtures per tool offline.")
        if let tools = Q.toolDirectory,
           ["yt-dlp", "ffmpeg", "ffprobe"].allSatisfy({ FileManager.default.isExecutableFile(atPath: tools.appendingPathComponent($0).path) }) {
            // NSArgumentDomain overrides the output location in this child only. No preferences are saved.
            let app = URL(fileURLWithPath: CommandLine.arguments[0])
            let scratch = app.deletingLastPathComponent().appendingPathComponent("local media \(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: scratch) }
            print(try await Q.run(app.path, [
                "--local-manifests", scratch.path, "-outputDirectory", scratch.appendingPathComponent("Saved").path
            ]))
        } else {
            print("SKIP check · Local media fixtures require packaged yt-dlp, FFmpeg and ffprobe.")
        }
        try await checkFallbacks()
        try await checkCancellation()
    }
}
