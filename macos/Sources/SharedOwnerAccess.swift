import Darwin
import Foundation

/// Apply this policy only to QUANT-created objects. Never change a selected
/// folder, an input file, or the target of an alias.
enum QOwnerAccess {
    static let temporaryRoot = FileManager.default.temporaryDirectory

    /// Scratch files share an owner-only directory policy. The caller owns
    /// its lifetime and can choose a private parent on a different volume.
    static func makeScratch(in parent: URL = temporaryRoot) throws -> URL {
        let directory = parent.appendingPathComponent("QUANT-" + UUID().uuidString, isDirectory: true)
        try makeDirectory(at: directory)
        return directory
    }

    /// For an exclusively created work directory. Check before any child
    /// can inherit an ACL, and never modify the caller's parent folder.
    static func makeDirectory(at url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var original = stat()
        guard fstat(fd, &original) == 0, protect(fd, original: original) else {
            var current = stat()
            if lstat(url.path, &current) == 0, current.st_dev == original.st_dev, current.st_ino == original.st_ino {
                _ = rmdir(url.path)
            }
            throw QError("Choose an output volume that supports private temporary folders.")
        }
    }

    // macOS extended ACLs can grant access even when the mode is 0700 or 0600.
    static func noACL(_ fd: Int32) -> Bool {
        errno = 0
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return errno == ENOENT }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        errno = 0
        return acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == -1 && errno == EINVAL
    }

    static func clearACL(_ fd: Int32) -> Bool {
        if noACL(fd) { return true }
        guard let acl = acl_init(0) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        return acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0 && noACL(fd)
    }

    static func protect(_ fd: Int32, original: stat) -> Bool {
        let directory = original.st_mode & S_IFMT == S_IFDIR
        let mode: mode_t = directory ? 0o700 : 0o600
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_uid == geteuid(),
              opened.st_dev == original.st_dev, opened.st_ino == original.st_ino,
              directory || (opened.st_mode & S_IFMT == S_IFREG && opened.st_nlink == 1),
              clearACL(fd), fchmod(fd, mode) == 0, noACL(fd), fstat(fd, &opened) == 0,
              opened.st_mode & 0o777 == mode else { return false }
        return true
    }
}
