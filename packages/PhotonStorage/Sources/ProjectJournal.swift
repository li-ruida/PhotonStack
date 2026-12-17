import CryptoKit
import Foundation
import SQLite3

public enum JournalError: LocalizedError, Equatable {
    case database(String), unsupportedFormat, damagedRevision, wrongProject, revisionMissing

    public var errorDescription: String? {
        switch self {
        case .database(let reason): return reason
        case .unsupportedFormat: return "Unsupported project database."
        case .damagedRevision: return "Project revision failed its integrity check."
        case .wrongProject: return "The destination belongs to another project."
        case .revisionMissing: return "Project revision is unavailable."
        }
    }
}

public struct SavedRevision: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let date: Date
    public let automatic: Bool
    public let byteCount: Int64
}

public struct ProjectRecord: Sendable {
    public let kind: String
    public let id: String
    public let value: String
    public init(_ kind: String, _ id: UUID, _ value: String) {
        self.kind = kind
        self.id = id.uuidString
        self.value = value
    }
}

/// One synchronous connection per repository transaction. Never transfer a
/// connection across actor boundaries or keep a read lock during image work.
public final class ProjectJournal {
    public static let filename = "project.sqlite"
    private let db: OpaquePointer
    private let limit: UInt64
    private static let applicationID: Int64 = 0x5053544b
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(at url: URL, create: Bool, limit: UInt64) throws {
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
        db = handle
        self.limit = limit
        sqlite3_busy_timeout(db, 3000)
        try execute("PRAGMA trusted_schema=OFF")
        try execute("PRAGMA foreign_keys=ON")
        let app = try scalar("PRAGMA application_id")
        let version = try scalar("PRAGMA user_version")
        if try create && app == 0 && version == 0 && (scalar("SELECT count(*) FROM sqlite_schema")) == 0 {
            try transaction {
                try execute("""
                    PRAGMA application_id=\(Self.applicationID);
                    PRAGMA user_version=1;
                    CREATE TABLE revisions(
                        id INTEGER PRIMARY KEY, project TEXT NOT NULL, created REAL NOT NULL,
                        automatic INTEGER NOT NULL, digest BLOB NOT NULL, document BLOB NOT NULL
                    ) STRICT;
                    CREATE TABLE records(
                        revision INTEGER NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
                        kind TEXT NOT NULL, item TEXT NOT NULL, ordinal INTEGER NOT NULL, value TEXT NOT NULL,
                        PRIMARY KEY(revision,kind,item)
                    ) WITHOUT ROWID, STRICT;
                    """)
            }
        } else if app != Self.applicationID || version != 1 {
            throw JournalError.unsupportedFormat
        }
        if create { try execute("PRAGMA synchronous=FULL") }
    }

    deinit { sqlite3_close(db) }

