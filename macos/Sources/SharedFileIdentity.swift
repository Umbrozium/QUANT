import Darwin

// Keep the journal format stable. Library trims use the same local-file
// identity to spot an edit or replacement while the cut sheet is open.
struct QFIdentity: Codable, Hashable {
    let volume: dev_t
    let inode: ino_t

    init(_ info: stat) {
        volume = info.st_dev
        inode = info.st_ino
    }
}

struct QFStamp: Codable, Equatable {
    struct Revision: Codable, Equatable {
        let seconds: Int
        let nanoseconds: Int
    }

    let identity: QFIdentity
    let size: Int64
    let modified: Int
    let nanoseconds: Int
    // Older undo records do not have a change time.
    var revision: Revision?

    init(_ info: stat) {
        identity = QFIdentity(info)
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
        revision = Revision(seconds: info.st_ctimespec.tv_sec, nanoseconds: info.st_ctimespec.tv_nsec)
    }

    static func isLocalFile(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_flags & UInt32(SF_DATALESS) == 0
    }

    func matches(_ info: stat, checkRevision: Bool = true) -> Bool {
        guard Self.isLocalFile(info) else { return false }
        let current = QFStamp(info)
        return current.identity == identity && current.size == size
            && current.modified == modified && current.nanoseconds == nanoseconds
            && (!checkRevision || revision == nil || revision == current.revision)
    }
}
