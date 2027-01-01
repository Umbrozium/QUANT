import Foundation
import CryptoKit
import Darwin
import UniformTypeIdentifiers
import os

// MARK: - Shared folder walk

typealias QFProgress = @Sendable (String) -> Void

// Keep progress publishing independent of file count. Always publish the
// first update of a new scan phase, even when two phases are close together.
struct QFProgressGate: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (phase: "", last: -Double.infinity))

    func accepts(_ value: String, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let phase = value.prefix { $0 != "·" }
        return state.withLock { state in
            guard state.phase != phase || now - state.last >= 0.1 else { return false }
            state = (String(phase), now)
            return true
        }
    }
}

private func qfSystemError(_ name: String, _ code: Int32 = errno) -> QError {
    QError("\(name) — \(String(cString: strerror(code)))")
}

// URL.resolvingSymlinksInPath() can spell /private/var as /var again.
// Resolve only the chosen root. Never re-resolve entries or saved move paths.
private func qfCanonicalRoot(_ selected: URL) throws -> URL {
    guard selected.isFileURL, selected.path.hasPrefix("/") else { throw QError("Choose a local folder.") }
    guard let path = realpath(selected.path, nil) else { throw qfSystemError(selected.lastPathComponent) }
    defer { free(path) }
    return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
}

private func qfOpenRoot(_ root: URL) throws -> (fd: Int32, identity: QFIdentity) {
    guard root.isFileURL, root.path.hasPrefix("/") else { throw QError("Choose a local folder.") }
    let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw qfSystemError(root.lastPathComponent) }
    var info = stat()
    guard fstat(fd, &info) == 0 else {
        let error = qfSystemError(root.lastPathComponent)
        close(fd)
        throw error
    }
    return (fd, QFIdentity(info))
}

struct QFStats {
    var files = 0
    var skipped = 0
    var bytes: Int64 = 0
}

enum QFFileSize {
    // A missing allocation value is possible on some volumes or if the file
    // becomes inaccessible during the scan. Zero is a valid allocation.
    static func bytes(logical: Int64, allocated: Int?) -> Int64 {
        guard let allocated, allocated >= 0 else { return logical }
        return Int64(allocated)
    }

    static func onDisk(_ url: URL, logical: Int64) -> Int64 {
        let allocated = try? url.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize
        return bytes(logical: logical, allocated: allocated)
    }
}

private enum QFWalk {
    // Foundation reports levels starting at one. Never follow links or cross a mount.
    static func scan(_ root: URL, hidden: Bool, disk: Bool, onDisk: Bool = false, progress: QFProgress,
                     accept: (URL, stat, Int, Int64) -> Bool) throws -> QFStats {
        let handle = try qfOpenRoot(root)
        defer { close(handle.fd) }
        var options: FileManager.DirectoryEnumerationOptions = hidden ? [] : [.skipsHiddenFiles]
        if !disk { options.insert(.skipsPackageDescendants) }
        var errors = 0
        guard let iterator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [], options: options,
            errorHandler: { _, _ in errors += 1; return true }
        ) else { throw QError("This folder could not be read.") }

        var stats = QFStats()
        var hardLinks = Set<QFIdentity>()
        var count = 0
        while let url = autoreleasepool(invoking: { iterator.nextObject() as? URL }) {
            try Task.checkCancellation()
            count += 1
            if count % 256 == 0 { progress(String(localized: "Scanning · \(count.formatted()) items")) }
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                stats.skipped += 1
                if url.hasDirectoryPath { iterator.skipDescendants() }
                continue
            }
            let isFolder = info.st_mode & S_IFMT == S_IFDIR
            guard info.st_dev == handle.identity.volume,
                  info.st_flags & UInt32(SF_DATALESS) == 0,
                  isFolder || info.st_mode & S_IFMT == S_IFREG else {
                if isFolder { iterator.skipDescendants() }
                stats.skipped += 1
                continue
            }
            if !disk && !isFolder {
                guard info.st_size > 0,
                      info.st_nlink <= 1 || hardLinks.insert(QFIdentity(info)).inserted else {
                    stats.skipped += 1
                    continue
                }
            }
            let bytes = isFolder ? 0 : (onDisk ? QFFileSize.onDisk(url, logical: info.st_size) : info.st_size)
            guard bytes >= 0, bytes <= Int64.max - stats.bytes else {
                throw QError("This folder is too large to measure. Choose a smaller folder.")
            }
            guard accept(url, info, iterator.level, bytes) else {
                if isFolder { iterator.skipDescendants() }
                stats.skipped += 1
                continue
            }
            if !isFolder {
                stats.files += 1
                stats.bytes += bytes
            }
        }
        try Task.checkCancellation()
        stats.skipped += errors
        return stats
    }
}

