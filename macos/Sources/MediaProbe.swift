import Foundation

enum MediaFormats {
    struct Table: Decodable {
        struct Group: Decodable {
            let input, output: [String]
        }
        let video, audio, image, subtitle: Group
        let image2: [String]
    }

    // Rust validates the same table at build time (build.rs). Keep this
    // bundle read fallible so an incomplete app can report the missing data.
    static let bundled = Result { () -> Table in
        guard let url = Bundle.main.url(forResource: "converter", withExtension: "json", subdirectory: "ui")
        else { throw QError("Missing converter settings. Reinstall QUANT.") }
        return try JSONDecoder().decode(Table.self, from: Data(contentsOf: url))
    }
    private static let table = try? bundled.get()
    static let video = table?.video.output ?? []
    static let audio = table?.audio.output ?? []
    static let image = table?.image.output ?? []
    static let subtitle = table?.subtitle.output ?? []
    static let all = video + audio + image + subtitle
    static let videoInput = table?.video.input ?? []
    static let audioInput = table?.audio.input ?? []
    static let imageInput = table?.image.input ?? []
    static let subtitleInput = table?.subtitle.input ?? []
    static let megaInput = videoInput + audioInput + imageInput + subtitleInput

    // See media_input_options in engine.rs. A selected file named "Photo %03d.png"
    // must not be interpreted as a sequence, even when the % is in a folder.
    static func input(_ source: URL) -> [String] {
        // Very short MP3s can look like raw H.263. Match the engine's threshold.
        if source.pathExtension.lowercased() == "mp3",
           let size = try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 * 1024 {
            return ["-f", "mp3", "-i", source.path]
        }
        let literal = source.path.contains("%") &&
            table?.image2.contains(source.pathExtension.lowercased()) == true
        return (literal ? ["-f", "image2", "-pattern_type", "none"] : []) + ["-i", source.path]
    }

    static func folder(for ext: String) -> String {
        if audio.contains(ext) { return "Audio" }
        if ext == "pdf" || subtitle.contains(ext) { return "Documents" }
        if image.contains(ext) { return "Images" }
        return "Videos"
    }

    // Like mega::shared_formats, narrow once. The build rejects overlapping
    // output groups. An unsupported input also disables the Mac export.
    static func choices(for sources: [URL]) -> [String] {
        var choices: [String]?
        for source in sources {
            let ext = source.pathExtension.lowercased()
            if videoInput.contains(ext) { continue }
            let allowed = audioInput.contains(ext) ? audio :
                imageInput.contains(ext) ? image : subtitleInput.contains(ext) ? subtitle : []
            if allowed.isEmpty || (choices != nil && choices != allowed) { return [] }
            choices = allowed
        }
        return choices ?? all
    }
}

struct MediaInfo: Decodable {
    struct Stream: Decodable {
        struct Disposition: Decodable { let attached_pic: Int? }
        struct SideData: Decodable { let rotation: Double? }
        let disposition: Disposition?
        let side_data_list: [SideData]?
        let codec_type: String?
        let codec_name, codec_tag_string, pix_fmt, color_space: String?
        fileprivate(set) var color_primaries, color_transfer: String?
        let duration, start_time, avg_frame_rate, r_frame_rate, time_base: String?
        let tags: [String: String]?
        let channels: Int?
        let width, height: Int?
        let sample_aspect_ratio, display_aspect_ratio: String?

        var hdr: Bool { color_transfer == "smpte2084" || color_transfer == "arib-std-b67" }
        var needsTransfer: Bool {
            (color_primaries == "bt2020" || ["bt2020nc", "bt2020ncl", "bt2020c"].contains(color_space ?? "")) &&
                ["", "unknown", "unspecified"].contains(color_transfer ?? "")
        }

        // Phone recordings often store a landscape raster and a portrait
        // display matrix. FFmpeg applies that matrix to previews and exports.
        var dimensions: String? {
            guard let width, let height else { return nil }
            let rotation = side_data_list?.compactMap(\.rotation).first ?? Double(tags?["rotate"] ?? "") ?? 0
            let quarterTurn = abs(rotation.truncatingRemainder(dividingBy: 180)) == 90
            let size = quarterTurn ? "\(height) × \(width)" : "\(width) × \(height)"
            // Anamorphic video can have a 4:3 raster but a 16:9 picture.
            guard let sar = sample_aspect_ratio, sar != "1:1",
                  let ratio = display_aspect_ratio?.split(separator: ":"), ratio.count == 2,
                  let a = Int(ratio[0]), let b = Int(ratio[1]), a > 0, b > 0 else { return size }
            return size + (quarterTurn ? " (\(b)∶\(a))" : " (\(a)∶\(b))")
        }

