import Darwin
import Foundation

/// A saved source in LemurCam needs the same URL on subsequent runs. This
/// address never grants phone pairing and is only listened on after approval.
struct BridgeCameraRelay: Codable, Equatable, Sendable {
    enum Status: String, Decodable { case ready, playing, busy, error, unsupported }
    let port: Int
    let token: String
    var url: String { "rtsp://127.0.0.1:\(port)/\(token)" }

    private var valid: Bool {
        (20000...48000).contains(port) && token.utf8.count == 48 &&
            token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Keep a private local file, not a synced preference or a command-line
    /// argument. Concurrent windows must agree on the first address.
    static func load(renew: Bool = false, in folder: URL = URL.applicationSupportDirectory
        .appending(path: "QUANT/Camera", directoryHint: .isDirectory)) throws -> Self {
        let fm = FileManager.default
        try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try QOwnerAccess.makeDirectory(at: folder) }
        catch let e as POSIXError where e.code == .EEXIST {}
        let dir = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              QOwnerAccess.noACL(dir), flock(dir, LOCK_EX | LOCK_NB) == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        let name = "LemurCam.json"
        if !renew {
            let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd >= 0 {
                defer { close(fd) }
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_uid == geteuid(), info.st_mode & 0o077 == 0, QOwnerAccess.noACL(fd),
                      info.st_size <= 256, info.st_nlink == 1,
                      let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 257),
                      let saved = try? JSONDecoder().decode(Self.self, from: data), saved.valid else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return saved
            }
            guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
        }
        let token = (0..<24).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        let fresh = Self(port: .random(in: 20000...48000), token: token)
        let tmp = UUID().uuidString
        let fd = openat(dir, tmp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd); _ = unlinkat(dir, tmp, 0) }
        guard fstat(fd, &info) == 0, QOwnerAccess.protect(fd, original: info) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: JSONEncoder().encode(fresh))
        guard renameat(dir, tmp, dir, name) == 0 else { throw CocoaError(.fileWriteUnknown) }
        return fresh
    }
}
