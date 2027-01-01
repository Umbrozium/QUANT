import CoreServices
import Darwin
import Foundation

/// A private, same-volume workspace for one export. Foundation places the work
/// outside the selected folder, so a Finder rename cannot strand half a PDF
/// there. The final rename and collision check operate on the original folder.
final class QExportStage: Sendable {
    // Captures, rendered audio and QR payloads are private. General exports
    // such as a CSS palette retain their normal file creation permissions.
    enum Access: Sendable { case standard, ownerOnly }
    private let access: Access
    let directory: URL
    let workspace: URL
    private let destination: Int32
    private let scratch: Int32
    private let cleanup = NSLock()
    private static let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC

    private static func error() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    init(in parent: URL, allowAlias: Bool = true, access: Access = .standard) throws {
        self.access = access
        try Task.checkCancellation()
        directory = parent
        let folder = open(parent.path, Self.flags | (allowAlias ? 0 : O_NOFOLLOW))
        guard folder >= 0 else { throw Self.error() }
        do {
            let temporary = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                         appropriateFor: parent.resolvingSymlinksInPath(), create: true)
            let fd = open(temporary.path, Self.flags | O_NOFOLLOW)
            guard fd >= 0 else {
                let error = Self.error()
                _ = rmdir(temporary.path)
                throw error
            }
            do {
                var value = stat()
                guard fstat(fd, &value) == 0, QOwnerAccess.protect(fd, original: value) else {
                    throw QError("Choose an output volume that supports private temporary folders.")
                }
                destination = folder
                workspace = temporary
                scratch = fd
            } catch {
                close(fd)
                _ = rmdir(temporary.path)
                throw error
            }
        } catch {
            close(folder)
            throw error
        }
    }

    private func matches(_ fd: Int32, _ url: URL, follow: Bool = false) -> Bool {
        var original = stat(), current = stat()
        let status = follow ? stat(url.path, &current) : lstat(url.path, &current)
        return status == 0 && fstat(fd, &original) == 0 &&
            original.st_dev == current.st_dev && original.st_ino == current.st_ino
    }

    var isOriginal: Bool { matches(scratch, workspace) }

    // Downloads also request early cleanup on cancellation and app quit.
    // The open descriptor keeps our identity valid until the last release.
    func discard() {
        cleanup.withLock {
            if isOriginal { try? FileManager.default.removeItem(at: workspace) }
        }
    }

    deinit {
        discard()
        close(scratch)
        close(destination)
    }

    var dataURL: URL { workspace.appendingPathComponent("data") }

    func writer() throws -> FileHandle {
        let fd = openat(scratch, dataURL.lastPathComponent, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, access == .ownerOnly ? 0o600 : 0o666)
        guard fd >= 0 else { throw Self.error() }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Move a verified helper result to its matching category under the
    /// selected output root. Anchor directory creation and the final rename
    /// to open descriptors so a link can't redirect either operation.
    func publishInCategory(_ result: URL, to output: URL) throws -> URL {
        try Task.checkCancellation()
        let folder = output.deletingLastPathComponent()
        let category = folder.lastPathComponent
        guard !category.isEmpty, !category.hasPrefix("."), !category.contains("/"), !category.utf8.contains(0),
              result.deletingLastPathComponent().lastPathComponent == category,
              matches(destination, folder.deletingLastPathComponent(), follow: true) else {
            throw QError("The output folder changed during export. Choose the folder again.")
        }
        guard mkdirat(destination, category, 0o777) == 0 || errno == EEXIST else { throw Self.error() }
        let fd = openat(destination, category, Self.flags | O_NOFOLLOW)
        guard fd >= 0 else { throw QError("The output folder changed during export. Choose the folder again.") }
        defer { close(fd) }
        return try publish(result, to: output, in: fd, nested: category)
    }

    /// The voice separator uses the engine's Audio folder. Other native
    /// exporters write directly to the workspace or to a per-job folder.
    func publish(_ result: URL, to output: URL) throws -> URL {
        try publish(result, to: output, in: destination, nested: "Audio")
    }

    private func publish(_ result: URL, to output: URL, in destination: Int32, nested: String) throws -> URL {
        try Task.checkCancellation()
        guard output.isFileURL, !["", ".", "..", "/"].contains(output.lastPathComponent),
              !output.lastPathComponent.utf8.contains(0) else { throw POSIXError(.EINVAL) }
        let parent = result.deletingLastPathComponent()
        let base = workspace.standardizedFileURL.path
        guard matches(scratch, workspace), !["", ".", "..", "/"].contains(result.lastPathComponent) else {
            throw QError("The temporary export folder changed. Please try again.")
        }
        let source: Int32
        if parent.standardizedFileURL.path == base {
            source = scratch
        } else {
            guard parent.deletingLastPathComponent().standardizedFileURL.path == base,
                  parent.lastPathComponent == nested || UUID(uuidString: parent.lastPathComponent) != nil else {
                throw QError("Expected the finished export in its temporary folder.")
            }
            source = openat(scratch, parent.lastPathComponent, Self.flags | O_NOFOLLOW)
            guard source >= 0 else { throw Self.error() }
        }
        defer { if source != scratch { close(source) } }
        let name = result.lastPathComponent
        var info = stat()
        guard fstatat(source, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_uid == geteuid(),
              (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1) || info.st_mode & S_IFMT == S_IFDIR else {
            throw QError("The export did not produce a regular file or folder.")
        }
        if access == .ownerOnly {
            // A writer or codec can create a regular file with a permissive
            // mode. Verify the opened object and name before publishing it.
            let fd = openat(source, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw Self.error() }
            defer { close(fd) }
            var final = stat()
            guard QOwnerAccess.protect(fd, original: info),
                  fstatat(source, name, &final, AT_SYMLINK_NOFOLLOW) == 0,
                  final.st_dev == info.st_dev, final.st_ino == info.st_ino else {
                throw QError("Choose an output volume that supports private temporary folders.")
            }
        }
        guard matches(destination, output.deletingLastPathComponent(), follow: true) else {
            throw QError("The output folder changed during export. Choose the folder again.")
        }
        guard renameatx_np(source, name, destination, output.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST { throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: output]) }
            if code == ENOTSUP { throw QError("This volume doesn’t support safe renaming. Choose another output folder.") }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return output
    }
}

extension Q {
    static func markWebDownload(_ url: URL) throws {
        var file = url
        var metadata = URLResourceValues()
        metadata.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String]
        try file.setResourceValues(metadata)
    }

    static func writeExport(_ data: Data, to output: URL, access: QExportStage.Access = .standard) throws -> URL {
        try writeExport(to: output, access: access) { try $0.write(contentsOf: data) }
    }

    static func writeExport(to output: URL, access: QExportStage.Access = .standard,
                            write: (FileHandle) throws -> Void) throws -> URL {
        let stage = try QExportStage(in: output.deletingLastPathComponent(), access: access)
        let file = try stage.writer()
        try write(file)
        try file.close()
        return try stage.publish(stage.dataURL, to: output)
    }
}