// MARK: - Disk map

struct QFTree {
    struct Node {
        let name: String
        let folder: Bool
        let parent: Int
        var bytes: Int64
        var children: [Int] = []
    }

    let id = UUID()
    let root: URL
    let onDisk: Bool
    let nodes: [Node]
    let largest: [Int]
    let stats: QFStats

    func url(_ index: Int) -> URL {
        var path = [String]()
        var current = index
        while current != 0 {
            path.append(nodes[current].name)
            current = nodes[current].parent
        }
        return path.reversed().reduce(root) { $0.appendingPathComponent($1, isDirectory: false) }
    }

    static func scan(_ selected: URL, hidden: Bool = false, onDisk: Bool = false,
                     progress: QFProgress = { _ in }) throws -> QFTree {
        let root = try qfCanonicalRoot(selected)
        var nodes = [Node(name: root.lastPathComponent, folder: true, parent: 0, bytes: 0)]
        var ancestors = [0]
        var largest = [Int]()
        let stats = try QFWalk.scan(root, hidden: hidden, disk: true, onDisk: onDisk, progress: progress) { url, info, level, bytes in
            guard level > 0, level <= ancestors.count else { return false }
            let parent = ancestors[level - 1]
            let folder = info.st_mode & S_IFMT == S_IFDIR
            let index = nodes.count
            nodes.append(Node(name: url.lastPathComponent, folder: folder,
                              parent: parent, bytes: bytes))
            nodes[parent].children.append(index)
            if folder {
                ancestors.removeLast(ancestors.count - level)
                ancestors.append(index)
            } else {
                largest.append(index)
                // Bound the extra storage needed for the largest-files view.
                if largest.count == 4096 {
                    largest.sort { nodes[$0].bytes > nodes[$1].bytes }
                    largest.removeLast(largest.count - 200)
                }
            }
            return true
        }
        progress(String(localized: "Building the map…"))
        for index in nodes.indices.reversed() {
            if index % 512 == 0 { try Task.checkCancellation() }
            if nodes[index].children.count > 1 {
                let sorted = nodes[index].children.sorted { nodes[$0].bytes > nodes[$1].bytes }
                nodes[index].children = sorted
            }
            if index > 0 {
                let parent = nodes[index].parent
                let size = nodes[index].bytes
                nodes[parent].bytes += size
            }
        }
        largest.sort { nodes[$0].bytes > nodes[$1].bytes }
        return QFTree(root: root, onDisk: onDisk, nodes: nodes, largest: Array(largest.prefix(200)), stats: stats)
    }

    struct Tile: Identifiable {
        let id: Int
        let index: Int?
        let size: Int64
        let rect: CGRect
    }

