import AppKit
import Darwin
import UniformTypeIdentifiers

// Keep the number of views bounded even when thousands of items were dropped.
struct RecoveryPage {
    static let size = 5
    let total: Int
    let range: Range<Int>
    let indices: [Int]
    var lastPage: Int { max(0, total - 1) / Self.size }

    init(count: Int, page: Int, failures: [Int]? = nil) {
        let total = failures?.count ?? count
        let start = min(max(0, page), max(0, total - 1) / Self.size) * Self.size
        let range = start..<min(total, start + Self.size)
        self.total = total
        self.range = range
        indices = failures.map { Array($0[range]) } ?? Array(range)
    }
}

// A published copy remains successful even if its metadata needs attention.
struct RecoveryCopy {
    let url: URL
    let warning: String?

    init(_ url: URL, warning: String? = nil) {
        self.url = url
        self.warning = warning
    }
}

// Keep successful copies when resuming an interrupted job or retrying failed items.
struct RecoveryBatch {
    private(set) var results: [Result<RecoveryCopy, Error>] = []
    private(set) var queue: [Int] = []
    private(set) var processed = 0

    var failures: [Int] {
        results.indices.filter { index in
            if case .failure = results[index] { return true }
            return false
        }
    }

    var current: Int? { queue.indices.contains(processed) ? queue[processed] : nil }

    mutating func prepare(count: Int) {
        queue = failures + Array(results.count..<count)
        processed = 0
    }

    mutating func record(_ result: Result<RecoveryCopy, Error>) {
        guard let index = current else { return }
        if index == results.count { results.append(result) }
        else { results[index] = result }
        processed += 1
    }
}

enum RecoveryDropTarget {
    case sources, destination

    func accepts(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy(RecoveryDisk.local) else { return false }
        return self == .sources || urls.count == 1
    }
}

