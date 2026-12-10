import Darwin
import Foundation
import SQLite3

public enum SQLValue: Sendable {
    case text(String)
    case integer(Int)
    case null
}

public struct SQLiteRow {
    let statement: OpaquePointer

    public func int(_ column: Int32) -> Int {
        Int(sqlite3_column_int64(statement, column))
    }

    public func optionalInt(_ column: Int32) -> Int? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, column))
    }

    public func string(_ column: Int32) -> String {
        text(column) ?? ""
    }

    public func text(_ column: Int32) -> String? {
        guard let start = sqlite3_column_text(statement, column) else { return nil }
        return String(
            decoding: UnsafeBufferPointer(start: start, count: Int(sqlite3_column_bytes(statement, column))),
            as: UTF8.self
        )
    }
}

public struct FileIdentity: Equatable, Sendable {
    public let device: dev_t
    public let inode: ino_t

    public init(device: dev_t, inode: ino_t) {
        self.device = device
        self.inode = inode
    }

    public var jsonArray: [Int] {
        [Int(device), Int(inode)]
    }

    public static func of(path: String) throws -> FileIdentity {
        var metadata = stat()
        guard lstat(path, &metadata) == 0 else {
            throw BoardError(message: "Could not inspect \(path): \(String(cString: strerror(errno)))")
        }
        guard metadata.st_mode & S_IFMT == S_IFREG || metadata.st_mode & S_IFMT == S_IFDIR else {
            throw BoardError(message: "Expected a regular file or directory at \(path).")
        }
        return FileIdentity(device: metadata.st_dev, inode: metadata.st_ino)
    }

    public static func ofRegularFile(path: String) throws -> FileIdentity {
        var metadata = stat()
        guard lstat(path, &metadata) == 0 else {
            throw BoardError(message: "Could not open the board database. \(String(cString: strerror(errno)))")
        }
        guard metadata.st_mode & S_IFMT == S_IFREG else {
            throw BoardError(message: "The board database must be a regular file.")
        }
        return FileIdentity(device: metadata.st_dev, inode: metadata.st_ino)
    }
}

/// Safe, leak-free SQLite WAL connection with `O_NOFOLLOW`, `0600` file mode, 5s busy timeout,
/// foreign keys, safe transaction rollback, and Online Backup API support.
public final class SQLiteConnection: @unchecked Sendable {
    public let path: String
    public let identity: FileIdentity
    private let handle: OpaquePointer

    public var isInTransaction: Bool {
        sqlite3_get_autocommit(handle) == 0
    }

    public var lastInsertRowID: Int {
        Int(sqlite3_last_insert_rowid(handle))
    }

    public var changesCount: Int {
        Int(sqlite3_changes(handle))
    }