    // Bisect the longer edge in proportion to the measured sizes of both partitions.
    func tiles(in bounds: CGRect, at folder: Int) -> [Tile] {
        let node = nodes[folder]
        guard node.bytes > 0, bounds.width > 0, bounds.height > 0 else { return [] }
        var items: [(index: Int?, size: Int64)] = node.children.prefix(15).compactMap {
            nodes[$0].bytes > 0 ? ($0, nodes[$0].bytes) : nil
        }
        let other = node.bytes - items.reduce(0) { $0 + $1.size }
        if other > 0 { items.append((nil, other)) }
        var tiles = [Tile]()
        func split(_ range: Range<Int>, _ total: Int64, _ rect: CGRect) {
            if range.count == 1 {
                let item = items[range.lowerBound]
                tiles.append(Tile(id: range.lowerBound, index: item.index, size: item.size, rect: rect))
                return
            }
            var first: Int64 = 0
            var middle = range.lowerBound
            let half = Double(total) / 2
            while middle < range.upperBound - 1 {
                let next = first + items[middle].size
                if middle > range.lowerBound, abs(Double(next) - half) >= abs(Double(first) - half) { break }
                first = next
                middle += 1
            }
            let vertical = rect.width >= rect.height
            let amount = (vertical ? rect.width : rect.height) * CGFloat(first) / CGFloat(total)
            let parts = rect.divided(atDistance: amount, from: vertical ? .minXEdge : .minYEdge)
            split(range.lowerBound..<middle, first, parts.slice)
            split(middle..<range.upperBound, total - first, parts.remainder)
        }
        split(items.indices, node.bytes, bounds)
        return tiles
    }
}

// MARK: - Duplicate finder

struct QFDuplicates {
    struct Entry {
        let url: URL
        let stamp: QFStamp

        func digest() throws -> SHA256.Digest {
            let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { throw qfSystemError(url.lastPathComponent) }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, stamp.matches(info) else {
                throw QError("This file changed during the scan.")
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            var remaining = stamp.size
            var hash = SHA256()
            while remaining > 0 {
                try Task.checkCancellation()
                let count = Int(min(remaining, 1_048_576))
                guard let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: count) }),
                      !chunk.isEmpty else { throw QError("Could not read the entire file.") }
                hash.update(data: chunk)
                remaining -= Int64(chunk.count)
            }
            guard fstat(fd, &info) == 0, stamp.matches(info) else {
                throw QError("This file changed during the scan.")
            }
            return hash.finalize()
        }

        var media: Bool {
            let ext = url.pathExtension.lowercased()
            return QFPrint.photos.contains(ext) || QFPrint.videos.contains(ext)
        }
    }

    struct Group {
        let exact: Bool
        var files: [Entry]
    }

    let id = UUID()
    var groups = [Group]()
    var stats = QFStats()
    var unreadableMedia = 0
    var extraBytes: Int64 = 0

    // Keep every sibling in a matching group for comparison, but put the
    // matching names on its first page, even for large groups.
    func matchingGroups(_ query: String) async throws -> [Group] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return groups }
        try Task.checkCancellation()
        let job = Task.detached(priority: .userInitiated) { [groups] in
            var matches = [Group]()
            for group in groups {
                var hits = [Entry]()
                var rest = [Entry]()
                for file in group.files {
                    try Task.checkCancellation()
                    if file.url.lastPathComponent.localizedStandardContains(term) { hits.append(file) }
                    else { rest.append(file) }
                }
                if !hits.isEmpty { matches.append(Group(exact: group.exact, files: hits + rest)) }
            }
            return matches
        }
        return try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
    }

    static func scan(_ selected: URL, hidden: Bool = false, similar: Bool,
                     progress: QFProgress = { _ in }) async throws -> QFDuplicates {
        let root = try qfCanonicalRoot(selected)
        var result = QFDuplicates()
        var sizes = [Int64: [Entry]]()
        result.stats = try QFWalk.scan(root, hidden: hidden, disk: false, progress: progress) { url, info, _, _ in
            if info.st_mode & S_IFMT == S_IFREG {
                sizes[info.st_size, default: []].append(Entry(url: url, stamp: QFStamp(info)))
            }
            return true
        }

        var visual = [Entry]()
        var checked = 0
        let candidates = sizes.values.reduce(0) { $0 + ($1.count > 1 ? $1.count : 0) }
        for size in sizes.keys.sorted(by: >) {
            try Task.checkCancellation()
            guard let entries = sizes.removeValue(forKey: size) else { continue }
            if entries.count == 1 {
                if similar && entries[0].media { visual.append(entries[0]) }
                continue
            }
            var hashes = [SHA256.Digest: [Entry]]()
            for item in entries {
                try Task.checkCancellation()
                checked += 1
                if checked % 32 == 1 || size > 1_048_576 {
                    progress(String(localized: "Comparing contents · \(checked.formatted()) of \(candidates.formatted()) files"))
                }
                do {
                    let digest = try item.digest()
                    hashes[digest, default: []].append(item)
                } catch is CancellationError { throw CancellationError() }
                catch { result.stats.skipped += 1 }
            }
            // Dictionary iteration changes between scans. Preserve the size
            // ranking and use each group's first path as a stable tiebreaker
            // for paging and for choosing visual comparison representatives.
            var ordered = [(path: String, files: [Entry])]()
            for bucket in hashes.values {
                try Task.checkCancellation()
                guard bucket.count > 1 || (similar && bucket[0].media) else { continue }
                let files = bucket.sorted { $0.url.path < $1.url.path }
                ordered.append((files[0].url.path, files))
            }
            ordered.sort { $0.path < $1.path }
            for (_, files) in ordered {
                try Task.checkCancellation()
                if files.count > 1 {
                    result.extraBytes += Int64(files.count - 1) * size
                    result.groups.append(Group(exact: true, files: files))
                }
                if similar, let file = files.first(where: { $0.media }) { visual.append(file) }
            }
        }

        // Represent each exact group only once when looking for visual similarities.
        var prints = [QFPrint]()
        var groups = [Group]()
        for (index, item) in visual.enumerated() {
            try Task.checkCancellation()
            if index % 8 == 0 || QFPrint.videos.contains(item.url.pathExtension.lowercased()) {
                progress(String(localized: "Comparing images and video · \(index + 1) of \(visual.count)"))
            }
            do {
                let key = try await QFPrint.read(item)
                if let match = prints.firstIndex(where: { $0.similar(to: key) }) {
                    groups[match].files.append(item)
                } else {
                    prints.append(key)
                    groups.append(Group(exact: false, files: [item]))
                }
            } catch is CancellationError { throw CancellationError() }
            catch { result.unreadableMedia += 1 }
        }
        try Task.checkCancellation()
        result.groups += groups.filter { $0.files.count > 1 }
        return result
    }
}

