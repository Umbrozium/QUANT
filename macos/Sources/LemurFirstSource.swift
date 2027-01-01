import Darwin
import Foundation

/// LemurCam 1.8 reads its camera list once at launch. Its Shortcuts can only
/// select existing cameras. Limit this adapter to the tested release and never
/// replace or merge a user's camera list, even if it is empty or unreadable.
struct LemurFirstSource: Sendable {
    enum Status { case missing, saved, manual }

    // Matches LemurCam v1.8 Tests/Sources/CameraSourceCodableTests.swift.
    private struct Camera: Codable {
        struct RTSP: Codable { let url: String }
        enum Source: Codable { case rtsp(RTSP) }
        let id: UUID
        let name: String
        let sourceType: Source
        let createdAt: Date
        let updatedAt: Date
    }

    private static let file = "sources.json"
    private let folder: URL
    private let endpoint: BridgeCameraRelay

    /// The caller has already checked the app and extension signatures.
    init?(verifiedApp: URL, endpoint: BridgeCameraRelay,
          support: URL = .applicationSupportDirectory) {
        let info = verifiedApp.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: info),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["CFBundleShortVersionString"] as? String == "1.8",
              plist["CFBundleVersion"] as? String == "11" else { return nil }
        self.folder = support.appendingPathComponent("LemurCam", isDirectory: true)
        self.endpoint = endpoint
    }

    private func openFolder() throws -> Int32 {
        let dir = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0, QOwnerAccess.noACL(dir) else {
            close(dir)
            throw CocoaError(.fileReadNoPermission)
        }
        return dir
    }

    func status() -> Status {
        let dir: Int32
        do { dir = try openFolder() }
        catch let e as POSIXError where e.code == .ENOENT { return .missing }
        catch { return .manual }
        defer { close(dir) }
        let fd = openat(dir, Self.file, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .missing : .manual }
        defer { close(fd) }
        var info = stat()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_size <= 1024,
              info.st_mode & 0o077 == 0, QOwnerAccess.noACL(fd),
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 1025),
              let sources = try? decoder.decode([Camera].self, from: data),
              sources.count == 1, let first = sources.first, first.name == "QUANT",
              case .rtsp(let stream) = first.sourceType, stream.url == endpoint.url else { return .manual }
        return .saved
    }

    /// Called only during explicit setup while LemurCam is closed. Publish a
    /// complete owner-only file atomically, even if another window races us.
    func create() throws {
        do { try QOwnerAccess.makeDirectory(at: folder) }
        catch let e as POSIXError where e.code == .EEXIST {}
        let dir = try openFolder()
        defer { close(dir) }
        let tmp = ".quant-" + UUID().uuidString
        let fd = openat(dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd); _ = unlinkat(dir, tmp, 0) }
        var info = stat()
        guard fstat(fd, &info) == 0, QOwnerAccess.protect(fd, original: info) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let now = Date()
        let camera = Camera(id: UUID(), name: "QUANT", sourceType: .rtsp(.init(url: endpoint.url)),
                            createdAt: now, updatedAt: now)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: encoder.encode([camera]))
        guard renameatx_np(dir, tmp, dir, Self.file, UInt32(RENAME_EXCL)) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
