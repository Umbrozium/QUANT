import Foundation

struct MacResult: Identifiable {
    let url: URL
    let modified: Date
    let bytes: Int
    var id: URL { url }

    /// Keep scans shallow and bounded even if the user picks a large existing folder.
    static func scan(_ folder: URL) throws -> ([Self], Bool) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: folder.path) { return ([], false) }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
                                          .fileSizeKey, .contentModificationDateKey, .isPackageKey]
        var problem: Error?
        try Task.checkCancellation()
        guard let paths = fm.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                       options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                       errorHandler: { _, error in problem = error; return true }) else {
            throw QError("Could not read the output folder.")
        }
        var files: [Self] = []
        var count = 0
        for case let url as URL in paths {
            try Task.checkCancellation()
            count += 1
            if count > 10_000 { break }
            let values: URLResourceValues
            do { values = try url.resourceValues(forKeys: keys) }
            catch {
                problem = error
                if url.hasDirectoryPath { paths.skipDescendants() }
                continue
            }
            // skipDescendants on a file can skip the next unrelated directory.
            // Foundation already skips package contents and does not descend into links.
            if values.isSymbolicLink == true || values.isPackage == true { continue }
            if values.isDirectory == true {
                if paths.level >= 3 { paths.skipDescendants() }
                continue
            }
            guard values.isRegularFile == true, !["tmp", "part", "temp", "download"].contains(url.pathExtension.lowercased()) else { continue }
            files.append(Self(url: url, modified: values.contentModificationDate ?? .distantPast, bytes: values.fileSize ?? 0))
        }
        if let problem, files.isEmpty { throw problem }
        // Preserve a stable page even when a batch shares the same modification date.
        let sorted = files.sorted {
            $0.modified == $1.modified ? $0.url.path.utf8.lexicographicallyPrecedes($1.url.path.utf8)
                : $0.modified > $1.modified
        }
        return (Array(sorted.prefix(500)), files.count > 500 || count > 10_000 || problem != nil)
    }
}
