import Foundation
import SQLite3

/// Host path conversion and connection ownership. The journal owns the schema,
/// transaction boundaries and closing the returned handle.
enum StorageDatabase {
    static func open(_ url: URL, create: Bool) throws -> OpaquePointer {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_PRIVATECACHE |
            (create ? SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY)
        // Foundation canonicalizes /private/var to /var on macOS. Resolve
        // the parent with POSIX so NOFOLLOW still protects the database leaf.
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else {
            throw JournalError.database(String(cString: strerror(errno)))
        }
        defer { free(parent) }
        let path = String(cString: parent) + "/" + url.lastPathComponent
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let reason = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Unable to open project"
            sqlite3_close(handle)
            throw JournalError.database(reason)
        }
        return handle
    }
}