    private func check(_ result: Int32) throws {
        if result != SQLITE_OK { throw JournalError.database(String(cString: sqlite3_errmsg(db))) }
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    private func statement<T>(_ sql: String, body: (OpaquePointer) throws -> T) throws -> T {
        var query: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &query, nil))
        guard let query else { throw JournalError.unsupportedFormat }
        defer { sqlite3_finalize(query) }
        return try body(query)
    }

    private func row(_ query: OpaquePointer) throws -> Bool {
        let status = sqlite3_step(query)
        if status == SQLITE_ROW { return true }
        if status != SQLITE_DONE { try check(status) }
        return false
    }

    private func scalar(_ sql: String) throws -> Int64 {
        try statement(sql) { query in
            guard try row(query) else { throw JournalError.revisionMissing }
            return sqlite3_column_int64(query, 0)
        }
    }

    private func transaction(_ operation: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try operation()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func bind(_ value: String, _ query: OpaquePointer, _ index: Int32) throws {
        try check(sqlite3_bind_text(query, index, value, Int32(value.utf8.count), transient))
    }

    private func bind(_ value: Data, _ query: OpaquePointer, _ index: Int32) throws {
        try value.withUnsafeBytes { bytes in
            try check(sqlite3_bind_blob64(query, index, bytes.baseAddress, UInt64(bytes.count), transient))
        }
    }

    public func save(project: UUID, document: Data, records: [ProjectRecord], automatic: Bool) throws {
        guard !document.isEmpty, document.count <= limit else { throw JournalError.damagedRevision }
        let checksum = Data(SHA256.hash(data: document))
        try transaction {
            let current = try statement("SELECT project,digest FROM revisions ORDER BY id DESC LIMIT 1") { query -> Bool in
                guard try row(query) else { return false }
                guard let value = sqlite3_column_text(query, 0),
                      String(cString: value) == project.uuidString else { throw JournalError.wrongProject }
                return try blob(query, 1, bound: 32) == checksum
            }
            if current && automatic { return }
            try statement("INSERT INTO revisions(project,created,automatic,digest,document) VALUES(?,?,?,?,?)") { query in
                try bind(project.uuidString, query, 1)
                try check(sqlite3_bind_double(query, 2, Date().timeIntervalSince1970))
                try check(sqlite3_bind_int(query, 3, automatic ? 1 : 0))
                try bind(checksum, query, 4)
                try bind(document, query, 5)
                _ = try row(query)
            }
            let revision = sqlite3_last_insert_rowid(db)
            try statement("INSERT INTO records(revision,kind,item,ordinal,value) VALUES(?,?,?,?,?)") { query in
                for (position, record) in records.enumerated() {
                    try check(sqlite3_reset(query))
                    try check(sqlite3_bind_int64(query, 1, revision))
                    try bind(record.kind, query, 2)
                    try bind(record.id, query, 3)
                    try check(sqlite3_bind_int64(query, 4, Int64(position)))
                    try bind(record.value, query, 5)
                    _ = try row(query)
                }
            }
            try execute("""
                DELETE FROM revisions WHERE id IN
                (SELECT id FROM revisions WHERE automatic=1 ORDER BY id DESC LIMIT -1 OFFSET 12)
                """)
        }
    }

    private func blob(_ query: OpaquePointer, _ column: Int32, bound: UInt64) throws -> Data {
        let length = Int(sqlite3_column_bytes(query, column))
        guard length > 0, length <= bound, let base = sqlite3_column_blob(query, column) else {
            throw JournalError.damagedRevision
        }
        return Data(bytes: base, count: length)
    }

    public func read(revision: Int64? = nil) throws -> Data {
        let sql = "SELECT length(document),digest,document FROM revisions WHERE (?1 IS NULL OR id=?1) ORDER BY id DESC LIMIT 1"
        return try statement(sql) { query in
            if let revision { try check(sqlite3_bind_int64(query, 1, revision)) }
            guard try row(query) else { throw JournalError.revisionMissing }
            guard sqlite3_column_int64(query, 0) <= limit else { throw JournalError.damagedRevision }
            let checksum = try blob(query, 1, bound: 32)
            let data = try blob(query, 2, bound: limit)
            guard Data(SHA256.hash(data: data)) == checksum else { throw JournalError.damagedRevision }
            return data
        }
    }

    public func hasRevisions() throws -> Bool {
        try scalar("SELECT EXISTS(SELECT 1 FROM revisions)") != 0
    }

    /// Use SQLite's consistent read snapshot, including a WAL if present.
    /// The caller owns a fresh private staging directory.
    package func snapshot(to url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteFileExists) }
        let copy = try ProjectJournal(at: url, create: true, limit: limit)
        guard let backup = sqlite3_backup_init(copy.db, "main", db, "main") else {
            throw JournalError.database(String(cString: sqlite3_errmsg(copy.db)))
        }
        defer { sqlite3_backup_finish(backup) }
        while true {
            try Task.checkCancellation()
            let status = sqlite3_backup_step(backup, 256)
            if status == SQLITE_DONE { break }
            try copy.check(status)
        }
    }

    public func history() throws -> [SavedRevision] {
        try statement("SELECT id,created,automatic,length(document) FROM revisions ORDER BY id DESC") { query in
            var entries: [SavedRevision] = []
            while try row(query) {
                entries.append(.init(id: sqlite3_column_int64(query, 0),
                                     date: Date(timeIntervalSince1970: sqlite3_column_double(query, 1)),
                                     automatic: sqlite3_column_int(query, 2) != 0,
                                     byteCount: sqlite3_column_int64(query, 3)))
            }
            return entries
        }
    }
}
