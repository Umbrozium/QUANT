import Foundation
import CoreGraphics

@main
struct VideoCoverTests {
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw QError(verbatim: "Video cover test failed: " + message) }
    }

    static func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.00001 }

    @MainActor static func geometry() throws {
        let canvas = CGSize(width: 100, height: 100)
        var cover = VideoCover()
        try check(!cover.isReady, "empty cover")
        do {
            _ = try cover.option()
            throw QError("An empty cover was accepted.")
        } catch let error as QError {
            try check(error.message != "An empty cover was accepted.", "empty option accepted")
        }

        // Draw in either direction and keep coordinates inside the picture.
        cover.begin(at: CGPoint(x: 40, y: 40), in: canvas)
        cover.change(to: CGPoint(x: 10, y: 10), in: canvas)
        cover.end()
        try check(cover.isReady && cover.selected == 0, "draw")
        try check(near(cover.areas[0].minX, 0.1) && near(cover.areas[0].maxY, 0.4), "reverse drag")
        cover.begin(at: CGPoint(x: 20, y: 20), in: canvas)
        cover.change(to: CGPoint(x: 95, y: 95), in: canvas)
        cover.end()
        try check(near(cover.areas[0].maxX, 1) && near(cover.areas[0].maxY, 1), "move clamps")
        cover.begin(at: CGPoint(x: 100, y: 100), in: canvas)
        // The image's bottom/right boundary is outside CGRect.contains.
        cover.end()
        cover.set(.right, to: 0.95)
        cover.set(.bottom, to: 0.95)
        cover.begin(at: CGPoint(x: 95, y: 95), in: canvas)
        cover.change(to: CGPoint(x: 80, y: 85), in: canvas)
        cover.end()
        try check(near(cover.areas[0].maxX, 0.8) && near(cover.areas[0].maxY, 0.85), "resize handle")
        cover.set(.left, to: .nan)
        cover.set(.right, to: 2)
        cover.set(.bottom, to: -2)
        try check(cover.isReady && near(cover.areas[0].maxX, 1) && cover.areas[0].height > 0, "edge validation")
        cover.clear()
        cover.begin(at: CGPoint(x: 10, y: 10), in: canvas)
        cover.change(to: CGPoint(x: 11, y: 11), in: canvas)
        cover.end()
        try check(cover.areas.isEmpty, "accidental click")
        for _ in 0..<12 { cover.add() }
        try check(cover.areas.count == 8 && cover.selected == 7, "area limit")
        cover.select(2)
        cover.removeSelected()
        try check(cover.areas.count == 7 && cover.selected == 2, "remove selected")
        cover.blur = true
        let object = try JSONSerialization.jsonObject(with: Data(cover.option().utf8)) as? [Any]
        let rects = object?[1] as? [[Double]]
        try check((object?[0] as? Bool) == true && rects?.count == 7 && rects?.first?.count == 4,
                  "engine payload")
        let fit = VideoCoverEditor.fit(CGSize(width: 1920, height: 1080), inside: CGSize(width: 400, height: 300))
        try check(near(fit.width, 400) && near(fit.height, 225), "aspect fit")
    }

    static func export(in dir: URL) async throws {
        let fm = FileManager.default
        let source = dir.appendingPathComponent("Synthetic & video.mp4")
        let output = dir.appendingPathComponent("Copies", isDirectory: true)
        _ = try await Q.run("ffmpeg", [
            "-v", "error", "-nostdin", "-f", "lavfi", "-i", "color=white:size=128x96:rate=5:duration=1",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=1",
            "-vf", "drawbox=x=64:y=0:w=64:h=96:color=red:t=fill", "-c:v", "libx264",
            "-pix_fmt", "yuv420p", "-c:a", "aac", "-metadata", "title=Private fixture",
            "-metadata:s:v:0", "handler_name=Private video", "-metadata:s:a:0", "handler_name=Private audio",
            "-metadata:s:a:0", "language=fra", source.path
        ])
        let original = try Data(contentsOf: source)
        let json = Data(#"{"id":"frame","title":"Video frame","sub":"","type":"file","category":"media","group":"video","number":[0,86400,0.01],"opt":"0"}"#.utf8)
        let tool = try JSONDecoder().decode(MacTool.self, from: json)
        var cover = VideoCover()
        cover.add()
        cover.set(.left, to: 0)
        cover.set(.top, to: 0)
        cover.set(.right, to: 0.5)
        cover.set(.bottom, to: 0.5)
        cover.add()
        cover.set(.right, to: 1)
        cover.set(.bottom, to: 1)
        cover.set(.left, to: 0.75)
        cover.set(.top, to: 0.75)
        let job = MediaJob(tool: tool, source: source, value: "0", output: output, cover: cover)
        let first = try await job.export()
        let second = try await job.export()
        try check(first.count == 1 && second.count == 1 && first[0] != second[0], "separate copies")
        let info = try await MediaInfo.probe(first[0])
        try check(info.video?.width == 128 && info.video?.height == 96 && info.audio != nil, "video and audio")
        for time in ["0", "0.6"] {
            let frame = try await Q.bytes("ffmpeg", [
                "-v", "error", "-nostdin", "-ss", time, "-i", first[0].path, "-map", "0:V:0",
                "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"
            ])
            try check(frame.count == 128 * 96 * 3, "decoded picture")
            func pixel(_ x: Int, _ y: Int) -> [UInt8] {
                let i = (y * 128 + x) * 3
                return Array(frame[i..<(i + 3)])
            }
            try check(pixel(20, 20).allSatisfy { $0 < 25 }, "black area on every frame")
            try check(pixel(115, 85).allSatisfy { $0 < 25 }, "second black area on every frame")
            try check(pixel(20, 70).allSatisfy { $0 > 220 }, "uncovered white")
            let red = pixel(95, 30)
            try check(red[0] > 220 && red[1] < 35 && red[2] < 35, "uncovered red")
        }
        let tags = try await Q.run("ffprobe", [
            "-v", "error", "-show_entries", "format_tags:stream_tags", "-of", "json", first[0].path
        ])
        try check(!tags.contains("Private") && !tags.contains("\"fra\""), "source metadata removed")

        cover.clear()
        cover.add()
        cover.set(.left, to: 0.25)
        cover.set(.top, to: 0.25)
        cover.set(.right, to: 0.75)
        cover.set(.bottom, to: 0.75)
        cover.blur = true
        let blurred = try await MediaJob(tool: tool, source: source, value: "0", output: output, cover: cover).export()
        let frame = try await Q.bytes("ffmpeg", [
            "-v", "error", "-nostdin", "-i", blurred[0].path, "-map", "0:V:0",
            "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"
        ])
        try check(frame.count == 128 * 96 * 3, "blurred picture")
        let green = frame[(48 * 128 + 61) * 3 + 1]
        try check(green > 35 && green < 220, "blurred boundary")

        // A phone may store a landscape raster with a portrait display matrix.
        // The preview and the exported cover must use the same upright coordinates.
        let rotated = dir.appendingPathComponent("Portrait display matrix.mp4")
        _ = try await Q.run("ffmpeg", [
            "-v", "error", "-nostdin", "-display_rotation:v:0", "90", "-i", source.path,
            "-c", "copy", rotated.path
        ])
        let preview = MediaJob(tool: tool, source: rotated, value: "0", output: output).preview
        let image = try await preview?.displayImage(hdr: false)
        try check((image?.height ?? 0) > (image?.width ?? 0), "upright preview")
        cover.clear()
        cover.add()
        cover.set(.left, to: 0)
        cover.set(.top, to: 0)
        cover.set(.right, to: 0.5)
        cover.set(.bottom, to: 0.5)
        cover.blur = false
        let portrait = try await MediaJob(tool: tool, source: rotated, value: "0", output: output, cover: cover).export()
        let portraitInfo = try await MediaInfo.probe(portrait[0])
        try check(portraitInfo.video?.width == 96 && portraitInfo.video?.height == 128, "upright export")
        let portraitFrame = try await Q.bytes("ffmpeg", [
            "-v", "error", "-nostdin", "-i", portrait[0].path, "-map", "0:V:0",
            "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"
        ])
        try check(portraitFrame.count == 96 * 128 * 3, "upright picture")
        let inside = (20 * 96 + 20) * 3
        try check(portraitFrame[inside..<(inside + 3)].allSatisfy { $0 < 25 }, "upright cover placement")
        let unchanged = try Data(contentsOf: source)
        try check(unchanged == original && fm.fileExists(atPath: first[0].path), "original unchanged")
    }

    @MainActor static func main() async throws {
        try geometry()
        guard Q.executable("quant-mac-engine") != nil, Q.executable("ffmpeg") != nil,
              Q.executable("ffprobe") != nil else {
            print("Video cover geometry passed.")
            print("SKIP check · Video cover export requires the QUANT engine, FFmpeg and FFprobe.")
            return
        }
        let fm = FileManager.default
        let scratch = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let dir = (scratch ?? fm.temporaryDirectory).appendingPathComponent("video-cover-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        try await export(in: dir)
        print("Video cover geometry and export passed.")
    }
}