// Keep directory walks, metadata reads and file operations off the UI thread.
actor RecoveryDisk {
    private let fm = FileManager.default
    private let restoreFlags: @Sendable (Int32, UInt32) -> Int32

    private let makeStage: @Sendable (URL) throws -> QExportStage

    init(restoreFlags: @escaping @Sendable (Int32, UInt32) -> Int32 = { fchflags($0, $1) },
         makeStage: @escaping @Sendable (URL) throws -> QExportStage = { try QExportStage(in: $0, allowAlias: false) }) {
        self.restoreFlags = restoreFlags
        self.makeStage = makeStage
    }
    // For a batch of same-named backups avoid trying every occupied number
    // again. The original name is always tried first and every rename is exclusive.
    private var nextNumber: [URL: Int] = [:]

    struct Snapshot: Equatable {
        let device: UInt64
        let inode: UInt64
        let size: UInt64?
        let modified: Date?
        let type: FileAttributeType?

        init(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let dev = attributes[.systemNumber] as? NSNumber,
                  let ino = attributes[.systemFileNumber] as? NSNumber else {
                throw QError("Could not verify the identity of \(url.lastPathComponent).")
            }
            device = dev.uint64Value
            inode = ino.uint64Value
            size = (attributes[.size] as? NSNumber)?.uint64Value
            modified = attributes[.modificationDate] as? Date
            type = attributes[.type] as? FileAttributeType
        }

        func sameItem(as other: Snapshot) -> Bool { device == other.device && inode == other.inode }
    }

    struct AppInfo: Equatable {
        let url: URL
        let bundle: Snapshot
        let metadata: Snapshot
        let binary: Snapshot?
        let bundleID: String
        let version: String
        let executable: String
    }

    struct Match: Identifiable {
        let url: URL
        let size: String
        var id: URL { url }
    }

    struct Report {
        let app: AppInfo
        let size: String
        let matches: [Match]
        let restriction: String?
    }

    private func kind(_ url: URL) throws -> FileAttributeType? {
        try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
    }

    // Darwin path APIs discard a file URL's authority. Never reinterpret a remote URL as a local path.
    static func local(_ url: URL) -> Bool {
        url.isFileURL && ["", "localhost"].contains(url.host?.lowercased() ?? "") &&
            url.path.hasPrefix("/") && !url.path.contains("\0")
    }

    private func executableSnapshot(_ name: String, in contents: URL) -> Snapshot? {
        guard !["", ".", ".."].contains(name), !name.contains("/"), !name.contains("\0"),
              name.utf8.count <= 1024 else { return nil }
        let directory = contents.appendingPathComponent("MacOS", isDirectory: true)
        let file = directory.appendingPathComponent(name, isDirectory: false)
        guard (try? kind(directory)) == .typeDirectory, let binary = try? Snapshot(file),
              binary.type == .typeRegular, fm.isExecutableFile(atPath: file.path) else { return nil }
        return binary
    }

    // Read the plist as data. Never load the selected bundle or run its executable.
    private func describe(_ url: URL) throws -> AppInfo {
        guard Self.local(url), url.pathExtension.lowercased() == "app" else {
            throw QError("Choose a local macOS application.")
        }
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        let plist = contents.appendingPathComponent("Info.plist", isDirectory: false)
        let bundle = try Snapshot(url)
        guard bundle.type == .typeDirectory, try kind(contents) == .typeDirectory else {
            throw QError("Choose a macOS application directly, without using a link or alias.")
        }
        let metadata = try Snapshot(plist)
        guard metadata.type == .typeRegular else { throw QError("This application has no regular Info.plist.") }
        let handle = try FileHandle(forReadingFrom: plist)
        defer { try? handle.close() }
        let limit = 2 * 1024 * 1024
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit,
              let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundlePackageType"] as? String == "APPL" else {
            throw QError("This application has an invalid or unusually large Info.plist.")
        }
        let version = info["CFBundleShortVersionString"] as? String ?? info["CFBundleVersion"] as? String
        let executable = info["CFBundleExecutable"] as? String ?? ""
        return AppInfo(url: url, bundle: bundle, metadata: metadata,
                       binary: executableSnapshot(executable, in: contents),
                       bundleID: info["CFBundleIdentifier"] as? String ?? "",
                       version: version ?? String(localized: "Unknown"), executable: executable)
    }

    // The identifier is supplied by the selected app. Only allow literal, bounded path components.
    private func validID(_ value: String) -> Bool {
        value.utf8.count <= 220 && value.contains(".") &&
            value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty } &&
            value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                (97...122).contains($0) || $0 == 45 || $0 == 46 || $0 == 95 }
    }

    private func restriction(for app: AppInfo) -> String? {
        let path = app.url.path
        let identifier = app.bundleID.lowercased()
        guard validID(app.bundleID) else { return String(localized: "The app has no usable bundle identifier.") }
        if identifier.hasPrefix("com.apple.") || path.hasPrefix("/System/") {
            return String(localized: "Apple and system apps are protected.")
        }
        if identifier == Bundle.main.bundleIdentifier?.lowercased() || path == Bundle.main.bundleURL.path {
            return String(localized: "QUANT can’t move itself to the Trash.")
        }
        guard app.binary != nil else { return String(localized: "The app’s executable could not be verified.") }
        let locations = ["/Applications", fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        guard locations.contains(app.url.deletingLastPathComponent().path),
              app.url.resolvingSymlinksInPath().path == path,
              (try? app.url.resourceValues(forKeys: [.isVolumeKey]).isVolume) != true else {
            return String(localized: "Only apps directly inside /Applications or ~/Applications can be moved to the Trash.")
        }
        guard fm.isDeletableFile(atPath: path) else {
            return String(localized: "You don’t have permission to move this app.")
        }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).isEmpty ||
            NSWorkspace.shared.runningApplications.contains(where: { $0.executableURL?.path.hasPrefix(path + "/") == true }) {
            return String(localized: "Quit the app and its helpers, then refresh.")
        }
        return nil
    }

    private func measuredSize(_ url: URL) throws -> String {
        var bytes: Int64 = 0
        var partial = false
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        if try kind(url) == .typeRegular {
            guard let count = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return String(localized: "Unknown") }
            bytes = Int64(count)
        } else {
            guard let entries = fm.enumerator(at: url, includingPropertiesForKeys: Array(keys), errorHandler: { _, _ in
                partial = true
                return true
            }) else { return String(localized: "Unknown") }
            for case let file as URL in entries {
                try Task.checkCancellation()
                guard let values = try? file.resourceValues(forKeys: keys) else {
                    partial = true
                    continue
                }
                if values.isRegularFile == true {
                    guard let size = values.fileSize, size <= Int64.max - bytes else {
                        partial = true
                        continue
                    }
                    bytes += Int64(size)
                }
            }
        }
        let result = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return partial ? String(localized: "\(result) (partial)") : result
    }

    func inspect(_ url: URL, library: URL? = nil) throws -> Report {
        try Task.checkCancellation()
        let app = try describe(url)
        let size = try measuredSize(url)
        var matches: [Match] = []
        if validID(app.bundleID), let base = library ?? fm.urls(for: .libraryDirectory, in: .userDomainMask).first,
           (try? kind(base)) == .typeDirectory {
            for (category, suffix) in [("Application Support", ""), ("Caches", ""), ("Preferences", ".plist"),
                                       ("Saved Application State", ".savedState"), ("Logs", ""), ("WebKit", ""),
                                       ("HTTPStorages", "")] {
                try Task.checkCancellation()
                let directory = base.appendingPathComponent(category)
                let item = directory.appendingPathComponent(app.bundleID + suffix)
                guard (try? kind(directory)) == .typeDirectory, let type = try? kind(item),
                      type == .typeRegular || type == .typeDirectory else { continue }
                let size = (try? measuredSize(item)) ?? String(localized: "Unknown")
                matches.append(Match(url: item, size: size))
            }
        }
        try Task.checkCancellation()
        return Report(app: app, size: size, matches: matches, restriction: restriction(for: app))
    }

    func validateForTrash(_ app: AppInfo) throws {
        try Task.checkCancellation()
        guard try describe(app.url) == app else {
            throw QError("The selected app changed. Inspect it again before continuing.")
        }
        if let reason = restriction(for: app) { throw QError(verbatim: reason) }
        guard try Snapshot(app.url) == app.bundle else { throw QError("The selected app changed. Inspect it again.") }
    }

    func trash(_ app: AppInfo) throws {
        try validateForTrash(app)
        try Task.checkCancellation()
        try fm.trashItem(at: app.url, resultingItemURL: nil)
    }

    // copyfile supports cancellation during a large file as well as between directory entries.
    private func copy(_ source: URL, to staging: URL) throws {
        guard let state = copyfile_state_alloc() else { throw POSIXError(.ENOMEM) }
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { _, stage, _, _, _, _ in
            Task.isCancelled || stage == COPYFILE_ERR ? COPYFILE_QUIT : COPYFILE_CONTINUE
        }
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB),
                                 unsafeBitCast(callback, to: UnsafeRawPointer.self)) == 0 else {
            throw QError("Could not prepare the copy.")
        }
        let flags = UInt32(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW)
        if copyfile(source.path, staging.path, state, flags) != 0 {
            let code = errno
            try Task.checkCancellation()
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    private let lockFlags = UInt32(UF_IMMUTABLE | UF_APPEND)

    // A Finder lock survives copyfile. Only the private clone may be temporarily
    // unlocked, and its descriptor keeps the lock tied to that inode after rename.
    private func unlockCopy(_ staged: URL) throws -> (fd: Int32, flags: UInt32)? {
        var attributes = stat()
        guard lstat(staged.path, &attributes) == 0 else { throw POSIXError(.ENOENT) }
        guard attributes.st_flags & lockFlags != 0 else { return nil }
        let fd = open(staged.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard fchflags(fd, attributes.st_flags & ~lockFlags) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return (fd, attributes.st_flags)
    }

    private func discardStage(_ stage: QExportStage) {
        stage.discard()
        guard stage.isOriginal else { return }
        // An interrupted directory copy can already contain locked files and read-only
        // folders. Only adjust our own private copies, never links or their targets.
        guard let items = fm.enumerator(at: stage.workspace, includingPropertiesForKeys: nil) else { return }
        for case let file as URL in items {
            var status = stat()
            guard lstat(file.path, &status) == 0, status.st_uid == geteuid() else { continue }
            let mode = status.st_mode & S_IFMT
            guard mode == S_IFDIR || (mode == S_IFREG && status.st_nlink == 1) else { continue }
            if status.st_flags & lockFlags != 0 { _ = lchflags(file.path, status.st_flags & ~lockFlags) }
            if mode == S_IFDIR { _ = lchmod(file.path, 0o700) }
        }
        stage.discard()
    }

    private func inTrash(_ url: URL) -> Bool {
        url.pathComponents.contains { [".trash", ".trashes"].contains($0.lowercased()) }
    }

    // A folder's modification date and size change with each successful copy.
    // Pin its resolved path and identity across the batch, including retries.
    struct Destination: Equatable {
        let url: URL
        let device: UInt64
        let inode: UInt64
    }

    struct DestinationChanged: LocalizedError {
        var errorDescription: String? { String(localized: "The destination changed. Check the folder and choose it again.") }
    }

    private func destinationFolder(_ folder: URL, matching expected: Destination?) throws -> Destination {
        guard Self.local(folder) else { throw QError("Choose a local destination folder in Finder.") }
        guard !inTrash(folder) else { throw QError("Choose a destination folder outside the Trash.") }
        let destination = folder.resolvingSymlinksInPath()
        guard !inTrash(destination) else { throw QError("Choose a destination folder outside the Trash.") }
        guard let item = try? Snapshot(destination), item.type == .typeDirectory else {
            if expected != nil { throw DestinationChanged() }
            throw QError("Choose a folder, not a file or an app.")
        }
        let checked = Destination(url: destination, device: item.device, inode: item.inode)
        if let expected, checked != expected { throw DestinationChanged() }
        guard (try? destination.resourceValues(forKeys: [.isPackageKey]).isPackage) != true else {
            throw QError("Choose a folder, not a file or an app.")
        }
        guard fm.isWritableFile(atPath: destination.path) else {
            throw QError("QUANT can’t write to this destination. Choose a folder you can save files in.")
        }
        return checked
    }

    private func ancestors(of folder: URL) throws -> [Snapshot] {
        var current = folder
        var result: [Snapshot] = []
        while true {
            result.append(try Snapshot(current))
            if current.path == "/" { return result }
            current.deleteLastPathComponent()
        }
    }

    // Validate the entire selection before the first write. Even the first file
    // must not land inside a folder selected later in the same batch.
    @discardableResult
    func checkDestination(_ folder: URL, for sources: [URL], matching expected: Destination? = nil) throws -> Destination {
        try Task.checkCancellation()
        let destination = try destinationFolder(folder, matching: expected)
        let parents = try ancestors(of: destination.url)
        for source in sources {
            try Task.checkCancellation()
            // Report missing or unreadable sources individually during the copy.
            guard Self.local(source), let item = try? Snapshot(source), item.type == .typeDirectory else { continue }
            guard !parents.contains(where: { $0.sameItem(as: item) }) else {
                throw QError("Choose a destination outside the selected folders.")
            }
        }
        return destination
    }

    private func sourceProblem(_ source: URL) -> QError {
        if inTrash(source) {
            return QError("Can’t read this item in the Trash. Select it in Finder and choose File → Put Back.")
        }
        return QError("Can’t read this source. Reconnect the backup drive or choose an item you can open in Finder.")
    }

    func recover(_ source: URL, to folder: URL, matching expected: Destination? = nil) throws -> RecoveryCopy {
        try Task.checkCancellation()
        guard Self.local(source), !["", "/", ".", ".."].contains(source.lastPathComponent) else {
            throw QError("Choose local files or folders from Finder.")
        }
        let checked = try destinationFolder(folder, matching: expected)
        let destination = checked.url
        guard let original = try? Snapshot(source) else { throw sourceProblem(source) }
        let type = original.type
        guard type == .typeRegular || type == .typeDirectory else {
            throw QError("Choose a file or folder directly, without using a symbolic link.")
        }
        if type == .typeDirectory {
            guard ![".trash", ".trashes"].contains(source.lastPathComponent.lowercased()),
                  source.deletingLastPathComponent().lastPathComponent.lowercased() != ".trashes",
                  (try? source.resourceValues(forKeys: [.isVolumeKey]).isVolume) != true else {
                throw QError("Select individual items inside the Trash or backup volume.")
            }
            guard try !ancestors(of: destination).contains(where: { $0.sameItem(as: original) }) else {
                throw QError("Choose a destination outside the selected folder.")
            }
        }
        // A Finder rename during copy must not leave the private workspace
        // inside the old destination. Publish through the pinned directory.
        let stage = try makeStage(destination)
        defer { discardStage(stage) }
        if type == .typeDirectory, try ancestors(of: stage.workspace).contains(where: { $0.sameItem(as: original) }) {
            throw QError("Choose a destination outside the selected folder.")
        }
        let staged = stage.dataURL
        do {
            try copy(source, to: staged)
        } catch let error as POSIXError {
            switch error.code {
            case .EACCES, .EPERM, .ENOENT: throw sourceProblem(source)
            case .ENOSPC, .EDQUOT: throw QError("Not enough space. Free up space or choose another destination.")
            case .EROFS: throw QError("The destination is read-only. Choose a writable folder.")
            default: throw error
            }
        }
        try Task.checkCancellation()
        // A large copy may span a drive change. Recheck before publishing it.
        _ = try destinationFolder(folder, matching: checked)
        // This checks the selected item. Changes inside a folder may not alter
        // its own metadata, so a live folder copy is best effort.
        guard try Snapshot(source) == original, try kind(staged) == type else {
            throw QError("The source changed while it was being copied. Try again.")
        }
        let lock = try unlockCopy(staged)
        defer { if let lock { close(lock.fd) } }
        let preferred = destination.appendingPathComponent(source.lastPathComponent, isDirectory: type == .typeDirectory)
        var stem = source.deletingPathExtension().lastPathComponent
        var suffix = source.pathExtension.isEmpty ? "" : "." + source.pathExtension
        var number = 1
        for _ in 1...10000 {
            try Task.checkCancellation()
            let counter = " (\(number))"
            // An unusually long extension can itself exhaust the name budget.
            if number > 1, counter.utf8.count + suffix.utf8.count + stem.prefix(1).utf8.count > 255 {
                stem = source.lastPathComponent
                suffix = ""
            }
            let ending = counter + suffix
            while number > 1, !stem.isEmpty, stem.utf8.count + ending.utf8.count > 255 { stem.removeLast() }
            let name = (stem.isEmpty ? "Restored" : stem) + ending
            let target = number == 1 ? preferred : destination.appendingPathComponent(name, isDirectory: type == .typeDirectory)
            do {
                _ = try stage.publish(staged, to: target)
                if nextNumber.count >= 256 { nextNumber.removeAll(keepingCapacity: true) }
                nextNumber[preferred] = number > 1 ? number + 1 : nil
                if let lock, restoreFlags(lock.fd, lock.flags) != 0 {
                    return RecoveryCopy(target, warning: String(localized: "macOS couldn’t restore the Finder lock. Check the copy in Finder."))
                }
                return RecoveryCopy(target)
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                number = number == 1 ? nextNumber[preferred] ?? 2 : number + 1
            }
        }
        throw QError("No unused file name was available in this folder.")
    }
}