        // Copy phone footage only when the HEVC parameter sets are already
        // in the hvc1 sample entry. Relabelling hev1 can break playback.
        // Keep variable-rate clips on the duration-aware encoding path.
        func canCopyToSilentMP4(preserveHEVC: Bool) -> Bool {
            guard let width, let height,
                  width > 0, height > 0, width.isMultiple(of: 2), height.isMultiple(of: 2),
                  ratio(avg_frame_rate) != nil, avg_frame_rate == r_frame_rate else { return false }
            if codec_name == "h264" { return pix_fmt == "yuv420p" }
            return preserveHEVC && codec_name == "hevc" && codec_tag_string == "hvc1" &&
                   (pix_fmt == "yuv420p10le" || pix_fmt == "yuv420p")
        }

        private func ratio(_ value: String?) -> Double? {
            let parts = (value ?? "").split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let n = UInt32(parts[0]), let d = UInt32(parts[1]),
                  n > 0, d > 0 else { return nil }
            return Double(n) / Double(d)
        }

        var tickMicros: Int? { ratio(time_base).map { Int(ceil($0 * 1_000_000)) } }

        var variableRate: Bool {
            guard let nominal = ratio(r_frame_rate), let average = ratio(avg_frame_rate) else { return false }
            return abs(average - nominal) > 0.0001
        }
    }
    struct Format: Decodable { let duration, start_time, size: String? }
    private(set) var streams: [Stream]
    let format: Format?
    var audio: Stream? { streams.first { $0.codec_type == "audio" } }
    private var videoIndex: Int? { streams.firstIndex { $0.codec_type == "video" && $0.disposition?.attached_pic != 1 } }
    var video: Stream? { videoIndex.map { streams[$0] } }
    // Block a subtitle export before starting only for known bitmap tracks.
    // FFmpeg chooses the text stream and handles codecs a newer build adds.
    var mayHaveTextSubtitles: Bool {
        streams.contains {
            $0.codec_type == "subtitle" && !["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub"].contains($0.codec_name)
        }
    }
    var duration: Double? {
        guard let n = Double(format?.duration ?? ""), n.isFinite, n > 0 else { return nil }
        return n
    }

    static func probe(_ source: URL) async throws -> Self {
        try await probe(input: MediaFormats.input(source))
    }

    /// Keep a single list of fields and stream selection for the converter,
    /// Library and visual comparisons. Folder scans constrain the demuxer.
    static func probe(input: [String], videoOnly: Bool = false) async throws -> Self {
        let base = ["-v", "error", "-protocol_whitelist", "file,pipe", "-of", "json"]
        let videoArgs = ["-max_alloc", "268435456", "-select_streams", "V:0"]
        let result = try await Q.bytes("ffprobe", base + (videoOnly ? videoArgs : []) + [
            "-show_entries",
            "format=duration,start_time,size:stream=codec_type,codec_name,codec_tag_string,pix_fmt,color_space,color_primaries,color_transfer," +
                "channels,width,height,duration," +
                "start_time,avg_frame_rate,r_frame_rate,time_base,sample_aspect_ratio,display_aspect_ratio:stream_disposition=attached_pic:" +
                "stream_tags=duration,rotate:stream_side_data=rotation"
        ] + input)
        var info = try JSONDecoder().decode(Self.self, from: result)
        guard let index = info.videoIndex, info.streams[index].needsTransfer else { return info }

        // Some Matroska files signal PQ/HLG only in the bitstream. Older
        // ffprobe builds expose it on decoded frames but omit the stream tag.
        struct Frames: Decodable { let frames: [Stream] }
        let options = ["-threads", "1", "-read_intervals", "%+#1", "-show_entries",
                       "frame=color_transfer,color_primaries:frame_side_data="]
        if let bytes = try? await Q.bytes("ffprobe", base + videoArgs + options + input),
           let first = try? JSONDecoder().decode(Frames.self, from: bytes).frames.first {
            info.streams[index].color_transfer = first.color_transfer
            info.streams[index].color_primaries = info.streams[index].color_primaries ?? first.color_primaries
        }
        try Task.checkCancellation()
        return info
    }
}
