import Darwin
import Foundation
import CoreGraphics

// Run via macos/test.py --only MediaTests. The test tools directory supplies the
// packaged QUANT engine and FFmpeg. --models adds Spleeter.
@main
enum MediaTests {
    static func main() async throws {
        let models = CommandLine.arguments.contains("--models")
        let catalog = try ToolCatalog.bundled.get().tools
        let exports = catalog.filter(\.isMediaExport)
        precondition(!exports.isEmpty)
        func preset(_ id: String) -> MacTool {
            guard let found = catalog.first(where: { $0.id == id }) else { fatalError("Unknown ID \(id)") }
            return found
        }
        for tool in exports {
            let id = tool.id
            let value = id == "mega" ? "mp4:normal" : tool.opt ?? ""
            precondition(MediaJob.needsEngine(for: id, option: value), id)
            precondition(tool.mediaOption(value) != nil && tool.mediaOption("1.2,/tmp") == nil, id)
            precondition(Set(tool.keys) == Set(tool.options?.keys.map { $0 } ?? []), id)
            for key in tool.keys { precondition(tool.mediaOption(key) == key, "\(id) \(key)") }
        }
        precondition(preset("frame").mediaOption("0,25") == "0.25")
        // Simulate an upstream move to millisecond frame selection.
        let json = Data(#"[{"id":"frame","title":"","sub":"","type":"file","category":"media","group":"video","number":[0,86400,0.001],"opt":"0"}]"#.utf8)
        let precise = try ToolCatalog(data: json).tools[0]
        precondition(precise.mediaOption("0,001") == "0.001" && precise.mediaOption("1.234") == "1.234")
        for text in ["NaN", "inf", "-1", "86401", "0.001"] { precondition(preset("frame").mediaOption(text) == nil) }
        for text in ["0", "2.5", "401"] { precondition(preset("volume").mediaOption(text) == nil) }
        for text in ["0", "4097"] { precondition(preset("fit").mediaOption(text) == nil) }
        precondition(preset("mega").mediaOption("mp4:high:extra") == nil)
        func canCopy(_ tag: String, _ format: String, rate: String = "30/1", preserve: Bool = true) throws -> Bool {
            let data = Data("""
                {"codec_name":"hevc","codec_tag_string":"\(tag)","pix_fmt":"\(format)",
                 "width":1920,"height":1080,"r_frame_rate":"30/1","avg_frame_rate":"\(rate)"}
                """.utf8)
            return try JSONDecoder().decode(MediaInfo.Stream.self, from: data).canCopyToSilentMP4(preserveHEVC: preserve)
        }
        let eligible = try [canCopy("hvc1", "yuv420p10le"), canCopy("hvc1", "yuv420p"),
                            canCopy("hvc1", "yuv420p10le", preserve: false), canCopy("hev1", "yuv420p10le"),
                            canCopy("hvc1", "yuv444p"), canCopy("hvc1", "yuv420p", rate: "120/7")]
        precondition(eligible == [true, true, false, false, false, false])
        for check in [MediaInspection.checking, .unreadable, .unavailable] {
            precondition(!check.permitsStart(fileCount: 0) && check.permitsStart(fileCount: 2))
        }
        precondition(!MediaInspection.checking.permitsStart(fileCount: 1))
        precondition(!MediaInspection.unreadable.permitsStart(fileCount: 1))
        precondition(MediaInspection.unavailable.permitsStart(fileCount: 1))
        try converterChoices()
        for id in ["en_US", "de_DE"] {
            let locale = Locale(identifier: id)
            for value in [0, 9, 500, 60_001, 3_600_123, 86_400_000] {
                precondition(MediaCut.milliseconds(MediaCut.time(value, locale: locale)) == value)
            }
        }
        precondition(MediaCut.milliseconds("1:02,35") == 62_350 && MediaCut.milliseconds("0.5") == 500)
        for invalid in ["", "-1", "1e2", "0.", "5.4321", "0:60", "12:64:00", "1::00", "24:00:00.001", "0:0:1:0"] {
            precondition(MediaCut.milliseconds(invalid) == nil)
        }
        for ext in MediaFormats.all {
            for quality in ["normal", "small", "high"] {
                precondition(preset("mega").mediaOption("\(ext):\(quality)") != nil)
            }
        }
        let fm = FileManager.default
        let scratch = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let dir = (scratch ?? fm.temporaryDirectory).appendingPathComponent("quant-media-tests-\(UUID())")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        try await partialPublication(in: dir)
        try splitStaging(in: dir)
        try categoryStaging(in: dir)
        try engineOutput(in: dir)
        precondition(!MediaJob.needsEngine(for: "voicesplit", option: "stereo"))
        let missingSource = dir.appendingPathComponent("Local sample.wav")
        try Data([1]).write(to: missingSource)
        if Q.executable("quant-mac-engine") == nil {
            let job = MediaJob(tool: preset("mono"), source: missingSource, value: "mix", output: dir)
            do {
                _ = try await job.export()
                throw QError("An engine-dependent export unexpectedly succeeded.")
            } catch let error as QError {
                precondition(error.message.contains("media engine is missing"), error.message)
            }
        }
        if CommandLine.arguments.contains("--minimal") {
            print("Media policy and publication checks passed.")
            return
        }
        guard Q.executable("quant-mac-engine") != nil, Q.executable("ffmpeg") != nil,
              Q.executable("ffprobe") != nil else {
            print("Media policy and publication checks passed.")
            print("SKIP check · Media codec checks require the QUANT engine, FFmpeg and FFprobe.")
            return
        }
        let source = dir.appendingPathComponent("Ünicode & 'spaces' [1].mp4")
        let audio = dir.appendingPathComponent("track.FLAC")
        let photo = dir.appendingPathComponent("frame.jpg")
        precondition(MediaFormats.choices(for: [source, audio]) == MediaFormats.audio)
        precondition(MediaFormats.choices(for: [photo, audio]).isEmpty)
        precondition(MediaFormats.choices(for: [photo]) == MediaFormats.image)
        precondition(MediaFormats.choices(for: [source]) == MediaFormats.all)
        _ = try await Q.run("ffmpeg", [
            "-v", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc2=size=160x96:rate=24:duration=1.5",
            "-f", "lavfi", "-i", "anoisesrc=color=pink:duration=1.5:seed=9", "-ac", "2",
            "-c:v", "libx264", "-c:a", "aac", "-metadata", "location=+22.1111+031.1111/",
            "-metadata", "title=Fixture", "-metadata:s:a:0", "language=fra", source.path
        ])
        let original = try Data(contentsOf: source)
        try await libraryCuts(source, in: dir.appendingPathComponent("Cut copies"))
        let malformed = dir.appendingPathComponent("broken input.mp4")
        try Data("invalid container".utf8).write(to: malformed)
        guard case .unreadable = await MediaInspection.read(malformed) else { fatalError("Missing probe failure") }
        let ready = await MediaInspection.read(source)
        guard case .ready(let input) = ready else { fatalError("Unrecognized input") }
        precondition(ready.permitsStart(fileCount: 1))
        precondition(ready.warning(for: preset("frame"), option: "2", valid: "2.00") != nil)
        precondition(ready.warning(for: preset("frame"), option: "0,25", valid: "0.25") == nil)
        precondition(input.video?.width == 160 && input.audio?.channels == 2 && !input.summary.isEmpty)
        precondition(!ready.downmixesSurround(for: preset("extract"), option: "mp3"))
        let surroundInfo = Data(#"{"streams":[{"codec_type":"audio","channels":6}]}"#.utf8)
        let surround = MediaInspection.ready(try JSONDecoder().decode(MediaInfo.self, from: surroundInfo))
        for id in ["mega", "extract"] {
            precondition(surround.downmixesSurround(for: preset(id), option: "mp3"))
            for format in ["wav", "flac"] {
                precondition(!surround.downmixesSurround(for: preset(id), option: format))
            }
        }
        precondition(surround.downmixesSurround(for: preset("volume"), option: "100"))
        precondition(!surround.downmixesSurround(for: preset("mono"), option: "mix"))
        let multi = Data(#"{"streams":[{"codec_type":"video"},{"codec_type":"audio"},{"codec_type":"audio"},{"codec_type":"subtitle"}]}"#.utf8)
        let tracks = MediaInspection.ready(try JSONDecoder().decode(MediaInfo.self, from: multi))
        let bitmap = Data(#"{"streams":[{"codec_type":"subtitle","codec_name":"hdmv_pgs_subtitle"}]}"#.utf8)
        let mixed = Data(#"{"streams":[{"codec_type":"subtitle","codec_name":"dvb_subtitle"},{"codec_type":"subtitle","codec_name":"subrip"}]}"#.utf8)
        let graphics = MediaInspection.ready(try JSONDecoder().decode(MediaInfo.self, from: bitmap))
        let both = MediaInspection.ready(try JSONDecoder().decode(MediaInfo.self, from: mixed))
        for ext in MediaFormats.subtitle {
            precondition(graphics.warning(for: preset("mega"), option: ext, valid: ext) != nil)
            precondition(both.warning(for: preset("mega"), option: ext, valid: ext) == nil)
            precondition(tracks.warning(for: preset("mega"), option: ext, valid: ext) == nil)
        }
        do {
            _ = try await MediaJob(tool: preset("mega"), source: source, value: "srt:normal", output: dir).export()
            preconditionFailure("An input without subtitles should fail before publishing a file")
        } catch let error as QError {
            precondition(error.message == ready.warning(for: preset("mega"), option: "srt", valid: "srt:normal"))
        }
        precondition(ready.trackNote(for: preset("turn"), option: "right", batch: false) == nil)
        precondition(ready.trackNote(for: preset("speed"), option: "slow", batch: true) != nil)
        precondition(tracks.trackNote(for: preset("mega"), option: "mp4", batch: false) != nil)
        precondition(tracks.trackNote(for: preset("mute"), option: "", batch: false) != nil)
        precondition(tracks.trackNote(for: preset("extract"), option: "wav", batch: false) != nil)
        precondition(tracks.trackNote(for: preset("mega"), option: "srt", batch: true) == nil)
        try await hdrPreview(in: dir)
        let frameTool = preset("frame")
        precondition(input.lastSeekTime(for: frameTool) == 1.49)
        precondition(input.lastSeekTime(for: precise) == 1.499)
        precondition(precise.frameTime(1.499, locale: Locale(identifier: "de_DE")) == "1,499")
        for id in ["de_DE", "en_US"] {
            let value = precise.frameTime(13451.161, locale: Locale(identifier: id))
            precondition(precise.mediaOption(value) == "13451.161")
        }
        let last = MediaJob(tool: precise, source: source, value: "1,499", output: dir)
        let finalPreview = try await last.preview!.image()
        let finalFiles = try await last.export()
        precondition(finalPreview.starts(with: [0xff, 0xd8]) && finalFiles.count == 1)
        func job(_ id: String, _ option: String) -> MediaJob {
            MediaJob(tool: preset(id), source: source, value: option, output: dir)
        }
        let preview = try await job("frame", "0,25").preview!.image()
        precondition(preview.starts(with: [0xff, 0xd8]))
        precondition(job("frame", "bad").preview == nil && job("vcrop", "invalid").preview == nil)
        precondition(job("fps", "24").preview == job("fps", "60").preview)
        precondition(job("frame", "0.25").preview == job("frame", "0,25").preview)
        precondition(job("turn", "left").preview != job("turn", "right").preview)
        let crop = try await job("vcrop", "tall").preview!.image()
        precondition(crop.starts(with: [0xff, 0xd8]))

        // A phone can store landscape pixels with a portrait display matrix.
        // The size in the picker should match the upright exported frame.
        let portrait = dir.appendingPathComponent("Quarter turn.mov")
        _ = try await Q.run("ffmpeg", ["-v", "error", "-nostdin", "-display_rotation:v:0", "90",
                                         "-i", source.path, "-map", "0:v:0", "-map", "0:a:0", "-c", "copy", portrait.path])
        let portraitInfo = try await MediaInfo.probe(portrait)
        precondition(portraitInfo.video?.width == 160 && portraitInfo.summary.contains("96 × 160"))
        let portraitJob = MediaJob(tool: preset("frame"), source: portrait, value: "0", output: dir)
        let upright = try await portraitJob.export()
        let frameInfo = try await MediaInfo.probe(upright[0])
        precondition(frameInfo.video?.width == 96 && frameInfo.video?.height == 160)
        let muteJob = MediaJob(tool: preset("mute"), source: portrait, value: "", output: dir)
        let silent = try await muteJob.export()
        let silentInfo = try await MediaInfo.probe(silent[0])
        precondition(portraitInfo.audio != nil && silentInfo.audio == nil && silentInfo.summary.contains("96 × 160"))
        func videoHash(_ file: URL) async throws -> String {
            try await Q.run("ffmpeg", ["-v", "error", "-nostdin", "-i", file.path, "-map", "0:V:0",
                                        "-c:v", "copy", "-f", "hash", "-hash", "sha256", "-"])
        }
        let originalVideo = try await videoHash(portrait)
        let mutedVideo = try await videoHash(silent[0])
        precondition(!originalVideo.isEmpty && mutedVideo == originalVideo, "Compatible video was re-encoded")
        // A fallback to the engine must not restore the location tag.
        let sourceTags = try await tags(portrait)
        let copiedTags = try await tags(silent[0])
        let encoded = try await MediaJob.engineExport("mute", source: portrait, option: "", output: dir)
        let encodedTags = try await tags(encoded[0])
        precondition(sourceTags.contains("22.1111") && sourceTags.contains("Fixture"))
        precondition(copiedTags.isEmpty && encodedTags.isEmpty, "A silent copy inherited identifying metadata")

        // Use the bundled settings unless the fixture requires a specific
        // transform, container, or seek position on this short clip.
        let examples = ["mega": "mp4:normal", "frame": "0", "turn": "right", "vcrop": "tall",
                        "speed": "fast", "tempo": "fast"]
        var cases = exports.sorted { $0.id < $1.id }.map { ($0.id, examples[$0.id] ?? $0.opt ?? "") }
        cases += [("frame", "0,25"), ("frame", String(input.lastSeekTime(for: frameTool)!)),
                  ("extract", "flac"), ("extract", "wav"), ("mono", "right"),
                  ("reframe", "center"), ("voicesplit", "stereo"), ("mega", "mp3:small"), ("mega", "jpg:high")]
        if models {
            _ = try await Q.run("quant-mac-engine", ["--check", "voicesplit"])
            cases.append(("voicesplit", "three"))
        }
        var outputs = Set<URL>()
        for (id, option) in cases {
            if id == "voicesplit" && option != "stereo" && !models { continue }
            let files = try await job(id, option).export()
            precondition(files.count == (id == "voicesplit" ? (option == "three" ? 3 : 2) : 1))
            for output in files {
                precondition(outputs.insert(output).inserted, "Overwrote \(output)")
                let info = try await MediaInfo.probe(output)
                if output.pathExtension == "mp4" {
                    let metadata = try await tags(output)
                    precondition(metadata.isEmpty, "\(id) inherited source location or title")
                }
                switch id {
                case "frame": precondition(info.video?.codec_name == "png")
                case "gif": precondition(info.video?.codec_name == "gif")
                case "mute": precondition(info.audio == nil && info.video?.codec_name == "h264")
                case "mp4", "compress": precondition(info.video?.codec_name == "h264" && info.audio?.codec_name == "aac")
                case "mega": precondition(output.pathExtension == String(option.prefix { $0 != ":" }))
                case "reframe": precondition(info.video?.width == 1080 && info.video?.height == 1920)
                case "fit": precondition((Int(info.format?.size ?? "") ?? .max) <= Int(option)! * 1_000_000)
                case "turn": precondition(info.video?.width == 96 && info.video?.height == 160)
                case "vcrop": precondition(info.video?.width == 54 && info.video?.height == 96)
                case "vsize": precondition(info.video?.height == Int(option)!)
                case "repeat": precondition(abs((info.duration ?? 0) - 1.5 * Double(option)!) < 0.2)
                case "speed", "tempo": precondition(abs((info.duration ?? 0) - 1) < 0.2)
                case "mono": precondition(info.audio?.channels == 1)
                case "voicesplit": precondition(info.audio?.codec_name == "flac")
                case "extract": precondition(info.audio?.codec_name == (option == "wav" ? "pcm_s16le" : option))
                case "fps":
                    let fps = try await Q.run("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries",
                        "stream=r_frame_rate", "-of", "csv=p=0", output.path])
                    precondition(fps == "\(option)/1")
                default: precondition(info.audio?.codec_name == "mp3" && info.video == nil)
                }
            }
        }
        do {
            _ = try await job("frame", "10").export()
            fatalError("Out-of-range frame published")
        } catch { /* Expected */ }
        if models { try await cancelModelSplit(preset("voicesplit"), source: source, root: dir) }
        let after = try Data(contentsOf: source)
        precondition(after == original)
        print("Media passed (\(exports.count) presets, \(outputs.count) exports).")
        do {
            try await MediaContentTests(dir: dir, presets: catalog).run()
        } catch {
            print("Media content check failed. \(error.localizedDescription)")
            exit(1)
        }
    }
}

private extension MediaTests {
    static func tags(_ file: URL) async throws -> String {
        try await Q.run("ffprobe", ["-v", "error", "-show_entries", "format_tags=location,location-eng,title",
                                    "-of", "default=nw=1", file.path])
    }

    // ffprobe can report no chapters even with the original title still
    // embedded in a timed data track. Preserve a regular subtitle in the cut.
    static func chapterCut(_ source: URL, in folder: URL) async throws {
        let metadata = folder.appendingPathComponent("Metadata.txt")
        try Data(";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=1500\ntitle=TestChapterOnly\n".utf8)
            .write(to: metadata)
        let subtitles = folder.appendingPathComponent("Text.srt")
        try Data("1\n00:00:00,000 --> 00:00:01,400\nSubtitleFixture\n\n".utf8).write(to: subtitles)
        let input = folder.appendingPathComponent("Chaptered.mp4")
        _ = try await Q.run("ffmpeg", ["-v", "error", "-nostdin", "-i", source.path, "-i", subtitles.path,
                              "-f", "ffmetadata", "-i", metadata.path, "-map", "0:v:0", "-map", "0:a:0",
                              "-map", "1:s:0", "-map_chapters", "2", "-c", "copy", "-c:s", "mov_text", input.path])
        let raw = try Data(contentsOf: input)
        let title = Data("TestChapterOnly".utf8)
        precondition(raw.range(of: title) != nil)
        let clip = try await MediaCut(input)
        let trimmed = try await clip.export(0..<1_000, copy: true, to: folder)
        let tracks = try await MediaInfo.probe(trimmed).streams.compactMap(\.codec_type)
        let result = try Data(contentsOf: trimmed)
        precondition(tracks.sorted() == ["audio", "subtitle", "video"])
        precondition(result.range(of: title) == nil && result.range(of: Data("SubtitleFixture".utf8)) != nil)
    }

    static func libraryCuts(_ source: URL, in output: URL) async throws {
        let clip = try await MediaCut(source)
        let range = 250..<1_250
        precondition(clip.canCopy && clip.range(from: "0,25", to: "1.25") == range)
        precondition(clip.range(from: "0", to: "0.499") == nil && clip.range(from: "0", to: "2") == nil)
        precondition(clip.limits(last: false, opposite: "0,507") == 0...7)
        precondition(clip.limits(last: false, opposite: "0.5") == 0...0)
        precondition(clip.limits(last: true, opposite: "0.123") == 623...clip.duration)
        for invalid in ["", "0:", "99", "abc"] {
            precondition(clip.limits(last: true, opposite: invalid) == 500...clip.duration)
            precondition(clip.limits(last: false, opposite: invalid) == 0...(clip.duration - 500))
        }
        for end in stride(from: 500, through: clip.duration, by: 7) {
            let last = MediaCut.time(end)
            let first = MediaCut.time(clip.limits(last: false, opposite: last).upperBound)
            precondition(clip.range(from: first, to: last) == (end - 500)..<end)
            precondition(clip.limits(last: true, opposite: first).lowerBound == end)
        }
        let first = try await clip.export(range, copy: false, to: output)
        let info = try await MediaInfo.probe(first)
        precondition(info.video != nil && info.audio != nil && abs((info.duration ?? 0) - 1) < 0.05)
        let contents = try Data(contentsOf: first)
        let second = try await clip.export(range, copy: true, to: output)
        let rendered = try await tags(first), copied = try await tags(second)
        let language = try await Q.run("ffprobe", ["-v", "error", "-select_streams", "a:0",
                                      "-show_entries", "stream_tags=language", "-of", "default=nw=1", second.path])
        precondition(rendered.isEmpty && !copied.contains("22.1111"))
        precondition(copied.contains("Fixture") && language.contains("fra"), "Fast trim lost track labels")
        let savedAgain = try Data(contentsOf: first)
        precondition(first != second && contents == savedAgain)
        let modified = try await MediaCut(first)
        try contents.write(to: first, options: .atomic)
        do {
            _ = try await modified.export(0..<500, copy: false, to: output)
            preconditionFailure("Replaced video accepted")
        } catch is QError {}
        let stopped = Task { try await clip.export(range, copy: false, to: output) }
        stopped.cancel()
        do { _ = try await stopped.value; preconditionFailure("Cancelled cut completed") }
        catch is CancellationError {}
        let files = try FileManager.default.contentsOfDirectory(atPath: first.deletingLastPathComponent().path)
        precondition(files.count == 2)
        try await chapterCut(source, in: output)
    }

    // Every declared input must retain the converter table's output order,
    // whether it appears first or last in a batch.
    private static func converterChoices() throws {
        let rules = try MediaFormats.bundled.get()
        let groups = [rules.video, rules.audio, rules.image, rules.subtitle]
        let all = groups.flatMap(\.output)
        precondition(!all.isEmpty && Set(all).count == all.count)
        precondition(MediaFormats.choices(for: []) == all)
        precondition(MediaFormats.megaInput == groups.flatMap(\.input))
        var cases: [(url: URL, formats: [String])] = []
        for (index, group) in groups.enumerated() {
            for ext in group.input {
                let url = URL(fileURLWithPath: "/sample %03d." + ext.uppercased())
                precondition(MediaFormats.input(url).contains("-pattern_type") == rules.image2.contains(ext))
                // A video can also carry audio, images and subtitles.
                cases.append((url, index == 0 ? all : group.output))
            }
        }
        // The Mac picker rejects unknown files. Rust also uses its default
        // list for an unspecified format before the user has selected one.
        cases.append((URL(fileURLWithPath: "/unknown.unsupported"), []))
        for a in cases {
            precondition(MediaFormats.choices(for: [a.url]) == a.formats)
            for b in cases {
                let expected = a.formats.filter { b.formats.contains($0) }
                precondition(MediaFormats.choices(for: [a.url, b.url]) == expected,
                             "\(a.url.pathExtension) + \(b.url.pathExtension)")
            }
        }
    }

    static func hdrPreview(in dir: URL) async throws {
        for transfer in ["smpte2084", "arib-std-b67"] {
            let source = dir.appendingPathComponent("\(transfer).mp4")
            // Same neutral 10-bit signal. At code 509, PQ represents about
            // 100 nits. The two transfer functions must render differently.
            _ = try await Q.run("ffmpeg", [
                "-v", "error", "-nostdin", "-f", "lavfi", "-i",
                "color=black:s=64x48:r=2:d=1,format=yuv420p10le,geq=lum=509:cb=512:cr=512," +
                    "setparams=range=tv:colorspace=bt2020nc:color_trc=\(transfer):color_primaries=bt2020",
                "-c:v", "libx264", "-threads", "1", source.path
            ])
            let info = try await MediaInfo.probe(source)
            precondition(info.video?.hdr == true)
            let preview = MediaJob.Preview(source: source, kind: "frame", option: "0")
            guard let cg = try await preview.displayImage(hdr: true),
                  let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
                  let target = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                         space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw QError("Missing color preview.") }
            target.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let gray = Int(target.data!.load(as: UInt8.self))
            precondition((transfer == "smpte2084" ? 145...225 : 50...125).contains(gray), "\(transfer) gray \(gray)")
        }
    }

    static func categoryStaging(in root: URL) throws {
        let fm = FileManager.default
        let output = root.appendingPathComponent("Shared results", isDirectory: true)
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        let stage = try QExportStage(in: output)
        let raw = stage.workspace.appendingPathComponent("Videos", isDirectory: true)
        try fm.createDirectory(at: raw, withIntermediateDirectories: false)
        let result = raw.appendingPathComponent("clip.mp4")
        let bytes = Data("complete".utf8)
        try bytes.write(to: result)
        let scratch = try fm.attributesOfItem(atPath: stage.workspace.path)
        precondition((scratch[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let files = try fm.contentsOfDirectory(atPath: output.path)
        precondition(files.isEmpty)

        let videos = output.appendingPathComponent("Videos", isDirectory: true)
        let dest = videos.appendingPathComponent("clip.mp4")
        let other = root.appendingPathComponent("Other", isDirectory: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: videos, withDestinationURL: other)
        precondition((try? stage.publishInCategory(result, to: dest)) == nil)
        let escaped = try fm.contentsOfDirectory(atPath: other.path)
        precondition(escaped.isEmpty)
        try fm.removeItem(at: videos)
        let wrong = output.appendingPathComponent("Documents/clip.mp4")
        precondition((try? stage.publishInCategory(result, to: wrong)) == nil)

        _ = try stage.publishInCategory(result, to: dest)
        try Data("later".utf8).write(to: result)
        precondition((try? stage.publishInCategory(result, to: dest)) == nil)
        let saved = try Data(contentsOf: dest)
        precondition(saved == bytes)

        try fm.moveItem(at: output, to: root.appendingPathComponent("Moved results"))
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        precondition((try? stage.publishInCategory(result, to: dest)) == nil)
        let replacement = try fm.contentsOfDirectory(atPath: output.path)
        precondition(replacement.isEmpty)
    }

    static func engineOutput(in dir: URL) throws {
        let root = dir.appendingPathComponent("Engine paths", isDirectory: true)
        let category = root.appendingPathComponent("Images", isDirectory: true)
        let file = category.appendingPathComponent("  Über \"😀\" & newline\n.png")
        let empty = category.appendingPathComponent("empty.png")
        let link = category.appendingPathComponent("link")
        let other = dir.appendingPathComponent("Outside")
        let linked = root.appendingPathComponent("Linked")
        let fm = FileManager.default
        try fm.createDirectory(at: category, withIntermediateDirectories: true)
        try Data([1]).write(to: file)
        try Data().write(to: empty)
        try Data([2]).write(to: other)
        try fm.createSymbolicLink(at: link, withDestinationURL: other)
        try fm.createSymbolicLink(at: linked, withDestinationURL: dir)
        func reply(_ paths: [String]) throws -> String {
            String(decoding: try JSONEncoder().encode(paths), as: UTF8.self)
        }
        let one = try QEngine.files(reply([file.path]), in: root, count: 1)
        precondition(one.map(\.path) == [file.path])
        for bad in [other.path, link.path, empty.path, linked.appendingPathComponent("Outside").path,
                    category.path, "relative.png", file.path + "\0", dir.path + "/missing.png"] {
            let result = try? QEngine.files(reply([bad]), in: root, count: 1)
            precondition(result == nil)
        }
        precondition((try? QEngine.files("[]", in: root, count: 1)) == nil)
        precondition((try? QEngine.files("not a result", in: root, count: 1)) == nil)
        precondition((try? QEngine.files(reply([file.path, file.path]), in: root, count: 2)) == nil)
    }

    // Stop a real local model helper after it creates its nested output folder.
    // Nothing from the interrupted helper may appear in the final Audio folder.
    static func cancelModelSplit(_ preset: MacTool, source: URL, root: URL) async throws {
        let fm = FileManager.default
        let output = root.appendingPathComponent("Interrupted model", isDirectory: true)
        let audio = output.appendingPathComponent("Audio", isDirectory: true)
        let job = MediaJob(tool: preset, source: source, value: "two", output: output)
        let stage = try job.stage(folder: "Audio")
        let task = Task { try await job.split(three: false, stage: stage) }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(20)
        var started = false
        while ContinuousClock.now < deadline {
            started = fm.fileExists(atPath: stage.workspace.appendingPathComponent("Audio").path)
            if started { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        var cancelled = false
        do { _ = try await task.value } catch is CancellationError { cancelled = true }
        guard started && cancelled else { throw QError("The model helper did not cancel during staging.") }
        let remaining = try fm.subpathsOfDirectory(atPath: audio.path)
        guard remaining.isEmpty else { throw QError("Cancelled model split left staged or published files.") }
        print("Cancelled model split during staging. No partial files remained.")
    }

    // A model helper writes into a nested private Audio folder. Verify the
    // response before publishing and reject paths outside that folder.
    static func splitStaging(in root: URL) throws {
        let fm = FileManager.default
        let destination = root.appendingPathComponent("Split destination", isDirectory: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let stage = try QExportStage(in: destination)
        let scratch = stage.workspace
        let nested = scratch.appendingPathComponent("Audio", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let files = ["Voice", "Music", "Effects"].map { nested.appendingPathComponent("Track - \($0).flac") }
        for file in files { try Data(file.lastPathComponent.utf8).write(to: file) }
        let outside = root.appendingPathComponent("Outside.flac")
        try Data("outside".utf8).write(to: outside)
        let link = nested.appendingPathComponent("Track - Background.flac")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        for invalid in [[files[0]], [files[0], files[0]], [files[0], outside], [files[0], link]] {
            do {
                _ = try MediaJob.publishSplit(invalid, three: false, stage: stage)
                throw QError("An invalid helper result was accepted.")
            } catch let error as QError {
                precondition(error.message == "The voice split did not create all expected files.")
            }
        }
        do {
            _ = try MediaJob.publishSplit([files[1], files[0], files[2]], three: true,
                                          stage: stage)
            throw QError("An incorrectly ordered helper result was accepted.")
        } catch let error as QError {
            precondition(error.message == "The voice split did not create all expected files.")
        }
        let other = try QExportStage(in: destination)
        try fm.createSymbolicLink(at: other.workspace.appendingPathComponent("Audio"), withDestinationURL: nested)
        do {
            _ = try MediaJob.publishSplit(files, three: true, stage: other)
            throw QError("A linked staging folder was accepted.")
        } catch let error as QError {
            precondition(error.message == "The voice split did not create all expected files.")
        }
        let published = try MediaJob.publishSplit(files, three: true, stage: stage)
        precondition(published.map(\.lastPathComponent) == ["Track - Voice.flac", "Track - Music.flac", "Track - Effects.flac"])
        for (index, file) in published.enumerated() {
            let contents = try Data(contentsOf: file)
            precondition(contents == Data(files[index].lastPathComponent.utf8))
        }
        // A dangling destination link is also a collision. Never write to
        // its target. The copy receives the next available suffix.
        let dangling = destination.appendingPathComponent("Track - Voice (2).flac")
        let missing = root.appendingPathComponent("should not exist")
        try fm.createSymbolicLink(at: dangling, withDestinationURL: missing)
        for file in files { try Data([2]).write(to: file) }
        let repeated = try MediaJob.publishSplit(files, three: true, stage: stage)
        precondition(repeated.map(\.lastPathComponent) == [
            "Track - Voice (3).flac", "Track - Music (2).flac", "Track - Effects (2).flac"
        ])
        precondition(!fm.fileExists(atPath: missing.path))
        let actualTarget = try fm.destinationOfSymbolicLink(atPath: dangling.path)
        precondition(actualTarget == missing.path)

        // The user renames their output folder and an empty replacement
        // appears while the helper is running.
        for file in files { try Data([3]).write(to: file) }
        let moved = root.appendingPathComponent("Moved")
        try fm.moveItem(at: destination, to: moved)
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        precondition((try? MediaJob.publishSplit(files, three: true, stage: stage)) == nil)
        let contents = try fm.contentsOfDirectory(atPath: destination.path)
        precondition(contents.isEmpty && files.allSatisfy { fm.fileExists(atPath: $0.path) })
        let untouched = try Data(contentsOf: outside)
        precondition(untouched == Data("outside".utf8))
    }

    // Exercise failures between publication moves without an encoder or real user files.
    static func partialPublication(in root: URL) async throws {
        func expect(_ file: URL, _ text: String) throws {
            let actual = try Data(contentsOf: file)
            precondition(actual == Data(text.utf8))
        }
        let fm = FileManager.default
        let source = root.appendingPathComponent("Track.wav")
        let destination = root.appendingPathComponent("Published")
        let staging = root.appendingPathComponent("Staged")
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        let first = staging.appendingPathComponent("first")
        let second = staging.appendingPathComponent("second")
        let existing = destination.appendingPathComponent("Track - Dialogue.flac")
        try Data("existing".utf8).write(to: existing)
        try Data("dialogue".utf8).write(to: first)
        try Data("background".utf8).write(to: second)
        var moves = 0
        do {
            _ = try MediaJob.publish([first, second], names: ["Dialogue", "Background"],
                                     source: source, directory: destination, ext: "flac") { from, to in
                if moves == 1 { throw QError("Injected publication failure.") }
                try fm.moveItem(at: from, to: to)
                moves += 1
            }
            throw QError("The injected publication failure was ignored.")
        } catch let partial as MediaPartialExport {
            precondition(partial.files.count == 1 && partial.total == 2 && !partial.cancelled)
            precondition(partial.files[0].lastPathComponent == "Track - Dialogue (2).flac")
            precondition(partial.localizedDescription.contains("Saved 1 of 2"))
            try expect(partial.files[0], "dialogue")
        }
        try expect(existing, "existing")
        try expect(second, "background")

        let cancelledFirst = staging.appendingPathComponent("cancel-first")
        let cancelledSecond = staging.appendingPathComponent("cancel-second")
        try Data("first".utf8).write(to: cancelledFirst)
        try Data("second".utf8).write(to: cancelledSecond)
        let task = Task {
            try MediaJob.publish([cancelledFirst, cancelledSecond], names: ["First", "Second"],
                                 source: source, directory: destination, ext: "flac") { from, to in
                try fm.moveItem(at: from, to: to)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await task.value
            throw QError("Cancellation between publication moves was ignored.")
        } catch let partial as MediaPartialExport {
            precondition(partial.cancelled && partial.files.count == 1 && partial.total == 2)
            precondition(partial.localizedDescription.contains("Cancelled after saving 1 of 2"))
            try expect(partial.files[0], "first")
        }
        try expect(cancelledSecond, "second")
        try expect(existing, "existing")
    }
}

// Inspect decoded pixels and samples independently of the export command. All media is
// generated locally from test colors, seeded noise and silence. No device input is used.
private struct MediaContentTests {
    let dir: URL
    let presets: [MacTool]
    var card: URL { dir.appendingPathComponent("Color card 24 fps.mkv") }
    var output: URL { dir.appendingPathComponent("Content checks") }
    var subtitles: URL { dir.appendingPathComponent("Grüße.srt") }

    func run() async throws {
        try await makeCard()
        try await literalFiles()
        try await video()
        try await nonSquarePixels()
        try await variableRate()
        try await sound()
        try await pauses()
        try await dialogue()
        try await batch()
        try await cancellation()
    }

    func require(_ success: Bool, _ why: String) throws {
        if !success { throw QError(verbatim: why) }
    }

    @discardableResult func ff(_ args: [String]) async throws -> String {
        try await Q.run("ffmpeg", ["-v", "error", "-nostdin", "-n"] + args)
    }

    func job(_ id: String, _ option: String, _ source: URL? = nil, to folder: URL? = nil) -> MediaJob {
        MediaJob(tool: presets.first { $0.id == id }!, source: source ?? card, value: option, output: folder ?? output)
    }

    func export(_ id: String, _ option: String, _ source: URL? = nil) async throws -> URL {
        let files = try await job(id, option, source).export()
        try require(files.count == 1, "\(id) expected a single export")
        return files[0]
    }

    func expectFailure(_ task: MediaJob, containing message: String? = nil) async throws {
        do { _ = try await task.export() }
        catch {
            if let message {
                try require(error.localizedDescription.localizedCaseInsensitiveContains(message),
                            "Unexpected \(task.tool.id) failure. \(error.localizedDescription)")
            }
            return
        }
        throw QError("\(task.tool.id) unexpectedly succeeded on \(task.source.lastPathComponent)")
    }

    // The card has four colored quadrants, magenta sides, a center marker that flips from
    // yellow to cyan after 2 seconds and a noisy strip to exercise video compression.
    // The first audio track has low-frequency noise on the left and narrow-band noise
    // around 1,700 Hz on the right. The second track is silent.
    func makeCard() async throws {
        let pixels = [
            "testsrc2=s=160x96:r=24:d=4", "noise=alls=80:allf=t:all_seed=15",
            "drawbox=x=0:y=0:w=160:h=82:color=magenta:t=fill",
            "drawbox=x=20:y=0:w=60:h=48:color=red:t=fill", "drawbox=x=80:y=0:w=60:h=48:color=lime:t=fill",
            "drawbox=x=20:y=48:w=60:h=34:color=blue:t=fill", "drawbox=x=80:y=48:w=60:h=34:color=white:t=fill",
            "drawbox=x=60:y=32:w=40:h=32:color=yellow:t=fill",
            "drawbox=x=60:y=32:w=40:h=32:color=cyan:t=fill:enable='gte(t,2)'"
        ].joined(separator: ",")
        let noise = "anoisesrc=color=white:sample_rate=48000:duration=4"
        let band = "bandpass=f=1700:width_type=h:w=120"
        try await ff([
            "-f", "lavfi", "-i", pixels,
            "-f", "lavfi", "-i", "\(noise):seed=714:amplitude=0.25,lowpass=f=58,lowpass=f=58,volume=3",
            "-f", "lavfi", "-i", "\(noise):seed=836:amplitude=0.20,\(band),\(band)",
            "-f", "lavfi", "-i", "anullsrc=channel_layout=mono:sample_rate=48000:duration=4",
            "-filter_complex", "[1:a][2:a]amerge=inputs=2[stereo]", "-map", "0:v", "-map", "[stereo]", "-map", "3:a",
            "-c:v", "ffv1", "-c:a", "pcm_s16le", card.path
        ])
        try "1\n00:00:00,125 --> 00:00:01,875\nGrüße 24\n".write(to: subtitles, atomically: true, encoding: .utf8)
    }

    func decode(_ file: URL, _ options: [String]) async throws -> Data {
        let raw = dir.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: raw) }
        try await ff(["-i", file.path] + options + [raw.path])
        return try Data(contentsOf: raw)
    }

    struct Pixels {
        let bytes: Data
        let stride = 16 * 10 * 3
        var frames: Int { bytes.count / stride }

        func near(_ rgb: Int, at index: Int, x: Int = 8, y: Int = 5) -> Bool {
            guard index < frames else { return false }
            let first = index * stride + (y * 16 + x) * 3
            return (0...2).allSatisfy { abs(Int(bytes[first + $0]) - ((rgb >> (16 - 8 * $0)) & 255)) < 80 }
        }

        var markerChanges: Bool {
            frames > 1 && near(0xffff00, at: 0) && near(0x00ffff, at: frames - 1)
        }
    }

    func pixels(_ file: URL) async throws -> Pixels {
        let data = try await decode(file, ["-map", "0:V:0", "-vf", "scale=16:10:flags=area", "-fps_mode", "passthrough",
                                           "-pix_fmt", "rgb24", "-f", "rawvideo"])
        try require(!data.isEmpty, "Missing pixels for \(file.lastPathComponent)")
        return Pixels(bytes: data)
    }

    func size(_ file: URL) throws -> Int {
        try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    }

    func literalFiles() async throws {
        let selected = dir.appendingPathComponent("Photo %03d.png")
        let neighbor = dir.appendingPathComponent("Photo 001.png")
        for (file, color) in [(selected, "red:s=34x28"), (neighbor, "blue:s=66x32")] {
            try await ff(["-f", "lavfi", "-i", "color=\(color)", "-frames:v", "1", "-update", "1", file.path])
        }
        let info = try await MediaInfo.probe(selected)
        try require(info.video?.width == 34 && info.video?.height == 28, "Probed a numbered neighbor")
        let preview = dir.appendingPathComponent("Single file preview.jpg")
        try await job("mega", "jpg:normal", selected).preview!.image().write(to: preview)
        let thumb = try await pixels(preview)
        // Verify the output with an unambiguous name, independently of the input handling.
        let result = try await export("mega", "jpg:normal", selected)
        let saved = dir.appendingPathComponent("Single file result.jpg")
        try FileManager.default.copyItem(at: result, to: saved)
        let jpeg = try await pixels(saved)
        try require(thumb.near(0xff0000, at: 0) && jpeg.near(0xff0000, at: 0),
                    "Preview or export substituted a numbered neighbor")
        let webP = try await export("mega", "webp:normal", selected)
        try require(webP.lastPathComponent.contains("%03d"), "WebP export expanded a literal sequence number")
        let copied = dir.appendingPathComponent("Single file result.webp")
        try FileManager.default.copyItem(at: webP, to: copied)
        let decoded = try await pixels(copied)
        try require(decoded.frames == 1 && decoded.near(0xff0000, at: 0),
                    "WebP export did not preserve the selected frame")
    }

    // Check the preview against the actual exported pixels. This catches changes
    // to either filter implementation without duplicating their expressions.
    func previewMatches(_ id: String, _ option: String, exported: Pixels) async throws {
        guard let request = job(id, option).preview else { throw QError("Missing preview.") }
        let file = dir.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        try await request.image().write(to: file)
        let thumb = try await pixels(file)
        try require(thumb.frames == 1 && exported.frames > 0, "Missing preview or export frame")
        let error = zip(thumb.bytes, exported.bytes.prefix(thumb.stride)).reduce(0.0) {
            $0 + Double(abs(Int($1.0) - Int($1.1)))
        } / Double(thumb.stride)
        try require(error < 22, "\(id) \(option) preview differs from the export (RGB error \(error))")
    }

    func nonSquarePixels() async throws {
        // 320 coded columns represent a 16:9 picture. The square window
        // starts near column 70 and the portrait window near column 109.
        let input = dir.appendingPathComponent("Wide pixels.mp4")
        try await ff(["-f", "lavfi", "-i", "color=blue:s=320x240:r=8:d=0.5",
                      "-vf", "drawbox=x=70:y=0:w=180:h=240:c=red:t=fill," +
                      "drawbox=x=110:y=0:w=100:h=240:c=white:t=fill,setsar=4/3",
                      "-c:v", "libx264", input.path])
        let details = try await MediaInfo.probe(input)
        try require(details.summary.contains("320 × 240 (16∶9)"), "Missing display aspect ratio")
        let square = try await export("vcrop", "square", input)
        let squareInfo = try await MediaInfo.probe(square)
        let squarePixels = try await pixels(square)
        try require(squareInfo.summary.contains("180 × 240 (1∶1)") &&
                    squarePixels.near(0xff0000, at: 0, x: 0), "Crop ignored the display aspect ratio")
        let portrait = try await pixels(export("reframe", "center", input))
        try require(portrait.near(0xffffff, at: 0, x: 0), "Reframe stretched the wrong source area")

        for (id, option) in [("frame", "0"), ("gif", "3"), ("mega", "gif:normal")] {
            let result = try await MediaInfo.probe(export(id, option, input))
            try require(result.video?.width == 427 && result.video?.height == 240,
                        "\(id) needs a square-pixel 16:9 output")
        }
        let turned = dir.appendingPathComponent("Preview.jpg")
        try await job("turn", "right", input).preview!.image().write(to: turned)
        let preview = try await MediaInfo.probe(turned)
        try require((121...122).contains(preview.video?.width ?? 0) && preview.video?.height == 216,
                    "Rotated thumbnail is stretched")
    }

    func video() async throws {
        let first = try await pixels(export("frame", "0"))
        let second = try await pixels(export("frame", "2,25"))
        try require(first.near(0xffff00, at: 0) && second.near(0x00ffff, at: 0), "PNG seek did not change frames")
        let gif = try await pixels(export("gif", "3"))
        try require(gif.frames == 36 && gif.markerChanges, "The GIF should contain 36 changing frames")
        let muted = try await export("mute", "")
        let mutedInfo = try await MediaInfo.probe(muted)
        let silent = try await pixels(muted)
        try require(silent.frames == 96 && silent.markerChanges && mutedInfo.audio == nil, "Mute changed video or retained audio")
        try await expectFailure(job("extract", "wav", muted))
        let low = try await export("compress", "23")
        let high = try await export("compress", "33")
        let compressed = try await pixels(high)
        try require(try size(high) < size(low) && compressed.markerChanges, "High compression should reduce bytes and retain content")
        let converted = try await export("mp4", "")
        let mp4 = try await MediaInfo.probe(converted)
        let convertedFrames = try await pixels(converted)
        try require(mp4.video?.codec_name == "h264" && mp4.audio?.codec_name == "aac" &&
                    convertedFrames.markerChanges, "MKV did not become H.264 + AAC")
        let scaled = try await export("vsize", "480")
        let resized = try await MediaInfo.probe(scaled)
        let scaledFrames = try await pixels(scaled)
        try require(resized.video?.width == 800 && resized.video?.height == 480 && scaledFrames.markerChanges,
                    "Aspect ratio or marker lost when resizing")
        let crop = try await export("vcrop", "square")
        let cropInfo = try await MediaInfo.probe(crop)
        let cropped = try await pixels(crop)
        try await previewMatches("vcrop", "square", exported: cropped)
        for option in ["wide", "tall", "post"] {
            let result = try await pixels(export("vcrop", option))
            try await previewMatches("vcrop", option, exported: result)
        }
        try require(cropInfo.video?.width == 96 && cropInfo.video?.height == 96 && cropped.markerChanges &&
                    first.near(0xff00ff, at: 0, x: 0, y: 2) && cropped.near(0xff0000, at: 0, x: 0, y: 2),
                    "Square crop did not remove the magenta border")
        for (option, topLeft, bottomLeft) in [("left", 0x00ff00, 0xff0000), ("mirror", 0x00ff00, 0xffffff),
                                              ("half", 0xffffff, 0x00ff00), ("right", 0x0000ff, 0xffffff)] {
            let rotated = try await pixels(export("turn", option))
            try await previewMatches("turn", option, exported: rotated)
            try require(rotated.near(topLeft, at: 0, x: 4, y: 2) && rotated.near(bottomLeft, at: 0, x: 4, y: 7),
                        "Unexpected \(option) rotation or reflection")
        }
        let fps = try await pixels(export("fps", "50"))
        try require(fps.frames == 200 && fps.near(0xffff00, at: 99) && fps.near(0x00ffff, at: 100), "50 fps timeline changed")
        let loop = try await pixels(export("repeat", "3"))
        try require(loop.frames == 288 && [0, 96, 192].allSatisfy {
            loop.near(0xffff00, at: $0 + 5) && loop.near(0x00ffff, at: $0 + 60)
        }, "Three complete repetitions expected")
        let slowFile = try await export("speed", "half")
        let slow = try await pixels(slowFile)
        let slowInfo = try await MediaInfo.probe(slowFile)
        try require(abs((slowInfo.duration ?? 0) - 8) < 0.1 && slow.near(0xffff00, at: slow.frames / 3) &&
                    slow.near(0x00ffff, at: slow.frames * 2 / 3) && slowInfo.audio != nil, "Slow video or audio timing changed")
        let fit = try await export("fit", "1")
        let fitInfo = try await MediaInfo.probe(fit)
        let fitFrames = try await pixels(fit)
        try require(try size(card) > 1_000_000 && size(fit) <= 1_000_000 && fitFrames.frames == 96 &&
                    fitFrames.markerChanges && fitInfo.audio != nil, "Fit exceeded its byte limit or truncated content")
        print("Fit \(try size(card)) → \(try size(fit)) bytes.")
        print("Video 96 frames, GIF \(gif.frames), 50 fps \(fps.frames), loop \(loop.frames), CRF 23/33 \(try size(low))/\(try size(high)) bytes.")
        try await motion()
    }

    func motion() async throws {
        // A white target moves up and down along the right edge, outside the center crop.
        let file = dir.appendingPathComponent("Moving target.mp4")
        let box = "drawbox=x=250:w=42:h=56:color=white:t=fill"
        let pattern = "color=black:s=320x180:r=8:d=3,\(box):y=16:enable='lt(mod(t,1),0.5)',\(box):y=104:enable='gte(mod(t,1),0.5)'"
        // A larger second angle is flagged as default. Motion analysis
        // must still follow the track that will actually be exported.
        try await ff(["-f", "lavfi", "-i", pattern, "-f", "lavfi", "-i", "color=black:s=360x200:r=8:d=3",
                      "-map", "0:v", "-map", "1:v", "-disposition:v:0", "0", "-disposition:v:1", "default",
                      "-c:v", "libx264", file.path])
        let fixed = try await pixels(export("reframe", "center", file))
        try require(fixed.frames == 24 && fixed.bytes.allSatisfy { $0 < 16 }, "Center crop moved")
        let tracked = try await pixels(export("reframe", "auto", file))
        try require(tracked.frames == 24 && tracked.bytes.prefix(tracked.stride).allSatisfy { $0 < 16 } &&
                    tracked.bytes.suffix(tracked.stride).contains { $0 > 190 }, "Automatic framing did not follow motion")
    }

    func variableRate() async throws {
        let file = dir.appendingPathComponent("Variable frame rate.mp4")
        try await ff(["-f", "lavfi", "-i", "color=red:s=160x96:r=30:duration=1",
                      "-f", "lavfi", "-i", "color=blue:s=160x96:r=2:duration=2",
                      "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0[v]", "-map", "[v]", "-fps_mode", "vfr",
                      "-c:v", "libx264", "-bf", "0", file.path])
        let input = try await MediaInfo.probe(file)
        let frameTool = presets.first { $0.id == "frame" }!
        try require(input.video?.variableRate == true && input.lastSeekTime(for: frameTool) == 2.99, "Incorrect VFR seek limit")
        for (time, color) in [("0.99", 0xff0000), ("1.00", 0x0000ff), ("2.99", 0x0000ff)] {
            let command = job("frame", time, file)
            let preview = dir.appendingPathComponent("preview-\(time).jpg")
            let jpeg = try await command.preview!.image()
            try jpeg.write(to: preview)
            let thumb = try await pixels(preview)
            let still = try await pixels(export("frame", time, file))
            try require(thumb.near(color, at: 0) && still.near(color, at: 0), "Wrong held frame at \(time) s")
        }
        try await expectFailure(job("frame", "3", file))
        var conversions = [("mp4", "", 3.0), ("mute", "", 3.0), ("turn", "left", 3.0),
                           ("mega", "mp4:high", 3.0), ("mega", "ts:normal", 3.0), ("mega", "flv:small", 3.0),
                           ("speed", "double", 1.5), ("speed", "half", 6.0), ("reframe", "center", 3.0)]
        conversions.append(("fit", "1", 3.0))
        for (id, option, length) in conversions {
            let converted = try await export(id, option, file)
            let info = try await MediaInfo.probe(converted)
            let frames = try await pixels(converted)
            try require(abs((info.duration ?? 0) - length) < 0.05 && frames.near(0xff0000, at: 0) &&
                        frames.near(0x0000ff, at: frames.frames - 1), "\(id) \(option) lost the final held frame")
        }
        for ext in ["ts", "flv"] {
            let transport = dir.appendingPathComponent("First GOP.\(ext)")
            try await ff(["-i", card.path, "-map", "0:V:0", "-an", "-c:v", "libx264", "-g", "120", transport.path])
            for (time, color) in [("0", 0xffff00), ("0.5", 0xffff00), ("2.75", 0x00ffff)] {
                let preview = dir.appendingPathComponent("Preview \(ext) \(time).jpg")
                guard let request = job("frame", time, transport).preview else { throw QError("Missing frame preview.") }
                try await request.image().write(to: preview)
                let thumb = try await pixels(preview)
                let still = try await pixels(export("frame", time, transport))
                try require(thumb.near(color, at: 0) && still.near(color, at: 0),
                            "Preview or export skipped the first \(ext) group of pictures at \(time)")
            }
        }
        // A transport seek can jump to a later group (blue) or to EOF.
        // The frame at 6.27 seconds is red in either stream.
        for interval in [168, 250] {
            let clip = dir.appendingPathComponent("Long group \(interval).ts")
            try await ff(["-f", "lavfi", "-i", "color=red:s=160x96:r=24:d=9",
                          "-vf", "drawbox=color=blue:t=fill:enable='gte(t,7)'",
                          "-c:v", "libx264", "-g", String(interval), "-sc_threshold", "0", clip.path])
            let still = try await pixels(export("frame", "6.27", clip))
            let thumbnail = dir.appendingPathComponent("Long group \(interval).jpg")
            try await job("frame", "6.27", clip).preview!.image().write(to: thumbnail)
            let preview = try await pixels(thumbnail)
            try require(still.near(0xff0000, at: 0) && preview.near(0xff0000, at: 0),
                        "Frame seek skipped past the selected group in a transport stream")
        }
        for ext in ["mp4", "mkv"] {
            let delayed = dir.appendingPathComponent("Picture shorter than sound.\(ext)")
            try await ff(["-itsoffset", "1.5", "-f", "lavfi", "-i", "color=blue:s=160x96:r=24:d=1.5",
                          "-f", "lavfi", "-i", "anullsrc=channel_layout=mono:sample_rate=48000:duration=4",
                          "-c:v", "libx264", "-c:a", ext == "mp4" ? "aac" : "pcm_s16le", delayed.path])
            let probe = try await MediaInfo.probe(delayed)
            try require(probe.lastSeekTime(for: frameTool) == 2.99, "Incorrect \(ext) end time for a delayed video track")
            let clip = try await MediaCut(delayed)
            let selection = 0..<clip.duration
            for gap in [0..<1500, 3000..<clip.duration] {
                for copy in [false, true] {
                    do {
                        _ = try await clip.export(gap, copy: copy, to: dir)
                        preconditionFailure("An audio-only gap was saved as a video")
                    } catch let error as QError {
                        try require(error.message == String(localized: "This part of the file has no video. Move the start or end time."),
                                    "An audio-only selection should be rejected before encoding")
                    }
                }
            }
            guard let last = clip.preview(selection, last: true) else { throw QError("Missing video preview") }
            let lastImage = try await last.displayImage(hdr: false)
            let lastPNG = try await last.displayImage(hdr: true)
            try require(clip.duration >= 3500 && last.option == "2.999" && last.endFallback == "2.998"
                        && lastImage != nil && lastPNG != nil,
                        "Library must decode the last picture and retain the audio tail")
            try require(clip.preview(selection, last: false)?.endFallback == nil &&
                        clip.preview(1500..<2750, last: true)?.endFallback == nil &&
                        clip.preview(2999..<3500, last: true)?.endFallback == nil,
                        "A preview cannot move before the selection or retry an interior picture")
            try require(clip.preview(1500..<2750, last: true)?.option == "2.749" &&
                        clip.preview(500..<1000, last: false) == nil &&
                        clip.preview(3000..<clip.duration, last: true) == nil,
                        "Library must not show a picture outside the selection")
            let still = try await pixels(export("frame", "2.99", delayed))
            try require(still.near(0x0000ff, at: 0), "Cannot export the last displayed frame of \(ext)")
        }
        print("VFR 30 → 2 fps, exact color at 0.99/1/2.99 s, lengths 3/1.5/6 s.")
    }
}

private extension MediaContentTests {
    func samples(_ file: URL) async throws -> [Float] {
        let data = try await decode(file, ["-map", "0:a:0", "-vn", "-ar", "48000", "-f", "f32le"])
        try require(!data.isEmpty && data.count.isMultiple(of: 4), "No audio samples in \(file.lastPathComponent)")
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    func channel(_ stereo: [Float], _ index: Int) -> [Float] {
        stride(from: index, to: stereo.count, by: 2).map { stereo[$0] }
    }

    func rms(_ values: [Float], _ window: Range<Int>? = nil) -> Double {
        let range = window ?? values.indices
        let energy = values[range].reduce(0.0) { $0 + Double($1) * Double($1) }
        return sqrt(energy / Double(range.count))
    }

    func correlation(_ reference: [Float], _ measured: [Float]) -> Double {
        let count = min(reference.count, measured.count)
        var product = 0.0
        for i in 0..<count { product += Double(reference[i]) * Double(measured[i]) }
        return product / Double(count) / rms(reference, 0..<count) / rms(measured, 0..<count)
    }

    // Narrow-band random noise has a stable zero-crossing rate, even after time stretching.
    func crossingRate(_ samples: [Float]) -> Double {
        var changes = 0
        for i in 1..<samples.count where (samples[i - 1] > 0) != (samples[i] > 0) { changes += 1 }
        return Double(changes) * 24_000 / Double(samples.count)
    }

    func sound() async throws {
        let input = try await samples(card)
        let left = channel(input, 0)
        let right = channel(input, 1)
        try require(input.count == 384_000 && crossingRate(left) < 100 && crossingRate(right) > 1600,
                    "Bad reference channels")
        for ext in ["wav", "flac"] {
            let extracted = try await samples(export("extract", ext))
            try require(extracted == input, "\(ext) was not a lossless extraction of track 1")
        }
        let narrow = dir.appendingPathComponent("Low rate mono.wav")
        try await ff(["-f", "lavfi", "-i", "anoisesrc=color=white:sample_rate=8000:duration=2:seed=4:amplitude=0.25",
                      narrow.path])
        let reference = try await samples(narrow)
        try require(reference.count == 96_000, "Bad reference length for 8 kHz mono input")
        for (id, option) in [("volume", "100"), ("extract", "mp3")] {
            let decoded = try await samples(export(id, option, narrow))
            try require(decoded.count == reference.count && correlation(reference, decoded) > 0.95,
                        "\(id) shifted or extended an 8 kHz mono track")
        }

        // Four MP3 frames can score as highly as raw H.263 in FFmpeg's probe.
        // Reopen the result through both the app's inspector and the export engine.
        let short = dir.appendingPathComponent("Short impulse.wav")
        let wave = #"min(1\,min(100*t\,100*(0.05-t)))*(1-4*abs(mod(t*125\,1)-0.5))"#
        try await ff(["-f", "lavfi", "-i", "aevalsrc=0.18*\(wave)|0.10*\(wave):s=48000:d=0.05",
                      "-c:a", "pcm_f32le", short.path])
        let mp3 = try await export("extract", "mp3", short)
        let info = try await MediaInfo.probe(mp3)
        try require(info.audio?.codec_name == "mp3" && info.video == nil, "Short MP3 was misidentified")
        let roundTrip = try await samples(export("extract", "wav", mp3))
        let original = try await samples(short)
        try require(roundTrip.count == 4800 && correlation(original, roundTrip) > 0.97,
                    "Short MP3 did not preserve the pulse and its length")
        for (option, reference) in [("left", left), ("right", right), ("mix", zip(left, right).map(+))] {
            let mono = try await samples(export("mono", option))
            try require(mono.count == left.count && correlation(reference, mono) > 0.96, "Wrong mono channel \(option)")
        }
        let reduced = try await samples(export("volume", "25"))
        let boosted = try await samples(export("volume", "200"))
        for (audio, gain) in [(reduced, 0.25), (boosted, 2.0)] {
            try require(abs(rms(audio) / rms(input) - gain) < 0.04 && audio.count == input.count &&
                        correlation(right, channel(audio, 1)) > 0.95, "Volume \(gain) changed timing or level")
        }
        let bass = try await samples(export("bass", "9"))
        let lowGain = rms(channel(bass, 0)) / rms(left)
        let highGain = rms(channel(bass, 1)) / rms(right)
        try require(bass.count == input.count && lowGain > 2.3 && abs(highGain - 1) < 0.1 &&
                    correlation(right, channel(bass, 1)) > 0.95, "Bass filter timing or crossover is wrong")
        let fade = try await samples(export("fade", "1"))
        let start = 0..<9_600, middle = 43_200..<52_800, end = 120_000..<180_000
        try require(fade.count == input.count && rms(fade, start) < 0.12 * rms(input, start) &&
                    abs(rms(fade, middle) / rms(input, middle) - 0.5) < 0.1 &&
                    abs(rms(fade, end) / rms(input, end) - 1) < 0.08, "One-second fade envelope is wrong")
        let tempo = try await samples(export("tempo", "half"))
        let shifted = crossingRate(channel(tempo, 1))
        try require(abs(Double(tempo.count) / 96_000 - 8) < 0.15 && abs(shifted - crossingRate(right)) < 100,
                    "Half-speed audio changed pitch or duration")
        let normalized = try await export("normalize", "19")
        let meter = try await ff(["-i", normalized.path, "-af",
            "ebur128=metadata=1,ametadata=mode=print:key=lavfi.r128.I:file=-", "-f", "null", "-"])
        let lufs = Double(meter.split(separator: "=").last ?? "") ?? .nan
        try require(abs(lufs + 19) < 1, "Integrated level \(lufs) LUFS, expected −19")
        // A non-finite integrated reading used to turn two seconds of nearly
        // inaudible noise into a full-level output, even at the quietest target.
        let floor = dir.appendingPathComponent("Noise floor.wav")
        let skipped = dir.appendingPathComponent("No measurable loudness")
        try await ff(["-f", "lavfi", "-i", "anoisesrc=seed=715:duration=2:sample_rate=48000:amplitude=0.00003",
                      "-c:a", "pcm_f32le", floor.path])
        for source in [floor, short] {
            try await expectFailure(job("normalize", "19", source, to: skipped), containing: "measure loudness")
        }
        let tick = dir.appendingPathComponent("Tick.wav")
        try await ff(["-i", short.path, "-t", "0.012", tick.path])
        try await expectFailure(job("tempo", "half", tick, to: skipped), containing: "too short")
        let lost = try FileManager.default.subpathsOfDirectory(atPath: skipped.path)
        try require(!lost.contains { $0.hasSuffix(".mp3") || $0.contains(".quant-") },
                    "Unmeasurable audio produced an export or left temporary files")
        let noise = dir.appendingPathComponent("Steady noise.wav")
        try await ff(["-f", "lavfi", "-i", "anoisesrc=color=white:seed=14:sample_rate=48000:amplitude=0.004:duration=4", noise.path])
        let before = try await samples(noise)
        let light = try await samples(export("denoise", "6", noise))
        let strong = try await samples(export("denoise", "20", noise))
        let cleaned = try await samples(export("denoise", "20"))
        try require(rms(strong) < rms(light) * 0.94 && rms(strong) < rms(before) * 0.7 &&
                    cleaned.count == input.count && correlation(right, channel(cleaned, 1)) > 0.9,
                    "Noise suppression failed or shifted the audio")
        print(String(format: "Audio %.2f LUFS, gain %.2f/%.2f, bass %.2f/%.2f, pitch %.0f → %.0f Hz, noise RMS ratio %.2f.",
                     lufs, rms(reduced) / rms(input), rms(boosted) / rms(input), lowGain, highGain,
                     crossingRate(right), shifted, rms(strong) / rms(before)))
    }

    func pauses() async throws {
        // The first consonant can be shorter than the silence detector's window.
        let onset = dir.appendingPathComponent("Immediate sound.wav")
        try await ff(["-f", "lavfi", "-i", "anoisesrc=seed=4:duration=1:sample_rate=48000:amplitude=0.7," +
                      #"aeval=val(0)*if(lt(t\,0.05)\,1\,0.08)"#, onset.path])
        let kept = try await samples(export("silence", "50", onset))
        try require(kept.count == 48000 && rms(kept, 0..<2000) > 0.2 && rms(kept, 3000..<5000) < 0.05,
                    "Shortening pauses removed the first sound in a continuous recording")
        let gap = dir.appendingPathComponent("Pauses.wav")
        try await ff(["-f", "lavfi", "-i", "anoisesrc=color=white:seed=73:duration=4:sample_rate=48000:amplitude=0.16," +
                      "volume='if(between(t,1,2.4)+between(t,3,3.35),0,1)':eval=frame", gap.path])
        let shortened = try await samples(export("silence", "50", gap))
        let duration = Double(shortened.count) / 48_000
        // The 1.4 s gap should shrink to about 0.7 s. Sample the 350 ms gap
        // relative to the unchanged end, independently of encoder delay.
        let end = shortened.count
        try require((3.24...3.39).contains(duration) && rms(shortened, 0..<24_000) > 0.04 &&
                    rms(shortened, (end - 43_200)..<(end - 36_000)) < 0.001 &&
                    rms(shortened, (end - 19_200)..<(end - 9_600)) > 0.04,
                    "Shortening pauses kept too much silence or changed the brief gap")
        let quiet = dir.appendingPathComponent("Silent.wav")
        try await ff(["-f", "lavfi", "-i", "anullsrc=channel_layout=mono:sample_rate=48000:duration=2", quiet.path])
        let failed = dir.appendingPathComponent("No signal")
        try await expectFailure(job("normalize", "14", quiet, to: failed), containing: "measure loudness")
        try await expectFailure(job("silence", "50", quiet, to: failed), containing: "No audio remains")
        try await expectFailure(job("mono", "right", quiet), containing: "no right channel")
        try await expectFailure(job("voicesplit", "stereo", quiet), containing: "stereo")
        let leftovers = try FileManager.default.subpathsOfDirectory(atPath: failed.path)
        try require(!leftovers.contains { $0.hasSuffix(".mp3") || $0.contains(".quant-") },
                    "Shorten pauses published an empty MP3 or left temporary files")
        print(String(format: "Pauses 4 → %.3f s, silent input rejected without output.", duration))
    }

    @MainActor func dialogue() async throws {
        let empty = dir.appendingPathComponent("Empty stereo.wav")
        try await ff(["-f", "lavfi", "-i", "anullsrc=channel_layout=stereo:sample_rate=48000", "-t", "0", empty.path])
        let centered = dir.appendingPathComponent("Center and sides.wav")
        try await ff(["-f", "lavfi", "-i", "anoisesrc=color=white:seed=700:sample_rate=48000:amplitude=0.15:duration=2," +
                      "pan=stereo|c0=c0|c1=c0", "-c:a", "pcm_s16le", centered.path])
        let original = try await samples(centered)
        let folder = dir.appendingPathComponent("Stereo batch")
        let jobs = [empty, centered].map { job("voicesplit", "stereo", $0, to: folder) }
        var split = [URL](), failed = [URL: String]()
        await MediaJob.runBatch(jobs, onStart: { _ in }) { url, result in
            switch result {
            case .success(let files): split += files
            case .failure(let error): failed[url] = error.localizedDescription
            }
        }
        let paths = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
        try require(failed[empty]?.contains("no audio samples") == true && split.count == 2 &&
                    paths.filter { $0.hasSuffix(".flac") }.count == 2 && !paths.contains { $0.contains(".quant-") },
                    "Stereo split should reject an empty track and save both tracks for the next file")
        let dialogue = try await samples(split[0])
        let rest = try await samples(split[1])
        try require(dialogue.count * 2 == original.count && rest.count == original.count &&
                    rms(dialogue) > 0.03 && rms(rest) > 0.001, "Missing or truncated dialogue split")
        var peak = Float.zero
        for i in original.indices {
            peak = max(peak, abs(original[i] - dialogue[i / 2] - rest[i]))
        }
        try require(peak < 0.00001, "Dialogue and background should reconstruct every original sample in sync")
        print(String(format: "Dialogue + background peak error %.8f.", peak))
    }

    @MainActor func batch() async throws {
        let invalid = dir.appendingPathComponent("Bad input.wav")
        try Data("No audio data".utf8).write(to: invalid)
        let commands = [card, invalid, card].map { job("mega", "flac:normal", $0) }
        var started = [Int](), saved = [URL](), failed = [URL: String]()
        await MediaJob.runBatch(commands, onStart: { started.append($0) }) { url, result in
            switch result {
            case .success(let files): saved += files
            case .failure(let error): failed[url] = error.localizedDescription
            }
        }
        try require(started == [1, 2, 3] && failed.count == 1 && failed[invalid]?.contains("damaged") == true &&
                    saved.count == 2 && saved[0] != saved[1],
                    "Batch failed to continue after a bad file or replaced an earlier export")
        let pcm = try await samples(card)
        for file in saved {
            let actual = try await samples(file)
            try require(actual == pcm, "Batch changed the lossless FLAC audio")
        }
        let picture = try await pixels(export("mega", "png:normal"))
        try require(picture.frames == 1 && picture.near(0xffff00, at: 0), "PNG conversion lost the first frame")
        let logo = dir.appendingPathComponent("Transparent.png")
        try await ff(["-f", "lavfi", "-i", "color=black@0:s=320x240,format=rgba," +
                      "drawbox=x=45:y=40:w=200:h=120:t=fill:c=red:replace=1", "-frames:v", "1", "-update", "1", logo.path])
        let jpeg = try await pixels(export("mega", "jpg:normal", logo))
        try require(jpeg.near(0xffffff, at: 0, x: 0, y: 0) && jpeg.near(0xff0000, at: 0),
                    "JPEG should composite transparent areas on white without changing the logo")
        let captions = try await export("mega", "vtt:normal", subtitles)
        let text = try String(contentsOf: captions, encoding: .utf8)
        try require(text.hasPrefix("WEBVTT") && text.contains("00.125 -->") && text.contains("01.875") &&
                    text.contains("Grüße 24"), "Subtitle text or timing changed")
        try await expectFailure(job("mega", "mp4:unknown"))
        try await expectFailure(job("compress", "28", dir.appendingPathComponent("missing.mp4")))
        try await expectFailure(job("mp4", "", invalid))
        try await expectFailure(job("fps", "60", card, to: invalid))
        let unchanged = try String(contentsOf: invalid, encoding: .utf8)
        try require(unchanged == "No audio data", "Invalid destination was overwritten")
        print("Batch FLAC ×2 with malformed input in between, PNG and timed UTF-8 WebVTT passed.")
    }

    // Observe only our own subprocesses. No partial output should be visible
    // in the destination, even while FFmpeg is actively writing video.
    private func encodingVideo() -> Bool {
        func children(_ parent: pid_t) -> [pid_t] {
            var ids = [pid_t](repeating: 0, count: 16)
            let count = ids.withUnsafeMutableBufferPointer {
                proc_listchildpids(parent, $0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.stride))
            }
            return ids.prefix(max(0, Int(count))).filter { $0 > 1 }
        }
        return children(getpid()).flatMap(children).contains { pid in
            var name = [CChar](repeating: 0, count: 64)
            return proc_name(pid, &name, UInt32(name.count)) > 0 && String(cString: name) == "ffmpeg"
        }
    }

    @MainActor func cancellation() async throws {
        let fm = FileManager.default
        let folder = dir.appendingPathComponent("Cancelled batch")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let jobs = [job("frame", "0", to: folder), job("vsize", "1440", to: folder), job("frame", "3", to: folder)]
        var started = [Int](), saved = [URL](), failed = 0
        let task = Task { @MainActor in
            await MediaJob.runBatch(jobs, onStart: { started.append($0) }) { _, result in
                switch result {
                case .success(let files): saved += files
                case .failure: failed += 1
                }
            }
        }
        defer { task.cancel() }
        let start = ContinuousClock.now
        var sawEncoder = false
        var exposedPartial = false
        while ContinuousClock.now - start < .seconds(8), failed == 0, saved.count < 2 {
            if started == [1, 2], encodingVideo() {
                sawEncoder = true
                exposedPartial = try fm.subpathsOfDirectory(atPath: folder.path).contains { $0.contains(".quant-") || $0.hasSuffix(".mp4") }
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await task.value
        let paths = try fm.subpathsOfDirectory(atPath: folder.path)
        try require(sawEncoder && !exposedPartial && started == [1, 2] && failed == 0 && saved.count == 1 &&
                    paths.filter { $0.hasSuffix(".png") }.count == 1 &&
                    !paths.contains { $0.contains(".quant-") || $0.hasSuffix(".mp4") },
                    "Cancelling an in-flight batch leaked staged files or started the next item")
        let first = try await pixels(saved[0])
        try require(first.near(0xffff00, at: 0), "Cancelling the second item damaged an earlier export")
        print("Cancelled 1440p export in progress. Prior PNG intact, no partial files or third job.")
    }
}
