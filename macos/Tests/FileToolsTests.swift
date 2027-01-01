// Run with python3 macos/test.py QUANT.app --only FileToolsTests.
// Pass an existing scratch directory and, optionally, a local ffmpeg path for the video test.
import Foundation
import Darwin
import ImageIO
import UniformTypeIdentifiers

@main
struct FileToolsTests {
    static let fm = FileManager.default

    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw QError("File tools test failed — \(message)") }
    }

    static func directory(_ root: URL, _ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    static func file(_ root: URL, _ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(name), options: .atomic)
    }

    static func verify(_ root: URL, _ name: String, _ expected: String) throws {
        let bytes = try Data(contentsOf: root.appendingPathComponent(name))
        try check(bytes == Data(expected.utf8), "Unexpected contents of \(name)")
    }

    static func disk(_ root: URL) throws {
        let dir = try directory(root, "map")
        let nested = try directory(try directory(dir, "big"), "nested")
        let other = try directory(dir, "other")
        try file(nested, "big #1%.bin", String(repeating: "A", count: 100))
        try file(other, "second", String(repeating: "B", count: 50))
        try file(dir, ".hidden", "hidden")
        try fm.createSymbolicLink(at: nested.appendingPathComponent("loop"), withDestinationURL: dir)
        for i in 1...23 { try file(dir, "item-\(i)", "X") }
        let tree = try QFTree.scan(dir)
        try check(tree.stats.files == 25 && tree.stats.skipped == 1, "Map counts")
        try check(tree.nodes[0].bytes == 173 && tree.stats.bytes == 173, "Nested size")
        let expected = nested.appendingPathComponent("big #1%.bin").resolvingSymlinksInPath()
        try check(tree.url(tree.largest[0]).resolvingSymlinksInPath() == expected, "Largest path")
        try check(tree.nodes[tree.nodes[0].children[0]].name == "big", "Large directories first")
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 200)
        let tiles = tree.tiles(in: bounds, at: 0)
        try check(tiles.count == 16 && tiles.last?.index == nil, "Small items are grouped")
        let sum = tiles.reduce(0.0) { $0 + $1.rect.width * $1.rect.height }
        try check(abs(sum - bounds.width * bounds.height) < 0.001, "Map covers its bounds")
        try check(abs(tiles[0].rect.width * tiles[0].rect.height / sum - 100.0 / 173) < 0.001, "Map proportions")
        try check(try QFTree.scan(dir, hidden: true).stats.bytes == 179, "Hidden file option")
        let alias = root.appendingPathComponent("selected-root-alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: dir)
        try check(try QFTree.scan(alias).stats.bytes == 173, "Resolve only the chosen root")
        let empty = try directory(root, "empty")
        try check(try QFTree.scan(empty).tiles(in: bounds, at: 0).isEmpty, "Empty folder")
        print("Disk map passed")
    }

    static func diskAllocation(_ root: URL) throws {
        let dir = try directory(root, "map-allocation")
        let nested = try directory(dir, "nested")
        let first = nested.appendingPathComponent("generated.bin")
        let second = dir.appendingPathComponent("other.bin")
        try Data(repeating: 0x41, count: 8193).write(to: first)
        try Data(repeating: 0x42, count: 37).write(to: second)
        let firstSize = try first.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize
        let secondSize = try second.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize
        let expected = Int64(firstSize ?? 8193) + Int64(secondSize ?? 37)
        let logical = try QFTree.scan(dir)
        let allocated = try QFTree.scan(dir, onDisk: true)
        try check(!logical.onDisk && logical.stats.bytes == 8230, "Logical size remains the default")
        try check(allocated.onDisk && allocated.stats.bytes == expected && allocated.nodes[0].bytes == expected,
                  "Disk allocation totals include nested files")
        try check(QFFileSize.bytes(logical: 123, allocated: nil) == 123 &&
                  QFFileSize.bytes(logical: 123, allocated: -1) == 123 &&
                  QFFileSize.bytes(logical: 123, allocated: 0) == 0, "Missing allocation and zero allocation")
        print("Disk allocation passed")
    }

    static func largeMap(_ root: URL) throws {
        let dir = try directory(root, "Archive #57 – large")
        let outside = try directory(root, "Unrelated")
        try file(outside, "unrelated.bin", "This must never appear in the map.")
        try fm.createSymbolicLink(at: dir.appendingPathComponent("outside"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("missing"),
                                  withDestinationURL: root.appendingPathComponent("not present"))
        try check(mkfifo(dir.appendingPathComponent("pipe").path, 0o600) == 0, "Create FIFO fixture")
        let count = 4_160 // Cross the largest-file list's compaction boundary.
        var sizes = [String: Int64]()
        for folder in 0..<32 {
            let parent = try directory(dir, "Group \(folder) %")
            var dest = parent
            for depth in 0..<(folder % 6) { dest = try directory(dest, "D📁-\(depth)") }
            for n in 1...130 {
                let size = folder * 130 + n
                let url = dest.appendingPathComponent("\(size) — résumé + #%.bin")
                try Data(repeating: UInt8(truncatingIfNeeded: size), count: size).write(to: url)
                sizes[parent.lastPathComponent, default: 0] += Int64(size)
            }
        }
        let started = ProcessInfo.processInfo.systemUptime
        let tree = try QFTree.scan(dir)
        let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        try check(tree.stats.files == count && tree.stats.skipped == 3, "Links and FIFO excluded")
        try check(tree.stats.bytes == Int64(count * (count + 1) / 2), "Large nested byte sum")
        let expected = Array((count - 199...count).reversed()).map(Int64.init)
        try check(tree.largest.map { tree.nodes[$0].bytes } == expected, "Top 200 after compaction")
        try check(tree.nodes[0].children.count == sizes.count, "All root children")
        for i in tree.nodes[0].children {
            try check(sizes[tree.nodes[i].name] == tree.nodes[i].bytes, "Subtree total")
        }
        for i in tree.nodes.indices where tree.nodes[i].folder {
            let children = tree.nodes[i].children
            try check(children.allSatisfy { tree.nodes[$0].parent == i }, "Parent links")
            let bytes = children.map { tree.nodes[$0].bytes }
            try check(bytes == bytes.sorted(by: >) && bytes.reduce(0, +) == tree.nodes[i].bytes,
                      "Children sorted and accounted for")
        }
        for index in tree.largest.prefix(3) {
            let data = try Data(contentsOf: tree.url(index))
            try check(data == Data(repeating: UInt8(truncatingIfNeeded: data.count), count: Int(tree.nodes[index].bytes)),
                      "Read back largest file by reconstructed path")
        }
        for bounds in [CGRect(x: 7, y: 9, width: 452, height: 75), CGRect(x: 0, y: 0, width: 90, height: 250)] {
            let tiles = tree.tiles(in: bounds, at: 0)
            for (i, tile) in tiles.enumerated() {
                let fraction = tile.rect.width * tile.rect.height / (bounds.width * bounds.height)
                try check(abs(fraction - CGFloat(tile.size) / CGFloat(tree.stats.bytes)) < 0.000001,
                          "Every tile has a proportional area")
                for other in tiles.prefix(i) {
                    let overlap = tile.rect.intersection(other.rect)
                    try check(overlap.isNull || overlap.width * overlap.height < 0.000001, "No overlapping tiles")
                }
            }
        }
        print("Disk map stress passed · \(count) files, \(tree.stats.bytes) bytes, top 200, \(ms) ms")
    }

    static func photo(_ url: URL, width: Int) throws {
        guard let ctx = CGContext(data: nil, width: width, height: 100, bitsPerComponent: 8, bytesPerRow: width,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { throw QError("Context") }
        for x in 0..<width {
            ctx.setFillColor(gray: CGFloat(x) / CGFloat(width), alpha: 1)
            ctx.fill(CGRect(x: x, y: 0, width: 1, height: 100))
        }
        guard let image = ctx.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw QError("PNG fixture") }
        CGImageDestinationAddImage(destination, image, nil)
        try check(CGImageDestinationFinalize(destination), "PNG creation")
    }

    static func duplicates(_ root: URL, ffmpeg: String?) async throws {
        let dir = try directory(root, "copies")
        let sub = try directory(dir, "sub")
        var data = Data(repeating: 42, count: 2_500_000)
        try data.write(to: dir.appendingPathComponent("first"))
        try data.write(to: sub.appendingPathComponent("second"))
        try data.write(to: dir.appendingPathComponent(".hidden"))
        data[data.count - 1] = 43
        try data.write(to: sub.appendingPathComponent("different"))
        try fm.linkItem(at: dir.appendingPathComponent("first"), to: dir.appendingPathComponent("hard-link"))
        try fm.createSymbolicLink(at: dir.appendingPathComponent("soft-link"),
                                  withDestinationURL: dir.appendingPathComponent("first"))
        try file(dir, "empty1", "")
        try file(dir, "empty2", "")
        try photo(dir.appendingPathComponent("small.png"), width: 100)
        try photo(sub.appendingPathComponent("large.png"), width: 200)
        let exact = try await QFDuplicates.scan(dir, similar: false)
        try check(exact.groups.count == 1 && exact.groups[0].files.count == 2, "Same-size, different final byte")
        try check(exact.extraBytes == 2_500_000, "Extra bytes without counting hard links")
        try check(exact.stats.skipped == 4, "Hard links, symlinks and empty files")
        let similar = try await QFDuplicates.scan(dir, hidden: true, similar: true)
        try check(similar.groups.count == 2 && similar.groups[0].files.count == 3, "Hidden copy")
        try check(!similar.groups[1].exact && similar.groups[1].files.count == 2, "Similar photos")
        print("Exact and similar photo checks passed")
        if let ffmpeg {
            let video = try directory(root, "video")
            for (name, width, seconds) in [("first", 128, 2), ("resized", 256, 2),
                                           ("longer", 128, 4), ("different-middle", 128, 2)] {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: ffmpeg)
                var args = ["-nostdin", "-v", "error", "-filter_threads", "1", "-f", "lavfi", "-i",
                            "color=c=blue:s=\(width)x96:r=24:d=\(seconds)"]
                if name == "different-middle" {
                    args += ["-vf", "drawbox=x=0:y=0:w=iw:h=ih:c=white:t=fill:enable='between(t,0.65,1.35)'"]
                }
                process.arguments = args + ["-an", "-c:v", "libx264", "-threads", "1",
                                            video.appendingPathComponent("\(name).mp4").path]
                try process.run()
                process.waitUntilExit()
                try check(process.terminationStatus == 0, "Video creation")
            }
            let matches = try await QFDuplicates.scan(video, similar: true)
            try check(matches.groups.count == 1 && !matches.groups[0].exact, "Similar video")
            try check(matches.unreadableMedia == 0 && matches.stats.files == 4, "All clips were decoded")
            try check(Set(matches.groups[0].files.map { $0.url.lastPathComponent }) == ["first.mp4", "resized.mp4"],
                      "Exclude different duration and different middle frame")
            print("Similar video passed · four decoded clips, one resized pair")
            try await mixedVideo(root, ffmpeg: ffmpeg)
        } else {
            print("SKIP check · Video similarity requires FFmpeg to generate test inputs.")
        }
    }

    static func mixedVideo(_ root: URL, ffmpeg: String) async throws {
        guard Q.executable("ffmpeg") != nil, Q.executable("ffprobe") != nil else {
            print("SKIP check · Mixed video similarity requires local FFmpeg and FFprobe.")
            return
        }
        let dir = try directory(root, "Mixed video")
        func encode(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-nostdin", "-v", "error", "-y", "-filter_threads", "1",
                                 "-threads", "1"] + args
            process.standardInput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try check(process.terminationStatus == 0, "Mixed video fixture creation")
        }
        func path(_ name: String) -> String { dir.appendingPathComponent(name).path }
        try encode(["-f", "lavfi", "-i", "color=c=blue:s=160x96:r=10:d=2", "-vf",
                    "drawbox=x=10:y=10:w=30:h=25:color=red:t=fill,drawbox=x=80:y=35:w=35:h=25:color=white:t=fill:enable='between(t,0.65,1.35)'",
                    "-an", "-c:v", "libx264", "-threads", "1", path("reference.mp4")])
        try encode(["-i", path("reference.mp4"), "-c:v", "copy", path("same.mkv")])
        try encode(["-i", path("reference.mp4"), "-c:v", "mjpeg", "-q:v", "2",
                    "-threads", "1", path("same.avi")])
        let web = ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8",
                   "-crf", "12", "-b:v", "0", "-threads", "1"]
        try encode(["-i", path("reference.mp4")] + web + [path("same.webm")])
        for (name, color) in [("red.webm", "0xff0000"), ("green.webm", "0x009600")] {
            try encode(["-f", "lavfi", "-i", "color=c=\(color):s=160x96:r=10:d=2"] + web + [path(name)])
        }
        try encode(["-i", path("reference.mp4"), "-vf",
                    "drawbox=x=0:y=0:w=iw:h=ih:color=white:t=fill:enable='between(t,0.65,1.35)'"]
                   + web + [path("different-middle.webm")])
        // Exercise the fallback even on machines where AVFoundation reads a container.
        for name in ["same.mkv", "same.avi", "same.webm"] {
            let sample = try await QFVideoFrames.read(dir.appendingPathComponent(name),
                                                    size: (try fm.attributesOfItem(atPath: path(name))[.size] as? NSNumber)?.int64Value ?? 0)
            try check(abs(sample.seconds - 2) < 0.1 && sample.frames.count == 3 &&
                      sample.frames.allSatisfy { $0.width == 128 && $0.height == 128 }, "Three bounded samples for \(name)")
        }
        let report = try await QFDuplicates.scan(dir, similar: true)
        try check(report.unreadableMedia == 0 && report.stats.files == 7, "Mixed video decoded")
        try check(report.groups.count == 1 && !report.groups[0].exact, "One similar video group")
        let names = Set(report.groups[0].files.map { $0.url.lastPathComponent })
        try check(names == ["reference.mp4", "same.mkv", "same.avi", "same.webm"],
                  "Cross-format match excludes different color and middle frame")
        func sampled(_ file: URL) async throws -> QFPrint {
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let sample = try await QFVideoFrames.read(file, size: Int64(size))
            try check(sample.frames.count == 3, "Missing comparison frame in " + file.lastPathComponent)
            var key = QFPrint()
            key.duration = sample.seconds
            for frame in sample.frames { try key.add(frame) }
            return key
        }
        // The last frame starts at 500 ms. At 840 ms it is still visible,
        // but an accurate input seek would discard it and find no successor.
        let folder = try directory(root, "Held frame")
        for (name, encoder) in [("two.mkv", "libx264"), ("two.avi", "mjpeg")] {
            let held = folder.appendingPathComponent(name)
            try encode(["-f", "lavfi", "-i", "testsrc2=s=160x96:r=2:d=1",
                        "-c:v", encoder, "-threads", "1", held.path])
            let frames = try await sampled(held)
            try check(frames.frames[1].rgba == frames.frames[2].rgba && frames.frames[0].rgba != frames.frames[1].rgba,
                      "Compared different points within one held frame in " + name)
        }
        // A 601 matrix alone does not declare gamma 2.8. The same color
        // bars must survive a conversion from limited to full-range YUV.
        let bars = try directory(root, "Color bars")
        let mkv = bars.appendingPathComponent("limited.mkv")
        let avi = bars.appendingPathComponent("full.avi")
        try encode(["-f", "lavfi", "-i", "smptebars=s=320x180:d=2:r=17", "-colorspace", "bt470bg",
                    "-c:v", "libx264", "-threads", "1", mkv.path])
        try encode(["-i", mkv.path, "-c:v", "mjpeg", "-threads", "1", "-q:v", "2", avi.path])
        let limited = try await sampled(mkv)
        let full = try await sampled(avi)
        try check(limited.similar(to: full), "601 color bars split by range")
        var refused = false
        do {
            _ = try await QFVideoFrames.read(dir.appendingPathComponent("same.mkv"),
                                             size: QFVideoFrames.maximumBytes + 1)
        } catch is QError { refused = true }
        try check(refused, "Oversized fallback was accepted.")
        let cancelled = Task { try await QFVideoFrames.read(dir.appendingPathComponent("same.mkv"), size: 1) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            throw QError("Cancelled fallback returned a result.")
        } catch is CancellationError {}
        let rotation = try directory(root, "Video orientation")
        func rotatedPath(_ name: String) -> String { rotation.appendingPathComponent(name).path }
        try encode(["-display_rotation:v:0", "90", "-i", path("reference.mp4"),
                    "-c:v", "copy", rotatedPath("rotated.mp4")])
        try encode(["-i", rotatedPath("rotated.mp4"), "-c:v", "copy", rotatedPath("rotated.mkv")])
        try encode(["-i", path("reference.mp4"), "-c:v", "copy", rotatedPath("upright.mkv")])
        _ = try await QFVideoFrames.read(rotation.appendingPathComponent("rotated.mkv"),
                                         size: (try fm.attributesOfItem(atPath: rotatedPath("rotated.mkv"))[.size] as? NSNumber)?.int64Value ?? 0)
        let rotated = try await QFDuplicates.scan(rotation, similar: true)
        try check(rotated.unreadableMedia == 0 && rotated.groups.count == 1, "Rotated video decoded")
        try check(Set(rotated.groups[0].files.map { $0.url.lastPathComponent }) == ["rotated.mp4", "rotated.mkv"],
                  "Compare display orientation")

        let tagged = try directory(root, "Video color tags")
        let taggedMP4 = tagged.appendingPathComponent("tagged.mp4")
        let taggedMKV = tagged.appendingPathComponent("tagged.mkv")
        try encode(["-i", path("reference.mp4"), "-vf", "scale=out_color_matrix=bt709",
                    "-c:v", "libx264", "-threads", "1", "-colorspace", "bt709",
                    "-color_primaries", "bt709", "-color_trc", "bt709", taggedMP4.path])
        try encode(["-i", taggedMP4.path, "-c:v", "copy", taggedMKV.path])
        _ = try await QFVideoFrames.read(taggedMKV,
                                         size: (try fm.attributesOfItem(atPath: taggedMKV.path)[.size] as? NSNumber)?.int64Value ?? 0)
        let colors = try await QFDuplicates.scan(tagged, similar: true)
        try check(colors.unreadableMedia == 0 && colors.groups.count == 1 &&
                  colors.groups[0].files.count == 2, "Compare tagged BT.709 video")
        // The codec can carry the transfer even when the container has no
        // tag. Compare SDR, but do not guess an HDR tone map.
        for transfer in ["smpte2084", "arib-std-b67", "bt2020-10"] {
            let file = tagged.appendingPathComponent("\(transfer).mkv")
            try encode(["-i", taggedMP4.path, "-c:v", "libx264", "-threads", "1",
                        "-colorspace", "bt2020nc", "-color_primaries", "bt2020",
                        "-color_trc", transfer, "-x264-params",
                        "colormatrix=bt2020nc:colorprim=bt2020:transfer=\(transfer)", file.path])
            let video = try await MediaInfo.probe(file).video
            let hdr = transfer != "bt2020-10"
            try check(video?.color_transfer == transfer && video?.hdr == hdr, "Detect \(transfer) on BT.2020")
            let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            var refused = false
            do { _ = try await QFVideoFrames.read(file, size: Int64(bytes)) }
            catch is QError { refused = true }
            try check(refused == hdr, "Compare SDR only (\(transfer))")
        }
        print("Mixed video passed · MP4/MKV/AVI/WebM, color and middle-frame exclusions, size and cancellation")
    }

    static func colorPhoto(_ url: URL, _ rgb: (CGFloat, CGFloat, CGFloat), width: Int = 80) throws {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: width, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw QError("Color context") }
        ctx.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: width))
        guard let image = ctx.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw QError("Color photo") }
        CGImageDestinationAddImage(destination, image, nil)
        try check(CGImageDestinationFinalize(destination), "Color fixture")
    }

    static func comparisonEdges(_ root: URL) async throws {
        let photos = try directory(root, "Color and brightness")
        let red = photos.appendingPathComponent("red.png")
        try colorPhoto(red, (1, 0, 0))
        try colorPhoto(photos.appendingPathComponent("resized.png"), (0.98, 0.02, 0), width: 155)
        try colorPhoto(photos.appendingPathComponent("green.png"), (0, 0.58, 0))
        try colorPhoto(photos.appendingPathComponent("gray.png"), (0.5, 0.5, 0.5))
        try file(photos, "damaged.png", "Invalid image")
        let app = try directory(photos, "Package.app")
        try fm.copyItem(at: red, to: app.appendingPathComponent("bundled.png"))
        let report = try await QFDuplicates.scan(photos, similar: true)
        try check(report.stats.files == 5 && report.unreadableMedia == 1, "Skip bundles and report invalid images")
        try check(report.groups.count == 1 && !report.groups[0].exact, "One similar pair")
        let names = Set(report.groups[0].files.map { $0.url.lastPathComponent })
        try check(names == ["red.png", "resized.png"], "Reject same-brightness photos with different colors")

        let race = try directory(root, "Changed before hash")
        try file(race, "original.bin", "same")
        try file(race, "other.bin", "same")
        let replaced = race.appendingPathComponent("other.bin")
        let saved = root.appendingPathComponent("preserved.bin")
        let changed = try await QFDuplicates.scan(race, similar: false) { status in
            if status.hasPrefix("Comparing contents") {
                try? fm.moveItem(at: replaced, to: saved)
                try? fm.createSymbolicLink(at: replaced, withDestinationURL: saved)
            }
        }
        try verify(root, "preserved.bin", "same")
        try check(changed.groups.isEmpty && changed.stats.skipped == 1, "No link following during comparison")
        print("Color, corrupt media, package exclusion and mid-scan link change passed")
    }

    static func sorter(_ root: URL) async throws {
        let dir = try directory(root, "sort")
        let redirect = try directory(root, "redirect")
        let music = try directory(dir, "Music")
        let documents = try directory(dir, "Documents")
        try file(music, "track.mp3", "original")
        try file(dir, "track.mp3", "copy")
        try file(dir, "report.pdf", "work")
        try file(dir, "later.pdf", "prevent replacement")
        try file(dir, "image.JPG", "photo")
        try file(dir, "screenshot 1.PNG", "capture")
        try file(dir, "clip.mp4", "clip")
        try file(dir, "archive.zip", "archive")
        try file(dir, "changed.txt", "before")
        try file(dir, ".hidden.jpg", "hidden")
        try file(dir, "ignored.crdownload", "partial")
        try fm.createSymbolicLink(at: dir.appendingPathComponent("Videos"), withDestinationURL: redirect)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("link.txt"), withDestinationURL: music)
        do {
            _ = try QFSorter.preview(dir, rules: [QFRule(folder: "../escape", extensions: "jpg")])
            throw QError("Path traversal accepted.")
        } catch let error as QError { try check(error.message.contains("visible folder"), "Rule validation") }
        try check(!QFSorter.validFolder("Example.app"), "Do not move files into app bundles")
        let preview = try QFSorter.preview(dir, rules: QFRule.defaults)
        try check(preview.batch.moves.count == 8 && preview.available.count == 6, "Preview and exclusions")
        try check(Set(preview.conflicts.map(\.name)) == ["clip.mp4", "track.mp3"], "Review blocked files only")
        try check(preview.availableNames == Set(preview.available.map(\.name)), "Cached selection")
        try check(preview.selection(preview.availableNames).moves.map(\.name) == preview.available.map(\.name),
                  "Select all excludes conflicts and preserves order")
        try check(preview.blocked["clip.mp4"] != nil && preview.blocked["track.mp3"] != nil, "Conflict and link")
        try check(!fm.fileExists(atPath: dir.appendingPathComponent("Photos").path), "Read-only preview")
        let historyURL = root.appendingPathComponent("undo/records.json")
        let history = QFHistory(file: historyURL)
        // The folder was previewed. One destination file appeared later.
        try file(documents, "later.pdf", "new occupant")
        try file(dir, "changed.txt", "changed after preview")
        try fm.createSymbolicLink(at: dir.appendingPathComponent("Archives"), withDestinationURL: redirect)
        let selected = preview.selection(Set(preview.batch.moves.map(\.name)))
        let report = try await history.apply(selected, undo: false)
        try check(report.completed == 3 && report.failed == 3, "Guarded move count")
        try verify(dir, "changed.txt", "changed after preview")
        try verify(dir, "archive.zip", "archive")
        try verify(documents, "later.pdf", "new occupant")
        try verify(dir, "later.pdf", "prevent replacement")
        try verify(music, "track.mp3", "original")
        try verify(dir, "Documents/report.pdf", "work")
        try verify(dir, "Photos/image.JPG", "photo")
        try verify(dir, "Screenshots/screenshot 1.PNG", "capture")
        try check(try fm.contentsOfDirectory(atPath: redirect.path).isEmpty, "No redirected writes")
        let reopened = QFHistory(file: historyURL)
        let saved = try await reopened.load()
        try check(saved.count == 1 && saved[0].moves.count == 3, "Persistent undo")
        try file(dir, "report.pdf", "new occupant")
        let undone = try await reopened.apply(saved[0], undo: true)
        try check(undone.completed == 2 && undone.failed == 1, "Undo refuses conflict")
        try verify(dir, "image.JPG", "photo")
        try verify(dir, "screenshot 1.PNG", "capture")
        try verify(dir, "report.pdf", "new occupant")
        try fm.moveItem(at: dir.appendingPathComponent("report.pdf"), to: dir.appendingPathComponent("backup.pdf"))
        let retry = try await reopened.apply(saved[0], undo: true)
        try check(retry.completed == 1 && retry.failed == 0, "Retry partial undo")
        try verify(dir, "report.pdf", "work")
        try check(try await reopened.load().isEmpty, "Undo history clears")
        print("Preview, guarded move, restart, conflict and undo passed")
    }

    static func inheritedHistoryAccess(_ root: URL) async throws {
        let parent = try directory(root, "Mock support")
        try ACLFixture.allow(parent, inheritable: true)
        let control = try directory(parent, "Control")
        try check(try ACLFixture.present(control), "Expected an inherited sharing rule")
        let scratch = try QOwnerAccess.makeScratch(in: parent)
        defer { try? fm.removeItem(at: scratch) }
        try check(scratch.deletingLastPathComponent().path == parent.path, "Unexpected scratch parent")
        try check(try !ACLFixture.present(scratch), "Shared temporary directory")
        let mode = try fm.attributesOfItem(atPath: scratch.path)[.posixPermissions] as? NSNumber
        try check(mode?.intValue == 0o700, "Unexpected scratch permissions")
        do {
            try QOwnerAccess.makeDirectory(at: control)
            throw QError("Reused an existing folder.")
        } catch POSIXError.EEXIST {}
        try check(try ACLFixture.present(control), "Changed sharing rules on an existing folder")
        let folder = parent.appendingPathComponent("Sorter")
        let journal = folder.appendingPathComponent("undo.json")
        let history = QFHistory(file: journal)
        let input = try directory(root, "Source")
        try file(input, "Meeting.txt", "Agenda")
        let plan = try QFSorter.preview(input, rules: QFRule.defaults).batch
        try check(try await history.apply(plan, undo: false).completed == 1, "Move with a shared parent")
        try check(try !ACLFixture.present(journal), "Exposed file paths in the undo history")
        try check(try !ACLFixture.present(folder), "Shared undo history folder")
        try check(try ACLFixture.present(parent), "Changed sharing rules on the parent")
        guard let batch = try await history.load().first else { throw QError("Missing recovery batch.") }
        try check(try await history.apply(batch, undo: true).completed == 1, "Undo with a shared parent")
        try verify(input, "Meeting.txt", "Agenda")
    }

    static func historyPrivacy(_ root: URL) async throws {
        let first = try directory(root, "History first")
        let second = try directory(root, "History second")
        let journal = root.appendingPathComponent("private/undo.json")
        let history = QFHistory(file: journal)
        for n in 0..<18 { try file(first, "file-\(n).txt", "file-\(n).txt") }
        for name in ["a.txt", "b.txt", "c.txt"] { try file(second, name, name) }

        let firstPreview = try QFSorter.preview(first, rules: QFRule.defaults)
        let interrupted = Task.detached {
            try await history.apply(firstPreview.batch, undo: false) { status in
                if status.hasPrefix("Moving · 17 of") { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let partial = try await interrupted.value
        try check(partial.cancelled && partial.completed == 17, "Partial move is journaled")
        let initial = try await history.load()
        try check(initial.count == 1 && initial[0].moves.count == 17, "Partial recovery survives")
        let fileMode = try fm.attributesOfItem(atPath: journal.path)[.posixPermissions] as? Int
        let folderMode = try fm.attributesOfItem(atPath: journal.deletingLastPathComponent().path)[.posixPermissions] as? Int
        try check(fileMode == 0o600 && folderMode == 0o700, "Private journal permissions")

        let conflict = initial[0].moves[0].name
        try file(first, conflict, "new occupant")
        let partialUndo = try await history.apply(initial[0], undo: true)
        try check(partialUndo.completed == 16 && partialUndo.failed == 1, "Partial undo retains conflicts")
        do {
            try await history.forget(initial)
            throw QError("Stale confirmation accepted")
        } catch let error as QError {
            try check(error.message.contains("history changed"), "Changed recovery state retained")
        }
        let confirmed = try await history.load()
        try check(confirmed.count == 1 && confirmed[0].moves.count == 1, "Unresolved move remains recoverable")

        let destination = try directory(second, "Documents")
        let secondPreview = try QFSorter.preview(second, rules: QFRule.defaults)
        let occupied = destination.appendingPathComponent("b.txt")
        try fm.createSymbolicLink(atPath: occupied.path, withDestinationPath: "missing")
        let moved = try await history.apply(secondPreview.batch, undo: false)
        try check(moved.completed == 2 && moved.failed == 1, "A new collision is refused")
        try check(try fm.destinationOfSymbolicLink(atPath: occupied.path) == "missing", "Dangling link preserved")
        try verify(second, "b.txt", "b.txt")

        // A batch created after confirmation must remain available for undo.
        let reopened = QFHistory(file: journal)
        try await reopened.forget(confirmed)
        let retained = try await reopened.load()
        try check(retained.count == 1 && retained[0].id == secondPreview.batch.id, "Newer history retained")
        try verify(first, "Documents/" + conflict, conflict)
        try verify(first, conflict, "new occupant")
        let undo = try await reopened.apply(retained[0], undo: true)
        try check(undo.completed == 2 && undo.failed == 0, "Retained history can be undone")
        try check(try await reopened.load().isEmpty, "Undo clears retained history")
        for name in ["a.txt", "b.txt", "c.txt"] { try verify(second, name, name) }

        let link = root.appendingPathComponent("linked-journal.json")
        let untouched = try putJournalFixture(root)
        try fm.createSymbolicLink(at: link, withDestinationURL: untouched)
        let linked = QFHistory(file: link)
        do {
            _ = try await linked.load()
            throw QError("Linked journal accepted")
        } catch let error as QError {
            try check(!error.message.contains("Linked journal accepted"), "Journal links are refused")
        }
        try verify(root, "untouched-journal.json", "[]")
        print("Private journal permissions, partial recovery, confirmed forgetting and new collisions passed")
    }

    static func putJournalFixture(_ root: URL) throws -> URL {
        try file(root, "untouched-journal.json", "[]")
        return root.appendingPathComponent("untouched-journal.json")
    }

    static func interruption(_ root: URL) async throws {
        let dir = try directory(root, "interrupt")
        let service = QFHistory(file: root.appendingPathComponent("interrupt-undo/records.json"))
        for i in 0..<18 { try file(dir, "text-\(i).txt", "Text \(i)") }
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try QFTree.scan(dir)
        }
        do {
            _ = try await cancelled.value
            throw QError("Cancelled scan completed.")
        } catch is CancellationError {}
        let batch = try QFSorter.preview(dir, rules: QFRule.defaults).batch
        let partial = Task.detached {
            try await service.apply(batch, undo: false) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let report = try await partial.value
        try check(report.cancelled && report.completed == 1, "Stop after in-flight move")
        let records = try await service.load()
        try check(records.count == 1 && records[0].moves.count == 1, "Only completed moves are logged")
        let original = root.appendingPathComponent("original")
        try fm.moveItem(at: dir, to: original)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        do {
            _ = try await service.apply(records[0], undo: true)
            throw QError("Replacement directory accepted.")
        } catch let error as QError {
            try check(error.message.contains("original folder"), "Reject a changed root")
        }
        try fm.moveItem(at: dir, to: root.appendingPathComponent("replacement"))
        try fm.moveItem(at: original, to: dir)
        _ = try await service.apply(records[0], undo: true)
        for i in 0..<18 { try verify(dir, "text-\(i).txt", "Text \(i)") }
        print("Cancellation, partial undo and root identity checks passed")
    }

    static func ruleContract() throws {
        struct Vector: Decodable {
            struct Rule: Decodable {
                let folder, ext, words, exclude: String
                let min_mb, days: Int
                let ignore, enabled: Bool
                let group: QFRule.Group

                var native: QFRule {
                    QFRule(enabled: enabled, folder: folder, extensions: ext, contains: words, exclude: exclude,
                           minimumMB: min_mb, days: days, ignore: ignore, group: group)
                }
            }
            let id, name, month: String
            let rules: [Rule]
            let size: Int64
            let age: Int
            let expected: String?
        }
        let url = URL(fileURLWithPath: "tests/fixtures/sorter.json")
        let cases = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: url))
        try check(!cases.isEmpty && cases.allSatisfy { !$0.id.isEmpty } &&
                  Set(cases.map(\.id)).count == cases.count, "Missing or duplicate example")
        for item in cases {
            let rules = try item.rules.filter(\.enabled).map { try QFRule.Matcher($0.native) }
            let ext = (item.name as NSString).pathExtension.lowercased()
            let match = rules.first { $0.matches(item.name.lowercased(), ext, bytes: item.size, age: item.age) }
            let folder = match?.ignore == true ? nil : match?.destination(ext: ext, month: item.month)
            try check(folder == item.expected, item.id)
        }
        print("Shared sorter examples passed · \(cases.count)")
    }

    static func profiles() throws {
        let legacy = Data(#"[{"id":"FEC9575D-2BBC-4AC5-976A-F78C3ECC3FEC","enabled":false,"folder":"Travel","extensions":"JPG","contains":"flight"}]"#.utf8)
        var book = try QFRuleBook.load(Data(), legacy: legacy)
        let original = book.selection
        let name = book.name
        try check(book.rules.count == 1 && book.rules[0].folder == "Travel" && !book.rules[0].enabled,
                  "Migrate the previous rules without dropping disabled filters")
        try check(book.rules[0].contains == "flight" && book.rules[0].minimumMB == 0 &&
                  book.rules[0].days == 0 && book.rules[0].group == .none, "Migration defaults")
        try check(!book.canName("", renaming: true) && !book.canName("A\nB", renaming: true), "Invalid profile")
        book.add(name.uppercased(), copying: true)
        try check(book.profiles.count == 1 && book.canName(name, renaming: true), "No duplicate names")
        book.add("Archive", copying: true)
        book.name = name
        try check(book.name == "Archive", "Reject duplicate on rename")
        book.name = "Älter"
        book.rules[0].days = 5
        book.rules[0].group = .year
        book.rules[0].enabled = true
        let copy = book.selection
        book.selection = original
        try check(book.rules[0].days == 0 && !book.rules[0].enabled, "Copy is independent")
        book.add("Scratch", copying: false)
        try check(book.rules.isEmpty, "New empty profile")
        let encoder = JSONEncoder()
        let saved = try encoder.encode(book)
        var read = try QFRuleBook.load(saved, legacy: Data("invalid".utf8))
        try check(read == book, "Persist empty profile and all rule types")
        read.removeCurrent()
        try check(read.selection == copy && read.name == "Älter" && read.rules[0].days == 5, "Select surviving profile")
        read.removeCurrent()
        read.removeCurrent()
        try check(read.profiles.count == 1 && read.selection == original, "Keep at least one profile")
        let previous = try QFRuleBook.load(Data(), legacy: Data("[]".utf8))
        try check(previous.rules.isEmpty, "Preserve an intentionally empty legacy profile")
        let future = Data(String(decoding: saved, as: UTF8.self)
            .replacingOccurrences(of: #""version":1"#, with: #""version":2"#).utf8)
        read.selection = UUID()
        let invalid = try encoder.encode(read)
        for data in [future, invalid, Data("invalid".utf8)] {
            try check((try? QFRuleBook.load(data, legacy: legacy)) == nil, "Never silently replace an unreadable book")
        }
        try check((try? QFRuleBook.load(Data(), legacy: Data("invalid".utf8))) == nil, "Malformed legacy storage")
    }

    static func interruptedFiling(_ root: URL) throws {
        // Recreate the state after a move when the user has renamed the
        // destination. Both directories stay inside the disposable fixture.
        let dir = try directory(root, "Resume filing")
        for occupied in [false, true] {
            let name = occupied ? "Notes" : "Journal"
            let folder = try directory(dir, name)
            let source = dir.appendingPathComponent("page.txt")
            try file(dir, "page.txt", "original")
            let preview = try QFSorter.preview(dir, rules: [QFRule(folder: name, extensions: "txt")])
            let parent = try QFSorter.openRoot(preview.batch.root)
            let child = try QFSorter.openRoot(preview.batch.root.appendingPathComponent(name))
            defer { close(parent.fd); close(child.fd) }
            try fm.moveItem(at: source, to: folder.appendingPathComponent("page.txt"))
            let renamed = dir.appendingPathComponent(name + " (revised)")
            try fm.moveItem(at: folder, to: renamed)
            if occupied { try file(dir, "page.txt", "new") }
            do {
                _ = try QFSorter.confirm(preview.available[0], from: parent.fd, to: child.fd, expected: child.identity)
                throw QError("Counted an interrupted move as complete.")
            } catch is QFSorter.UnconfirmedMove {
                try check(occupied, "An empty source name should be restored")
                try verify(renamed, "page.txt", "original")
            } catch let failure as QError {
                try check(!occupied && failure.message.contains("destination folder changed"), "Unexpected filing error")
                try check(try fm.contentsOfDirectory(atPath: renamed.path).isEmpty, "Interrupted move returned")
            }
            try verify(dir, "page.txt", occupied ? "new" : "original")
            try fm.removeItem(at: source)
        }
    }

    static func changedDestination(_ root: URL) async throws {
        let dir = try directory(root, "Change destination")
        try file(dir, "invoice.csv", "private")
        let work = try directory(dir, "Work")
        let old = dir.appendingPathComponent("Work before")
        let rules = [QFRule(folder: "Work/Reports", extensions: "csv")]
        let log = QFHistory(file: root.appendingPathComponent("swapped/records.json"))
        let preview = try QFSorter.preview(dir, rules: rules)
        try fm.moveItem(at: work, to: old)
        _ = try directory(dir, "Work")
        let moved = try await log.apply(preview.batch, undo: false)
        try check(moved.failed == 1 && moved.completed == 0, "A replaced parent must not receive the file")
        try check(try fm.contentsOfDirectory(atPath: work.path).isEmpty, "Do not create a child in a replacement")
        try verify(dir, "invoice.csv", "private")
        let plan = try QFSorter.preview(dir, rules: rules)
        _ = try directory(work, "Reports")
        let changed = try await log.apply(plan.batch, undo: false)
        try check(changed.failed == 1 && changed.completed == 0, "The new leaf was never previewed")
        try verify(dir, "invoice.csv", "private")
        let fresh = try QFSorter.preview(dir, rules: rules)
        try check(try await log.apply(fresh.batch, undo: false).completed == 1, "Confirm refreshed preview")
        try check(try await log.apply(fresh.batch, undo: true).completed == 1, "Undo refreshed preview")
    }

    static func groupedRules(_ root: URL) async throws {
        let dir = try directory(root, "Sort by date")
        let now = Date()
        let past = Date(timeIntervalSince1970: 1_700_000_000)
        for name in ["Notes", "Plan.CSV", "draft.csv", "private.csv", "tiny.csv", "later.csv"] {
            let item = dir.appendingPathComponent(name)
            try Data(repeating: 7, count: name == "tiny.csv" ? 1 : 1_048_576).write(to: item)
            try fm.setAttributes([.modificationDate: name == "later.csv" ? now.addingTimeInterval(86_400) : past],
                                 ofItemAtPath: item.path)
        }
        let rules = [
            QFRule(folder: "", extensions: "*", contains: "private", ignore: true),
            QFRule(folder: "Work/Reports", extensions: "csv", exclude: "draft", minimumMB: 1, days: 1, group: .month),
            QFRule(folder: "Other", extensions: "*", group: .type)
        ]
        let plan = try QFSorter.preview(dir, rules: rules)
        let targets = Dictionary(uniqueKeysWithValues: plan.available.map { ($0.name, $0.folder) })
        try check(targets == ["Plan.CSV": "Work/Reports/2023-11", "Notes": "Other", "draft.csv": "Other/csv",
                              "tiny.csv": "Other/csv", "later.csv": "Other/csv"], "Metadata and first match")
        let work = try directory(dir, "Work")
        let link = work.appendingPathComponent("Reports")
        let outside = try directory(root, "Elsewhere")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        let journal = QFHistory(file: root.appendingPathComponent("grouped/undo.json"))
        let first = try await journal.apply(plan.batch, undo: false)
        try check(first.completed == 4 && first.failed == 1, "Intermediate symlink refused")
        try check(try fm.contentsOfDirectory(atPath: outside.path).isEmpty, "No folder created through a link")
        try fm.removeItem(at: link)
        let second = try QFSorter.preview(dir, rules: rules)
        try check(try await journal.apply(second.batch, undo: false).completed == 1, "Month group created")
        try check(try await journal.apply(second.batch, undo: true).completed == 1, "Undo nested move")
        try check(try await journal.apply(plan.batch, undo: true).completed == 4, "Undo remaining groups")
        for name in targets.keys { try check(fm.fileExists(atPath: dir.appendingPathComponent(name).path), name) }
    }

    static func customRules(_ root: URL) async throws {
        let dir = try directory(root, "Sort selection")
        for rule in [QFRule(folder: "All", extensions: "."),
                     QFRule(folder: "All", extensions: " , ; ", contains: "draft"),
                     QFRule(folder: "All", extensions: "txt", contains: ";,"),
                     QFRule(folder: "All", extensions: "*.", contains: "photo"),
                     QFRule(folder: "All", extensions: "jpg", exclude: ";,"),
                     QFRule(folder: "All", extensions: "jpg", minimumMB: Int.max),
                     QFRule(folder: "All", extensions: "*", days: -1)] {
            try check((try? QFRule.Matcher(rule)) == nil, "A malformed filter must never widen a rule")
        }
        for path in ["/Outside", "Outside/", "x//y", "./y", "x/../y", "x/.Hidden", "x/a.app/b", "x/Bon:jour",
                     "x/bad.bundle/y", "..\\y", "x/ \t/y", "x/..//\u{301}", "x/\u{0}c", "a/b/c/d/e/f/g/h/i"] {
            try check(!QFSorter.validPath(path), "Reject \(path)")
        }
        try check(QFSorter.validPath("a/b/c/d/e/f/g/h") && !QFSorter.validPath("a/b/c/d/e/f/g/h", grouped: true),
                  "Allow eight levels including the final grouping")
        let originals = ["Invoice #5 A.PDF": "invoice", "Steuer % März.csv": "tax", "Résumé.pdf": "CV",
                         "Document": "plain", "Still downloading.partial": "partial", ".secret.csv": "hidden"]
        for (name, value) in originals { try file(dir, name, value) }
        let rules = [
            QFRule(enabled: false, folder: "Disabled", extensions: "*"),
            QFRule(folder: "Tax 2026", extensions: "*.pdf ; .CSV", contains: "INVOICE, steuer"),
            QFRule(folder: "Other", extensions: "pdf csv"),
            QFRule(folder: "Catch all", extensions: "*")
        ]
        let preview = try QFSorter.preview(dir, rules: rules)
        let destinations = Dictionary(uniqueKeysWithValues: preview.available.map { ($0.name, $0.folder) })
        try check(destinations == ["Invoice #5 A.PDF": "Tax 2026", "Steuer % März.csv": "Tax 2026",
                                   "Résumé.pdf": "Other", "Document": "Catch all"], "Rule order and filters")
        let chosen = preview.selection(["Invoice #5 A.PDF", "Résumé.pdf", ".secret.csv"])
        let broken = root.appendingPathComponent("invalid.json")
        try file(root, "invalid.json", "{truncated")
        let badHistory = QFHistory(file: broken)
        do {
            _ = try await badHistory.apply(chosen, undo: false)
            throw QError("Corrupt journal was overwritten.")
        } catch let error as QError { try check(error.message.contains("undo history"), "Corrupt journal refused") }
        try verify(root, "invalid.json", "{truncated")
        for (name, value) in originals { try verify(dir, name, value) }
        let log = QFHistory(file: root.appendingPathComponent("selection/records.json"))
        let report = try await log.apply(chosen, undo: false)
        try check(report.completed == 2 && report.failed == 0, "Move only selected files")
        try verify(dir, "Steuer % März.csv", "tax")
        try verify(dir, "Document", "plain")
        let tax = dir.appendingPathComponent("Tax 2026")
        let relocated = root.appendingPathComponent("outside-of-selection")
        try fm.moveItem(at: tax, to: relocated)
        try fm.createSymbolicLink(at: tax, withDestinationURL: relocated)
        let refused = try await log.apply(chosen, undo: true)
        try check(refused.completed == 1 && refused.failed == 1, "Undo refuses a symlink to the original folder")
        try verify(relocated, "Invoice #5 A.PDF", "invoice")
        try verify(dir, "Résumé.pdf", "CV")
        try fm.moveItem(at: tax, to: root.appendingPathComponent("retired-link"))
        try fm.moveItem(at: relocated, to: tax)
        try check(try await log.apply(chosen, undo: true).completed == 1, "Retry after removing link")
        for (name, value) in originals { try verify(dir, name, value) }
        print("Custom rules, selection, malformed history and redirected undo passed")
    }

    static func sameLengthChanges(_ root: URL) async throws {
        let dir = try directory(root, "Same-size edits")
        let name = "revised.txt"
        let source = dir.appendingPathComponent(name)
        let dest = dir.appendingPathComponent("Documents").appendingPathComponent(name)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        func write(_ value: String, to url: URL) throws {
            try Data(value.utf8).write(to: url)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        try write("before", to: source)
        let history = QFHistory(file: root.appendingPathComponent("changes/records.json"))
        let preview = try QFSorter.preview(dir, rules: QFRule.defaults)
        try write("edited", to: source)
        let refused = try await history.apply(preview.batch, undo: false)
        try check(refused.failed == 1 && refused.completed == 0, "Detect same-size edits after preview")
        try verify(dir, name, "edited")
        let current = try QFSorter.preview(dir, rules: QFRule.defaults)
        try check(try await history.apply(current.batch, undo: false).completed == 1, "Refreshed preview can move")
        try write("update", to: dest)
        let undo = try await history.apply(current.batch, undo: true)
        try check(undo.completed == 0 && undo.failed == 1, "Detect same-size edits before undo")
        try verify(dir, "Documents/" + name, "update")
        try check(!fm.fileExists(atPath: source.path), "Changed destination stays put")
        print("Same-length in-place edits with preserved modification dates refused on move and undo")
    }

    // Terminate a separate fixture process during the real operation, before
    // normal cancellation can compact the on-disk undo log.
    static func interruptedChild(_ root: URL) async throws {
        guard root.lastPathComponent.hasPrefix("FileTools-") else { throw QError("Expected fixture root") }
        let stage = try directory(root, "Restart")
        let dir = try directory(stage, "Files")
        for n in 0..<23 { try file(dir, "\(n).txt", "Payload \(n)") }
        let batch = try QFSorter.preview(dir, rules: QFRule.defaults).batch
        let history = QFHistory(file: stage.appendingPathComponent("undo.json"))
        _ = try await history.apply(batch, undo: false) { _ in
            if fm.fileExists(atPath: dir.appendingPathComponent("Documents/0.txt").path) { _exit(42) }
        }
        throw QError("Fixture process missed the interruption point")
    }

    // Two copies of the app can use the same journal. Run a second process
    // between the first process's write-ahead plan and final commit.
    static func competingWriter(_ root: URL) async throws {
        guard root.lastPathComponent.hasPrefix("FileTools-") else { throw QError("Expected fixture root") }
        let history = QFHistory(file: root.appendingPathComponent("Shared/undo.json"))
        let second = try QFSorter.preview(root.appendingPathComponent("Second"), rules: QFRule.defaults).batch
        let live = try await history.load()
        try check(live.count == 1, "Missing write-ahead record")
        var rejected = 0
        do { try await history.forget(live) }
        catch is QError { rejected += 1 }
        do { _ = try await history.apply(second, undo: false) }
        catch is QError { rejected += 1 }
        try file(root, "contended", String(rejected))
    }

    static func simultaneous(_ root: URL) async throws {
        let first = try directory(root, "First"), second = try directory(root, "Second")
        try file(first, "one.txt", "1")
        try file(second, "two.txt", "2")
        let journal = root.appendingPathComponent("Shared/undo.json")
        let history = QFHistory(file: journal)
        let batch = try QFSorter.preview(first, rules: QFRule.defaults).batch
        let result = try await history.apply(batch, undo: false) { _ in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = ["--competing-writer", root.path]
            if (try? process.run()) != nil { process.waitUntilExit() }
        }
        try check(result.completed == 1 && result.warning == nil, "First move did not complete")
        try verify(root, "contended", "2")
        try verify(second, "two.txt", "2")
        let next = QFHistory(file: journal)
        let retry = try QFSorter.preview(second, rules: QFRule.defaults).batch
        try check(try await next.apply(retry, undo: false).completed == 1, "Retry after unlock failed")
        try check(try await history.load().count == 2, "Lost a batch from undo history")
        for saved in try await next.load() {
            try check(try await history.apply(saved, undo: true).completed == 1, "Could not undo both moves")
        }
        try verify(first, "one.txt", "1")
        try verify(second, "two.txt", "2")
        print("Competing writes refused, retry and undo passed in two processes")
    }

    static func restart(_ root: URL) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["--interrupt-fixture", root.path]
        try process.run()
        process.waitUntilExit()
        try check(process.terminationStatus == 42, "Abrupt fixture exit")
        let stage = root.appendingPathComponent("Restart")
        let dir = stage.appendingPathComponent("Files")
        let moved = try fm.contentsOfDirectory(atPath: dir.appendingPathComponent("Documents").path).count
        try check(moved > 0 && moved < 23, "A partial move is on disk")
        let history = QFHistory(file: stage.appendingPathComponent("undo.json"))
        let saved = try await history.load()
        try check(saved.count == 1, "Undo plan survived process exit")
        let restored = try await history.apply(saved[0], undo: true)
        for n in 0..<23 { try verify(dir, "\(n).txt", "Payload \(n)") }
        try check(try await history.load().isEmpty, "Recovery log clears after restart")
        try check(restored.completed == moved && restored.alreadyInPlace == 23 - moved && restored.failed == 0,
                  "Count only actual restored files")
        print("Process exit and restart passed · \(moved) moved, \(restored.completed) restored, \(restored.alreadyInPlace) already in place, all 23 payloads verified")
    }

    static func browsing(_ root: URL) async throws {
        // Simulate back-to-back progress updates without assuming a device speed.
        let gate = QFProgressGate()
        try check(gate.accepts("Scanning · 256 items", at: 1), "First progress update")
        for i in 1...100 {
            try check(!gate.accepts("Scanning · \(i) items", at: 1.01), "Coalesce progress burst")
        }
        try check(gate.accepts("Comparing contents · 1 of 500 files", at: 1.02), "New phase is immediate")
        try check(gate.accepts("Comparing contents · 321 of 500 files", at: 1.15), "Later progress is visible")
        let last = QFPageWindow(count: 4_002, size: 4, page: 1_001)
        try check(last.pages == 1_001 && last.range == 4_000..<4_002, "Jump straight to last page")
        try check(QFPageWindow(count: 7, size: 4, page: 500).range == 4..<7, "Clamp after filtering")
        try check(QFPageWindow(count: 12, size: 4, page: 0).range == 0..<4, "Clamp before first page")
        try check(QFPageWindow(count: 0, size: 4, page: 1).range.isEmpty, "Empty result page")

        let dir = try directory(root, "Find among copies")
        for i in 0..<384 {
            let name = i == 383 ? "z-Project #383.txt" : "member-\(i).txt"
            try Data(repeating: UInt8(i % 8), count: 4096).write(to: dir.appendingPathComponent(name))
        }
        let all = try await QFDuplicates.scan(dir, similar: false)
        try check(all.groups.count == 8 && all.extraBytes == 376 * 4096, "Repeated content groups")
        let paths = all.groups.map { $0.files[0].url.path }
        try check(paths == paths.sorted(), "Equal-size groups preserve path order across scans")
        let hits = try await all.matchingGroups("  PROJECT #383 ")
        try check(hits.count == 1 && hits[0].files.count == 48, "Keep complete matching group")
        try check(hits[0].files[0].url.lastPathComponent == "z-Project #383.txt", "Matched member first")
        try check(try await all.matchingGroups("absent").isEmpty, "Empty query result")
        try check(try await all.matchingGroups("   ").count == 8, "Reset search")

        for phase in ["Scanning", "Comparing contents", "Checking"] {
            let operation = Task.detached {
                let cancel: QFProgress = { text in
                    if text.hasPrefix(phase) { withUnsafeCurrentTask { $0?.cancel() } }
                }
                switch phase {
                case "Scanning": _ = try QFTree.scan(dir, progress: cancel)
                case "Comparing contents": _ = try await QFDuplicates.scan(dir, similar: false, progress: cancel)
                default: _ = try QFSorter.preview(dir, rules: QFRule.defaults, progress: cancel)
                }
            }
            do {
                try await operation.value
                throw QError("Cancelled \(phase) delivered a result.")
            } catch is CancellationError {}
        }
        try check(try fm.contentsOfDirectory(atPath: dir.path).count == 384, "Cancellation kept original files")
        print("Burst progress, page jumps, 384-file search and mid-operation cancellation passed")
    }

    static func main() async throws {
        let args = CommandLine.arguments
        if args.count == 3 && args[1] == "--competing-writer" {
            try await competingWriter(URL(fileURLWithPath: args[2], isDirectory: true))
            return
        }
        if args.count == 3 && args[1] == "--interrupt-fixture" {
            try await interruptedChild(URL(fileURLWithPath: args[2], isDirectory: true))
            return
        }
        guard args.count == 2 || args.count == 3 else { throw QError("Pass a scratch directory and optional ffmpeg path.") }
        let scratch = URL(fileURLWithPath: args[1], isDirectory: true).resolvingSymlinksInPath()
        let root = try directory(scratch, "FileTools-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try disk(root)
        try diskAllocation(root)
        try largeMap(root)
        // Generate samples with the same helper that will decode them.
        try await duplicates(root, ffmpeg: args.count == 3 ? args[2] : Q.executable("ffmpeg")?.path)
        try await sorter(root)
        try await historyPrivacy(root)
        try await inheritedHistoryAccess(root)
        try await interruption(root)
        try ruleContract()
        try profiles()
        try interruptedFiling(root)
        try await changedDestination(root)
        try await groupedRules(root)
        try await customRules(root)
        try await restart(root)
        try await simultaneous(root)
        try await comparisonEdges(root)
        try await sameLengthChanges(root)
        try await browsing(root)
    }
}
