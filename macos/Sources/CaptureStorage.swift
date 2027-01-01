import Darwin
import Foundation

// Only this private namespace is inspected for interrupted sessions. A locked
// marker keeps another running QUANT instance out of the recovery list.
final class CaptureRecordingStage: Sendable {
    enum Kind: Sendable {
        case screen, microphone

        fileprivate var rootName: String {
            switch self {
            case .screen: ".quant-recordings"
            case .microphone: ".quant-microphone-recordings"
            }
        }

        fileprivate var rootTag: String {
            switch self {
            case .screen: "QUANT recording staging v1\n"
            case .microphone: "QUANT microphone staging v1\n"
            }
        }

        fileprivate var recordingName: String {
            switch self {
            case .screen: "recording.mp4"
            case .microphone: "recording.wav"
            }
        }

        fileprivate var files: [String] {
            self == .screen ? [recordingName, CaptureRecordingStage.tailName] : [recordingName]
        }
    }

    private static let rootMarker = ".quant-owner-v1"
    private static let sessionMarker = ".quant-session-v1"
    private static let tailName = "tail.mp4"
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let fileFlags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC

    let folder: URL
    let recording: URL
    let tail: URL
    private let root: URL
    private let kind: Kind
    private let id: String
    private let rootFD: Int32
    private let directoryFD: Int32
    private let markerFD: Int32

    private static var unavailable: QError {
        QError("This output folder cannot keep recordings private. Choose a local folder with owner-only permissions, or open the output folder in Finder.")
    }

    private static func info(_ fd: Int32) -> stat? {
        var value = stat()
        return fstat(fd, &value) == 0 ? value : nil
    }