// MARK: - Sort preview and safe moves

struct QFMove: Codable, Identifiable, Equatable {
    var id: String { name }
    let name: String
    let folder: String
    var stamp: QFStamp
}

struct QFBatch: Codable, Identifiable, Equatable {
    var id = UUID()
    var date = Date()
    let root: URL
    let identity: QFIdentity
    var moves: [QFMove]
    // Absent in older undo journals. Each folder is recorded once per plan.
    var destinations: [String: QFIdentity]?
}

struct QFPreview {
    let batch: QFBatch
    let blocked: [String: String]
    let skipped: Int
    let available: [QFMove]
    let availableNames: Set<String>
    let conflicts: [QFMove]

    // Prepare these once on the scan task. Re-rendering a sheet or selecting
    // every file must not rebuild large arrays and sets on the main actor.
    init(batch: QFBatch, blocked: [String: String], skipped: Int) {
        self.batch = batch
        self.blocked = blocked
        self.skipped = skipped
        available = blocked.isEmpty ? batch.moves : batch.moves.filter { blocked[$0.name] == nil }
        availableNames = Set(available.map(\.name))
        conflicts = blocked.isEmpty ? [] : batch.moves.filter { blocked[$0.name] != nil }
    }

    func selection(_ names: Set<String>) -> QFBatch {
        var selected = batch
        selected.moves = names == availableNames ? available : available.filter { names.contains($0.name) }
        return selected
    }
}

struct QFMoveReport {
    let root: URL
    let undo: Bool
    var completed = 0
    var alreadyInPlace = 0
    var failed = 0
    var cancelled = false
    var details = [String]()
    var warning: String?
}