    /// Opens an existing database in read-only / query-only mode (never creates or mutates rows).
    public static func openQueryOnly(
        path: String,
        applicationID: Int,
        busyTimeoutMs: Int32 = 5_000
    ) throws -> SQLiteConnection {
        let identity = try FileIdentity.ofRegularFile(path: path)
        let resolved = try resolveParentNoFollow(path: path)
        var raw: OpaquePointer?
        // SQLite WAL can require creating sidecars when the last writer exited; query_only prevents writes.
        let rc = sqlite3_open_v2(resolved, &raw, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        guard rc == SQLITE_OK, let raw else {
            if let raw { sqlite3_close_v2(raw) }
            throw BoardError(message: "Could not open the board database. \(String(cString: sqlite3_errstr(rc)))")
        }
        let conn = SQLiteConnection(path: resolved, identity: identity, handle: raw)
        sqlite3_busy_timeout(raw, busyTimeoutMs)
        try conn.execute("PRAGMA query_only=ON")
        let version = try conn.scalarInt("PRAGMA user_version") ?? 0
        let appID = try conn.scalarInt("PRAGMA application_id") ?? 0
        guard version == 1, appID == applicationID else {
            throw BoardError(message: "Unrecognized board database or schema version.")
        }
        return conn
    }

    /// Opens an existing database with a short timeout for ultra-fast hook pulses (never creates missing DBs).
    public static func openExistingFast(path: String, busyTimeoutMs: Int32 = 500) -> SQLiteConnection? {
        guard let identity = try? FileIdentity.ofRegularFile(path: path),
              let resolved = try? resolveParentNoFollow(path: path) else {
            return nil
        }
        var raw: OpaquePointer?
        let rc = sqlite3_open_v2(resolved, &raw, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        guard rc == SQLITE_OK, let raw else {
            if let raw { sqlite3_close_v2(raw) }
            return nil
        }
        sqlite3_busy_timeout(raw, busyTimeoutMs)
        return SQLiteConnection(path: resolved, identity: identity, handle: raw)
    }

    /// Opens or initializes a WAL-mode database enforcing owner-only permissions (`0700` home / `0600` file).
    public static func openReadWrite(
        path: String,
        privateDirectory: URL,
        applicationID: Int,
        schema: [String],
        initialize: Bool = true
    ) throws -> SQLiteConnection {
        let url = AIBoardPaths.standardize(path)
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        if parent.standardizedFileURL == privateDirectory.standardizedFileURL {
            _ = chmod(parent.path, 0o700)
        }
        let openFlags: Int32 = O_RDWR | O_NOFOLLOW | (initialize ? O_CREAT : 0)
        let fd = open(url.path, openFlags, 0o600)
        guard fd >= 0 else {
            if errno == ENOENT {
                throw BoardError(message: "open the intended board or create a pipe there first")
            }
            throw BoardError(message: "Could not open \(url.path): \(String(cString: strerror(errno)))")
        }
        close(fd)
        _ = chmod(url.path, 0o600)

        let identity = try FileIdentity.ofRegularFile(path: url.path)
        let resolved = try resolveParentNoFollow(path: url.path)

        var raw: OpaquePointer?
        let rc = sqlite3_open_v2(resolved, &raw, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        guard rc == SQLITE_OK, let raw else {
            if let raw { sqlite3_close_v2(raw) }
            throw BoardError(message: "Could not open SQLite database: \(String(cString: sqlite3_errstr(rc)))")
        }
        let conn = SQLiteConnection(path: resolved, identity: identity, handle: raw)
        sqlite3_busy_timeout(raw, 5_000)
        try conn.execute("PRAGMA foreign_keys=ON")

        let currentVersion = try conn.checkVersion(applicationID: applicationID)
        if currentVersion == 0 && !initialize {
            throw BoardError(message: "the file has no initialized pipe board")
        }

        // Enable WAL with brief retry on simultaneous first connection contention.
        let deadline = Date().addingTimeInterval(5.0)
        while true {
            do {
                let mode = try conn.query("PRAGMA journal_mode=WAL") { $0.string(0).lowercased() }.first ?? ""
                guard mode == "wal" else {
                    throw BoardError(message: "the selected filesystem did not enable SQLite WAL")
                }
                break
            } catch let err as BoardError where err.message.lowercased().contains("locked") && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.025)
            }
        }

        if try conn.scalarInt("PRAGMA user_version") == 0 {
            try conn.transaction(write: true) {
                if try conn.checkVersion(applicationID: applicationID) == 0 {
                    for stmt in schema {
                        try conn.execute(stmt)
                    }
                    try conn.execute("PRAGMA application_id=\(applicationID)")
                    try conn.execute("PRAGMA user_version=1")
                }
            }
        }
        return conn
    }

    /// Safely copies an existing SQLite database to `destination` using SQLite Online Backup API
    /// and verifies `PRAGMA integrity_check == ok` on the copy.
    public static func safeBackup(from sourcePath: String, to destinationPath: String) throws {
        let srcResolved = try resolveParentNoFollow(path: sourcePath)
        let dstURL = AIBoardPaths.standardize(destinationPath)
        try FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var src: OpaquePointer?
        var openRC = sqlite3_open_v2(srcResolved, &src, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        if openRC != SQLITE_OK {
            if let src { sqlite3_close_v2(src) }
            src = nil
            openRC = sqlite3_open_v2(srcResolved, &src, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil)
        }
        guard openRC == SQLITE_OK, let src else {
            if let src { sqlite3_close_v2(src) }
            throw BoardError(message: "Could not open source database \(sourcePath) for backup.")
        }
        defer { sqlite3_close_v2(src) }
        sqlite3_busy_timeout(src, 5_000)
        _ = sqlite3_exec(src, "PRAGMA query_only = ON", nil, nil, nil)

        let tempPath = dstURL.deletingLastPathComponent().appending(path: ".\(dstURL.lastPathComponent).\(UUID().uuidString).bak").path
        defer {
            try? FileManager.default.removeItem(atPath: tempPath)
            try? FileManager.default.removeItem(atPath: tempPath + "-wal")
            try? FileManager.default.removeItem(atPath: tempPath + "-shm")
        }

        var dst: OpaquePointer?
        guard sqlite3_open_v2(tempPath, &dst, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let dst else {
            if let dst { sqlite3_close_v2(dst) }
            throw BoardError(message: "Could not create temporary backup database.")
        }
        do {
            guard let backup = sqlite3_backup_init(dst, "main", src, "main") else {
                throw BoardError(message: String(cString: sqlite3_errmsg(dst)))
            }
            defer { _ = sqlite3_backup_finish(backup) }
            var stepRC = sqlite3_backup_step(backup, -1)
            while stepRC == SQLITE_BUSY || stepRC == SQLITE_LOCKED {
                Thread.sleep(forTimeInterval: 0.025)
                stepRC = sqlite3_backup_step(backup, -1)
            }
            guard stepRC == SQLITE_DONE else {
                throw BoardError(message: "SQLite backup failed with code \(stepRC).")
            }
        } catch {
            _ = sqlite3_exec(dst, "PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;", nil, nil, nil)
        sqlite3_close_v2(dst)
            throw error
        }

        // Verify integrity_check == ok before atomic move into place.
        var stmt: OpaquePointer?
        var integrity = ""
        if sqlite3_prepare_v2(dst, "PRAGMA integrity_check", -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
                integrity = String(cString: ptr)
            }
        }
        _ = sqlite3_exec(dst, "PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;", nil, nil, nil)
        sqlite3_close_v2(dst)
        guard integrity.lowercased() == "ok" else {
            throw BoardError(message: "Backup integrity check failed: \(integrity)")
        }

        _ = chmod(tempPath, 0o600)
        try? FileManager.default.removeItem(atPath: dstURL.path + "-wal")
        try? FileManager.default.removeItem(atPath: dstURL.path + "-shm")
        if Darwin.rename(tempPath, dstURL.path) != 0 {
            throw BoardError(message: "Failed to move verified backup into place: \(String(cString: strerror(errno)))")
        }
        try FileSync.syncDirectory(dstURL.deletingLastPathComponent())
    }

    private static func resolveParentNoFollow(path: String) throws -> String {
        let url = URL(fileURLWithPath: path)
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else {
            throw BoardError(message: "Could not resolve the board database directory.")
        }
        defer { free(parent) }
        return String(cString: parent) + "/" + url.lastPathComponent
    }

    private init(path: String, identity: FileIdentity, handle: OpaquePointer) {
        self.path = path
        self.identity = identity
        self.handle = handle
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    private func checkVersion(applicationID: Int) throws -> Int {
        let version = try scalarInt("PRAGMA user_version") ?? 0
        if version == 0 {
            let hasObjects = try !query("SELECT 1 FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' LIMIT 1") { $0.int(0) }.isEmpty
            if hasObjects {
                throw BoardError(message: "the file already contains a different SQLite database")
            }
        } else {
            let actualID = try scalarInt("PRAGMA application_id") ?? 0
            if version != 1 || actualID != applicationID {
                throw BoardError(message: "unrecognized board database or schema version")
            }
        }
        return version
    }

    @discardableResult
    public func transaction<T>(write: Bool = false, _ body: () throws -> T) throws -> T {
        if isInTransaction {
            return try body()
        }
        try execute(write ? "BEGIN IMMEDIATE" : "BEGIN")
        var committed = false
        defer {
            if !committed && isInTransaction {
                try? execute("ROLLBACK")
            }
        }
        let result = try body()
        try execute("COMMIT")
        committed = true
        return result
    }

    public func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw lastError
        }
    }

    @discardableResult
    public func run(_ sql: String, _ values: [SQLValue] = []) throws -> Int {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else {
            throw lastError
        }
        defer { sqlite3_finalize(prepared) }
        try bind(values, to: prepared)
        let rc = sqlite3_step(prepared)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw lastError
        }
        return Int(sqlite3_changes(handle))
    }