    private static func entry(_ fd: Int32, _ name: String) -> stat? {
        var value = stat()
        return fstatat(fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0 ? value : nil
    }

    private static func same(_ lhs: stat?, _ rhs: stat?) -> Bool {
        guard let lhs, let rhs else { return false }
        return lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
    }

    private static func directory(_ value: stat?) -> Bool {
        guard let value else { return false }
        return value.st_mode & S_IFMT == S_IFDIR && value.st_uid == geteuid()
            && value.st_mode & 0o777 == 0o700
    }

    private static func regular(_ value: stat?) -> Bool {
        guard let value else { return false }
        return value.st_mode & S_IFMT == S_IFREG && value.st_uid == geteuid() && value.st_nlink == 1
    }

    private static func privateDirectory(_ fd: Int32) -> Bool {
        directory(info(fd)) && QOwnerAccess.noACL(fd)
    }

    private static func tag(_ id: String) -> String {
        "QUANT recording session v1\n\(id)\n"
    }

    private static func matchesMarker(_ fd: Int32, tag: String) -> Bool {
        let expected = Array(tag.utf8)
        guard let value = info(fd), regular(value), value.st_mode & 0o077 == 0, QOwnerAccess.noACL(fd),
              value.st_size == expected.count, lseek(fd, 0, SEEK_SET) == 0 else { return false }
        var bytes = [UInt8](repeating: 0, count: expected.count)
        let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        return count == expected.count && bytes == expected
    }

    private static func createMarker(in fd: Int32, name: String, tag: String) throws -> Int32 {
        let marker = openat(fd, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard marker >= 0 else { throw unavailable }
        guard QOwnerAccess.clearACL(marker), fchmod(marker, 0o600) == 0 else {
            close(marker)
            throw unavailable
        }
        let bytes = Array(tag.utf8)
        let count = bytes.withUnsafeBytes { write(marker, $0.baseAddress, $0.count) }
        guard count == bytes.count, matchesMarker(marker, tag: tag) else {
            close(marker)
            throw unavailable
        }
        return marker
    }

    private static func openRoot(_ root: URL, kind: Kind, create: Bool) throws -> Int32 {
        let made = create && mkdir(root.path, 0o700) == 0
        if create && !made && errno != EEXIST { throw unavailable }
        let fd = open(root.path, directoryFlags)
        guard fd >= 0 else { throw unavailable }
        do {
            if made && !QOwnerAccess.clearACL(fd) { throw unavailable }
            guard privateDirectory(fd) else { throw unavailable }
            if made {
                let marker = try createMarker(in: fd, name: rootMarker, tag: kind.rootTag)
                close(marker)
            }
            let marker = openat(fd, rootMarker, fileFlags)
            guard marker >= 0 else { throw unavailable }
            defer { close(marker) }
            guard matchesMarker(marker, tag: kind.rootTag) else { throw unavailable }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    init(output: URL, kind: Kind = .screen) throws {
        let root = output.appendingPathComponent(kind.rootName, isDirectory: true)
        let id = UUID().uuidString
        let folder = root.appendingPathComponent(id, isDirectory: true)
        let rootFD = try Self.openRoot(root, kind: kind, create: true)
        guard mkdirat(rootFD, id, 0o700) == 0 else {
            close(rootFD)
            throw Self.unavailable
        }
        let fd = openat(rootFD, id, Self.directoryFlags)
        guard fd >= 0, QOwnerAccess.clearACL(fd), Self.privateDirectory(fd) else {
            if fd >= 0 { close(fd) }
            close(rootFD)
            throw Self.unavailable
        }
        let markerFD: Int32
        do {
            markerFD = try Self.createMarker(in: fd, name: Self.sessionMarker, tag: Self.tag(id))
        } catch {
            close(fd)
            close(rootFD)
            throw error
        }
        guard flock(markerFD, LOCK_EX | LOCK_NB) == 0 else {
            close(markerFD)
            close(fd)
            close(rootFD)
            throw Self.unavailable
        }
        self.root = root
        self.kind = kind
        self.id = id
        self.folder = folder
        self.recording = folder.appendingPathComponent(kind.recordingName)
        self.tail = folder.appendingPathComponent(Self.tailName)
        self.rootFD = rootFD
        self.directoryFD = fd
        self.markerFD = markerFD
    }

    private func intact() -> Bool {
        var path = stat()
        return Self.privateDirectory(rootFD) && Self.privateDirectory(directoryFD)
            && lstat(root.path, &path) == 0 && Self.same(path, Self.info(rootFD))
            && Self.same(Self.entry(rootFD, id), Self.info(directoryFD))
            && Self.same(Self.entry(directoryFD, Self.sessionMarker), Self.info(markerFD))
            && Self.matchesMarker(markerFD, tag: Self.tag(id))
    }

    // Secure a file before publishing it. Never follow links or change a file
    // shared through another hard link.
    private func protect(_ name: String, matching expected: stat? = nil) throws -> stat? {
        guard intact(), kind.files.contains(name) else { throw Self.unavailable }
        let fd = openat(directoryFD, name, Self.fileFlags)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw Self.unavailable }
        defer { close(fd) }
        guard let value = Self.info(fd), Self.regular(value),
              expected == nil || Self.same(expected, value),
              QOwnerAccess.protect(fd, original: value),
              let secured = Self.info(fd), Self.regular(secured),
              Self.same(secured, Self.entry(directoryFD, name)) else { throw Self.unavailable }
        return secured
    }

    // Reserve the audio file before any samples are written. The containing
    // directory has already been checked for inherited ACLs.
    func reserveRecording() throws -> stat {
        guard kind == .microphone, intact() else { throw Self.unavailable }
        let name = kind.recordingName
        let fd = openat(directoryFD, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.unavailable }
        var reserved = false
        defer {
            if !reserved, let value = Self.info(fd), Self.regular(value), value.st_size == 0,
               Self.same(value, Self.entry(directoryFD, name)) {
                _ = unlinkat(directoryFD, name, 0)
            }
            close(fd)
        }
        guard let created = Self.info(fd), QOwnerAccess.protect(fd, original: created),
              let value = Self.info(fd), Self.regular(value),
              Self.same(value, Self.entry(directoryFD, name)) else { throw Self.unavailable }
        reserved = true
        return value
    }

    func checkTailAvailable() throws {
        guard kind == .screen, intact() else { throw Self.unavailable }
        var value = stat()
        guard fstatat(directoryFD, Self.tailName, &value, AT_SYMLINK_NOFOLLOW) != 0,
              errno == ENOENT else { throw Self.unavailable }
    }

    func publish(_ source: URL, to destination: URL, ifUnchanged expected: stat? = nil) throws -> Bool {
        let name = source.lastPathComponent
        guard source.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path,
              let value = try protect(name, matching: expected), intact(),
              Self.same(value, Self.entry(directoryFD, name)) else { throw Self.unavailable }
        // Open the chosen output itself. Require the exact private root we
        // began in and publish relative to this descriptor, even across a rename.
        let output = open(destination.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard output >= 0 else { throw Self.unavailable }
        defer { close(output) }
        let leaf = destination.lastPathComponent
        guard destination.isFileURL, !["", "/", ".", ".."].contains(leaf), !leaf.utf8.contains(0),
              Self.same(Self.entry(output, kind.rootName), Self.info(rootFD)) else { throw Self.unavailable }
        if renameatx_np(directoryFD, name, output, leaf, UInt32(RENAME_EXCL)) == 0 {
            return true
        }
        if errno == EEXIST { return false }
        throw QError("The finished recording could not be moved. Review it in the output folder. \(String(cString: strerror(errno)))")
    }

    func recordingIdentity(matching expected: stat? = nil) throws -> stat? {
        try protect(kind.recordingName, matching: expected)
    }

    // The original is redundant only after a successful extended movie has
    // been published. Leave it alone if anything changed.
    func removeOriginal(ifUnchanged original: stat?) {
        guard let original, intact(), let current = Self.entry(directoryFD, kind.recordingName),
              Self.same(original, current), Self.regular(current), current.st_size == original.st_size,
              current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
              current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec else { return }
        _ = unlinkat(directoryFD, kind.recordingName, 0)
    }

    private func removeEmptySession() {
        guard intact(),
              let entries = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
              entries == [Self.sessionMarker] else { return }
        guard unlinkat(directoryFD, Self.sessionMarker, 0) == 0 else { return }
        _ = unlinkat(rootFD, id, AT_REMOVEDIR)
    }

    deinit {
        removeEmptySession()
        close(markerFD)
        close(directoryFD)
        close(rootFD)
    }

    private static func isInterrupted(in rootFD: Int32, id: String, kind: Kind) -> Bool {
        guard UUID(uuidString: id)?.uuidString == id else { return false }
        let fd = openat(rootFD, id, directoryFlags)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard privateDirectory(fd) else { return false }
        let marker = openat(fd, sessionMarker, fileFlags)
        guard marker >= 0 else { return false }
        defer { close(marker) }
        guard regular(info(marker)), flock(marker, LOCK_EX | LOCK_NB) == 0,
              matchesMarker(marker, tag: tag(id)),
              same(info(marker), entry(fd, sessionMarker)) else { return false }
        return kind.files.contains { regular(entry(fd, $0)) }
    }

    static func interrupted(in output: URL, kind: Kind = .screen) throws -> [URL] {
        let root = output.appendingPathComponent(kind.rootName, isDirectory: true)
        var path = stat()
        if lstat(root.path, &path) != 0 && errno == ENOENT { return [] }
        let fd = try openRoot(root, kind: kind, create: false)
        defer { close(fd) }
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        let interrupted = try names.filter { name in
            try Task.checkCancellation()
            return isInterrupted(in: fd, id: name, kind: kind)
        }
        guard lstat(root.path, &path) == 0, same(path, info(fd)) else { throw unavailable }
        return interrupted.map { root.appendingPathComponent($0, isDirectory: true) }
    }
}