enum QFSorter {
    static func valid(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.first != UInt8(ascii: ".") && !name.utf8.contains(UInt8(ascii: "/"))
            && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func isPackage(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext, conformingTo: .directory) else { return false }
        return type.conforms(to: .bundle) || type.conforms(to: .package)
    }

    static func validFolder(_ name: String) -> Bool {
        valid(name) && !name.contains(":") && !name.contains("\\") && !name.hasSuffix(".")
            && name == name.trimmingCharacters(in: .whitespaces) && name.utf8.count <= 240 && !isPackage(name)
    }

    static func validPath(_ path: String, grouped: Bool = false) -> Bool {
        guard !path.isEmpty, path.utf8.count < PATH_MAX else { return false }
        let parts = path.components(separatedBy: "/")
        // All three desktop versions allow eight levels including the group.
        return parts.count <= (grouped ? 7 : 8) && parts.allSatisfy(validFolder)
    }

    static func openRoot(_ root: URL) throws -> (fd: Int32, identity: QFIdentity) {
        let path = root.path
        let protected = ["/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/dev", "/private/etc"]
        guard path != "/", !protected.contains(where: { path == $0 || path.hasPrefix($0 + "/") }),
              !root.pathComponents.contains(where: isPackage) else {
            throw QError("Choose a personal folder outside system and app folders.")
        }
        let values = try root.resourceValues(forKeys: [.isPackageKey, .isVolumeKey])
        guard values.isPackage != true, values.isVolume != true else {
            throw QError("Choose an ordinary folder inside this volume.")
        }
        return try qfOpenRoot(root)
    }

    // Work relative to open directory handles. A symlink cannot redirect a move.
    private static func openDestination(_ path: String, in parent: Int32, volume: dev_t,
                                        create: Bool, folders: inout [String: QFIdentity]) throws -> Int32? {
        guard validPath(path) else { throw QError("Invalid destination folder.") }
        var current: Int32?
        var prefix = ""
        defer { if let current { close(current) } }
        for component in path.components(separatedBy: "/") {
            prefix += "/" + component
            let expected = folders[prefix]
            // Only reuse a directory seen in the preview or created earlier
            // in this same batch. A new occupant needs a fresh preview.
            guard let next = try child(component, in: current ?? parent, volume: volume,
                                       create: create && expected == nil) else {
                if expected != nil { throw QError("A destination folder changed. Preview the moves again.") }
                return nil
            }
            if let current { close(current) }
            current = next.fd
            if let expected {
                guard next.identity == expected else {
                    throw QError("A destination folder changed. Preview the moves again.")
                }
            } else {
                folders[prefix] = next.identity
            }
        }
        let result = current
        current = nil
        return result
    }

    private static func child(_ name: String, in parent: Int32, volume: dev_t,
                              create: Bool) throws -> (fd: Int32, identity: QFIdentity)? {
        if create, mkdirat(parent, name, 0o755) != 0 {
            if errno == EEXIST { throw QError("A destination folder changed. Preview the moves again.") }
            throw qfSystemError(name)
        }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if !create && errno == ENOENT { return nil }
            throw qfSystemError(name)
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == volume, info.st_flags & UInt32(SF_DATALESS) == 0 else {
            close(fd)
            throw QError("This destination is unavailable or on a different volume.")
        }
        return (fd, QFIdentity(info))
    }

    private static func conflict(_ item: QFMove, _ fd: Int32, folders: inout [String: QFIdentity]) -> String? {
        do {
            guard let destination = try openDestination(item.folder, in: fd, volume: item.stamp.identity.volume,
                                                        create: false, folders: &folders) else { return nil }
            defer { close(destination) }
            var info = stat()
            if fstatat(destination, item.name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return String(localized: "Already exists") }
            if errno != ENOENT { return String(localized: "Destination unavailable") }
            return nil
        } catch { return String(localized: "Folder unavailable") }
    }

