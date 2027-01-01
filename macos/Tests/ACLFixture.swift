import Darwin
import Foundation

/// A synthetic, inherited sharing rule for temporary test directories only.
enum ACLFixture {
    static func allow(_ url: URL, inheritable: Bool = false) throws {
        let flags = inheritable ? ",file_inherit,directory_inherit" : ""
        let text = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow\(flags):read,write,execute\n"
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw QError("Could not open the ACL fixture.") }
        defer { close(fd) }
        guard let acl = acl_from_text(text) else { throw QError("Could not create the ACL fixture.") }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0 else { throw QError("Could not set the ACL fixture.") }
    }

    static func present(_ url: URL) throws -> Bool {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw QError("Could not open the ACL fixture.") }
        defer { close(fd) }
        errno = 0
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            guard errno == ENOENT else { throw QError("Could not inspect the ACL fixture.") }
            return false
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        return acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == 0
    }
}