    public func query<T>(_ sql: String, _ values: [SQLValue] = [], map: (SQLiteRow) throws -> T) throws -> [T] {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else {
            throw lastError
        }
        defer { sqlite3_finalize(prepared) }
        try bind(values, to: prepared)
        var rows: [T] = []
        var rc = sqlite3_step(prepared)
        while rc == SQLITE_ROW {
            rows.append(try map(SQLiteRow(statement: prepared)))
            rc = sqlite3_step(prepared)
        }
        guard rc == SQLITE_DONE else {
            throw lastError
        }
        return rows
    }

    public func scalarInt(_ sql: String, _ values: [SQLValue] = []) throws -> Int? {
        try query(sql, values) { $0.optionalInt(0) }.first.flatMap { $0 }
    }

    public func scalarText(_ sql: String, _ values: [SQLValue] = []) throws -> String? {
        try query(sql, values) { $0.text(0) }.first.flatMap { $0 }
    }

    public func tableExists(_ name: String) throws -> Bool {
        try !query("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", [.text(name)]) { $0.int(0) }.isEmpty
    }

    public func tableColumns(_ name: String) throws -> Set<String> {
        Set(try query("PRAGMA table_info(\(name))") { $0.string(1) })
    }

    private func bind(_ values: [SQLValue], to statement: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let pos = Int32(index + 1)
            let rc: Int32
            switch value {
            case .text(let text):
                rc = sqlite3_bind_text(statement, pos, text, -1, transient)
            case .integer(let number):
                rc = sqlite3_bind_int64(statement, pos, Int64(number))
            case .null:
                rc = sqlite3_bind_null(statement, pos)
            }
            guard rc == SQLITE_OK else { throw lastError }
        }
    }

    public var lastError: BoardError {
        BoardError(message: String(cString: sqlite3_errmsg(handle)))
    }
}