    static func preview(_ selected: URL, rules: [QFRule], progress: QFProgress = { _ in }) throws -> QFPreview {
        let root = try qfCanonicalRoot(selected)
        let matchers = try rules.filter(\.enabled).map(QFRule.Matcher.init)
        guard !matchers.isEmpty else { throw QError("Enable at least one sorting rule.") }
        let handle = try openRoot(root)
        defer { close(handle.fd) }
        var batch = QFBatch(root: root, identity: handle.identity, moves: [])
        var folders = [String: QFIdentity]()
        var blocked = [String: String]()
        var skipped = 0
        let ignored: Set<String> = ["part", "crdownload", "tmp", "download", "partial", "icloud"]
        let now = Date()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        func month(_ date: Date) -> String {
            let parts = calendar.dateComponents([.year, .month], from: date)
            return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
        }
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [],
                                                                  options: .skipsHiddenFiles)
        for (index, url) in entries.enumerated() {
            try Task.checkCancellation()
            if index % 256 == 0 { progress(String(localized: "Checking · \(index.formatted()) of \(entries.count.formatted()) items")) }
            let name = url.lastPathComponent
            let ext = url.pathExtension.lowercased()
            let key = name.lowercased()
            var info = stat()
            guard valid(name), !ignored.contains(ext),
                  fstatat(handle.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_dev == handle.identity.volume, info.st_mode & S_IFMT == S_IFREG,
                  info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0, info.st_nlink == 1 else {
                skipped += 1
                continue
            }
            let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                                + Double(info.st_mtimespec.tv_nsec) / 1e9)
            let age = Int(max(0, now.timeIntervalSince(modified)) / 86_400)
            guard let rule = matchers.first(where: { $0.matches(key, ext, bytes: info.st_size, age: age) }),
                  !rule.ignore else {
                skipped += 1
                continue
            }
            let folder = rule.destination(ext: ext, month: month(modified))
            let move = QFMove(name: name, folder: folder, stamp: QFStamp(info))
            if let reason = conflict(move, handle.fd, folders: &folders) { blocked[name] = reason }
            batch.moves.append(move)
        }
        try Task.checkCancellation()
        batch.destinations = folders
        batch.moves.sort { ($0.folder, $0.name) < ($1.folder, $1.name) }
        let result = QFPreview(batch: batch, blocked: blocked, skipped: skipped)
        try Task.checkCancellation()
        return result
    }

    private static func matchingStamp(_ item: QFMove, in fd: Int32, checkRevision: Bool = true) -> QFStamp? {
        var info = stat()
        guard fstatat(fd, item.name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_nlink == 1,
              item.stamp.matches(info, checkRevision: checkRevision) else { return nil }
        return QFStamp(info)
    }

    /// An open directory handle remains valid if Finder moves the folder.
    /// Check that the selected tree still leads to that same folder.
    private static func stillAttached(_ item: QFMove, under root: Int32, expected: QFIdentity?) -> Bool {
        let fd = openat(root, item.folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        return fstat(fd, &info) == 0 && QFIdentity(info) == expected
    }

    struct UnconfirmedMove: Error { let record: QFMove }

    static func move(_ item: QFMove, root: Int32, undo: Bool, folders: inout [String: QFIdentity]) throws -> QFMove? {
        guard valid(item.name), validPath(item.folder) else { throw QError("Invalid path.") }
        // An interrupted move may already be in its original location.
        if undo, matchingStamp(item, in: root, checkRevision: false) != nil { return nil }
        guard undo || matchingStamp(item, in: root) != nil else {
            throw QError("The original changed or is no longer available.")
        }
        guard let destination = try openDestination(item.folder, in: root, volume: item.stamp.identity.volume,
                                                   create: !undo, folders: &folders) else { throw QError("The folder is missing.") }
        defer { close(destination) }
        let from = undo ? destination : root
        let to = undo ? root : destination
        guard matchingStamp(item, in: from) != nil else { throw QError("The file is missing or has changed.") }
        // A separate exists check is insufficient if another app creates the file concurrently.
        guard renameatx_np(from, item.name, to, item.name, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw QError("A file with this name already exists.") }
            throw qfSystemError(item.folder)
        }
        guard !undo else { return item }
        return try confirm(item, from: root, to: destination, expected: folders["/" + item.folder])
    }

    // A successful rename updates ctime. Only record the new time for the
    // same file with its original size and modification time intact.
    static func confirm(_ item: QFMove, from: Int32, to: Int32, expected: QFIdentity?) throws -> QFMove {
        guard let stamp = matchingStamp(item, in: to, checkRevision: false) else {
            throw UnconfirmedMove(record: item)
        }
        var moved = item
        moved.stamp = stamp
        guard stillAttached(moved, under: from, expected: expected) else {
            // Return just the unchanged file through the original handles.
            // An occupied source name must survive, even during rollback.
            guard matchingStamp(moved, in: to) != nil,
                  renameatx_np(to, item.name, from, item.name, UInt32(RENAME_EXCL)) == 0 else {
                throw UnconfirmedMove(record: moved)
            }
            throw QError("A destination folder changed. Preview the moves again.")
        }
        return moved
    }
}

