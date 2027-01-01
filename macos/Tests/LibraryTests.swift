import Foundation

@main enum LibraryTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("results")
        let sameDate = Date(timeIntervalSince1970: 1_700_000_000)
        for path in ["a.txt", "B.txt", "one/two/inner.pdf", "one/two/three/deep.txt",
                     ".stages/partial.txt", "make.TMP", "preview.part", "next.download"] {
            let url = folder.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0]).write(to: url)
            try fm.setAttributes([.modificationDate: sameDate], ofItemAtPath: url.path)
        }
        let outside = root.appendingPathComponent("outside.txt")
        try Data([1]).write(to: outside)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("link.txt"), withDestinationURL: outside)
        let other = root.appendingPathComponent("private")
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        try Data([1]).write(to: other.appendingPathComponent("unrelated.txt"))
        try fm.createSymbolicLink(at: folder.appendingPathComponent("folder-link"), withDestinationURL: other)
        let (files, partial) = try MacResult.scan(folder)
        precondition(!partial && files.map { $0.url.lastPathComponent } == ["B.txt", "a.txt", "inner.pdf"])
        for index in 0..<501 {
            let url = folder.appendingPathComponent("item-\(index).txt")
            try Data([2]).write(to: url)
            try fm.setAttributes([.modificationDate: sameDate.addingTimeInterval(Double(index + 1))], ofItemAtPath: url.path)
        }
        let (limited, truncated) = try MacResult.scan(folder)
        precondition(truncated && limited.count == 500 && limited.first?.url.lastPathComponent == "item-500.txt")
        precondition(limited.last?.url.lastPathComponent == "item-1.txt")
        print("PASS library ordering, scan depth, hidden stages, links, incomplete downloads and 500-file limit.")
    }
}