// One writer across windows and processes. Persist the plan first so even a
// partially completed operation can be reversed after an app restart.
actor QFHistory {
    static let shared = QFHistory(file: URL.applicationSupportDirectory
        .appending(path: "QUANT/Sorter/undo.json"))
    private let file: URL

    init(file: URL) { self.file = file }

    func load() throws -> [QFBatch] {
        try load(in: AT_FDCWD)
    }

    private func load(in directory: Int32) throws -> [QFBatch] {
        let path = directory == AT_FDCWD ? file.path : file.lastPathComponent
        let fd = openat(directory, path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return [] }
            let code = errno
            throw qfSystemError(String(localized: "Cannot read the undo history"), code)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
            throw QError("The undo history is not a regular file owned by this user.")
        }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            return try JSONDecoder().decode([QFBatch].self, from: handle.readToEnd() ?? Data())
        } catch { throw QError("Cannot read the undo history. \(error.localizedDescription)") }
    }

    // Store atomically replaces the journal, so the stable lock belongs to
    // its parent. Hold this descriptor for the whole plan, move and commit.
    private func lockDirectory() throws -> Int32 {
        let parent = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw qfSystemError(String(localized: "Cannot open the undo folder")) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid() else {
            close(directory)
            throw QError("The undo folder is not owned by this user.")
        }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(directory)
            if code == EWOULDBLOCK {
                throw QError("Another copy of QUANT is sorting files. Wait for it to finish and try again.")
            }
            throw qfSystemError(String(localized: "Cannot lock the undo folder"), code)
        }
        // The journal has its own QUANT/Sorter directory in Application
        // Support. Never apply this to the folder the user is organising.
        guard QOwnerAccess.protect(directory, original: info) else {
            close(directory)
            throw QError("QUANT couldn’t keep the undo history private. Check permissions in Application Support.")
        }
        return directory
    }

    private func store(_ batches: [QFBatch], in directory: Int32) throws {
        // Create the temporary journal privately before writing any paths into it.
        let name = ".undo-" + UUID().uuidString
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let code = errno
            throw qfSystemError(String(localized: "Cannot create the undo history"), code)
        }
        var published = false
        defer {
            close(fd)
            if !published { _ = unlinkat(directory, name, 0) }
        }
        var created = stat()
        guard fstat(fd, &created) == 0, QOwnerAccess.protect(fd, original: created) else {
            throw QError("QUANT couldn’t keep the undo history private. Check permissions in Application Support.")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: JSONEncoder().encode(batches))
        try handle.synchronize()
        guard renameat(directory, name, directory, file.lastPathComponent) == 0 else {
            let code = errno
            throw qfSystemError(String(localized: "Cannot save the undo history"), code)
        }
        published = true
    }

    // A changed or newer batch must remain recoverable after confirmation.
    func forget(_ confirmed: [QFBatch]) throws {
        let directory = try lockDirectory()
        defer { close(directory) }
        let history = try load(in: directory)
        let snapshots = Dictionary(confirmed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard !history.contains(where: { entry in
            if let snapshot = snapshots[entry.id] { return snapshot != entry }
            return false
        }) else { throw QError("The undo history changed. Review it before forgetting.") }
        let retained = history.filter { snapshots[$0.id] == nil }
        if retained.count != history.count { try store(retained, in: directory) }
    }

    func apply(_ selection: QFBatch, undo: Bool, progress: QFProgress = { _ in }) throws -> QFMoveReport {
        try Task.checkCancellation()
        let directory = try lockDirectory()
        defer { close(directory) }
        var history = try load(in: directory)
        var batch: QFBatch
        if undo {
            guard let saved = history.first(where: { $0.id == selection.id }) else {
                throw QError("This move is no longer in the undo history.")
            }
            batch = saved
        } else {
            guard !history.contains(where: { $0.id == selection.id }) else {
                throw QError("This preview was already used. Create a new one.")
            }
            batch = selection
            batch.date = Date()
        }
        guard !batch.moves.isEmpty else { throw QError("Select files to move.") }
        let handle = try QFSorter.openRoot(batch.root)
        defer { close(handle.fd) }
        guard handle.identity == batch.identity else {
            throw QError("The original folder has changed. No files were moved.")
        }
        if !undo {
            // A crash can leave this write-ahead plan on disk before the new
            // change times are known. Recovery still checks identity, size and mtime.
            var plan = batch
            for i in plan.moves.indices { plan.moves[i].stamp.revision = nil }
            history.insert(plan, at: 0)
            try store(history, in: directory)
        }

        var report = QFMoveReport(root: batch.root, undo: undo)
        var folders = batch.destinations ?? [:]
        var pending = batch
        pending.moves = []
        for (index, move) in batch.moves.enumerated() {
            if Task.isCancelled {
                report.cancelled = true
                if undo { pending.moves += batch.moves[index...] }
                break
            }
            if index % 16 == 0 {
                progress(undo ? String(localized: "Restoring · \(index + 1) of \(batch.moves.count) files") : String(localized: "Moving · \(index + 1) of \(batch.moves.count) files"))
            }
            do {
                if let moved = try QFSorter.move(move, root: handle.fd, undo: undo, folders: &folders) {
                    report.completed += 1
                    if !undo { pending.moves.append(moved) }
                } else {
                    report.alreadyInPlace += 1
                }
            } catch let unconfirmed as QFSorter.UnconfirmedMove {
                // Preserve an undo record even when the file cannot be
                // returned immediately. Stop before moving another file.
                pending.moves.append(unconfirmed.record)
                report.failed += 1
                report.warning = String(localized: "Sorting stopped while moving \(move.name). Check the original folder and undo history before continuing.")
                break
            } catch {
                report.failed += 1
                if report.details.count < 10 {
                    report.details.append("\(move.name) — \(error.localizedDescription)")
                }
                if undo { pending.moves.append(move) }
            }
        }
        history.removeAll { $0.id == batch.id }
        pending.destinations = folders
        if !pending.moves.isEmpty { history.insert(pending, at: 0) }
        do { try store(history, in: directory) }
        catch {
            let detail = String(localized: "The undo log still includes the full plan. \(error.localizedDescription)")
            report.warning = [report.warning, detail].compactMap { $0 }.joined(separator: "\n")
        }
        return report
    }
}

// Page bounds are shared by all three file tools.
struct QFPageWindow {
    let page: Int
    let pages: Int
    let range: Range<Int>

    init(count: Int, size: Int, page requested: Int) {
        let step = max(1, size)
        pages = max(0, count - 1) / step + 1
        page = min(pages, max(1, requested))
        let first = (page - 1) * step
        range = first..<(first + min(step, max(0, count - first)))
    }
}
