import Darwin
import Foundation
import SQLite3

// BoardClient owns this connection and serializes its use.
final class BoardReader {
    struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private struct CachedSnapshot {
        let selection: BoardSelection
        let version: Int
        let expiresAt: Date?
        let snapshot: ProjectSnapshot
    }

    let identity: FileIdentity
    private let handle: OpaquePointer
    private var cache: CachedSnapshot?
    private let timestamps: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func fileIdentity(at path: String) throws -> FileIdentity {
        var metadata = stat()
        guard lstat(path, &metadata) == 0 else {
            throw BoardError(message: "Could not open the board database. \(String(cString: strerror(errno)))")
        }
        guard metadata.st_mode & S_IFMT == S_IFREG else {
            throw BoardError(message: "The board database must be a regular file.")
        }
        return FileIdentity(device: metadata.st_dev, inode: metadata.st_ino)
    }

    init(path: String, identity: FileIdentity) throws {
        let url = URL(fileURLWithPath: path)
        // macOS exposes directories such as /tmp through symlinks. Resolve the parent
        // while keeping SQLite's no-follow check on the database file itself.
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else {
            throw BoardError(message: "Could not resolve the board database directory.")
        }
        defer { free(parent) }
        let resolved = String(cString: parent) + "/" + url.lastPathComponent
        var connection: OpaquePointer?
        // SQLite can create the WAL sidecars after the last CLI writer exits.
        // Query-only mode keeps this connection from changing board records.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
        let result = sqlite3_open_v2(resolved, &connection, flags, nil)
        guard result == SQLITE_OK, let connection else {
            if let connection { sqlite3_close(connection) }
            throw BoardError(message: "Could not open the board database. \(String(cString: sqlite3_errstr(result)))")
        }
        self.identity = identity
        handle = connection
        sqlite3_busy_timeout(handle, 5_000)
        try execute("PRAGMA query_only=ON")
        guard try query("PRAGMA user_version", map: { $0.int(0) }).first == 1,
              try query("PRAGMA application_id", map: { $0.int(0) }).first == 0x4149_5045 else {
            throw BoardError(message: "Unrecognized pipe board database or schema version.")
        }
    }

    deinit { sqlite3_close(handle) }

    func snapshot(_ selection: BoardSelection, now: Date = Date()) throws -> ProjectSnapshot {
        // Check before BEGIN. A later commit is picked up on the next refresh.
        let version = try query("PRAGMA data_version", map: { $0.int(0) }).first ?? 0
        if let cache, cache.selection == selection, cache.version == version,
           cache.expiresAt.map({ $0 > now }) ?? true {
            return cache.snapshot
        }

        try execute("BEGIN")
        defer { try? execute("ROLLBACK") }
        let columns = Set(try query("PRAGMA table_info(pipe_tasks)", map: { $0.string(1) }))
        let named = try columns.contains("member_id") && !query(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='pipe_members'", map: { $0.int(0) }
        ).isEmpty
        let summaries = try pipes(in: selection.project, named: named, now: now)
        let detail = try selection.pipe.flatMap { id -> PipeDetail? in
            guard summaries.contains(where: { $0.pipe.id == id }) else { return nil }
            return try pipeDetail(id, selection: selection, columns: columns, named: named)
        }
        let result = ProjectSnapshot(pipes: summaries.map(\.pipe), detail: detail)
        try execute("COMMIT")
        cache = CachedSnapshot(selection: selection, version: version,
                               expiresAt: summaries.compactMap(\.expiry).min(), snapshot: result)
        return result
    }

    func taskBody(_ id: Int, in pipe: String) throws -> String {
        guard let body = try query(
            "SELECT body FROM pipe_tasks WHERE id=? AND pipe_id=?", [.integer(id), .text(pipe)],
            map: { $0.string(0) }
        ).first else {
            throw BoardError(message: "The selected task is no longer available.")
        }
        return body
    }

    private func pipes(in project: String, named: Bool, now: Date) throws -> [(pipe: ProjectPipe, expiry: Date?)] {
        let members = named ? """
            SELECT pipe_id, MAX(attached_at) AS attached_at, MAX(waiting_until) AS waiting_until
            FROM pipe_members WHERE detached_at IS NULL GROUP BY pipe_id
            """ : "SELECT NULL AS pipe_id, NULL AS attached_at, NULL AS waiting_until WHERE 0"
        return try query("""
            SELECT p.id, p.name,
                   COUNT(CASE WHEN t.status='draft' THEN 1 END),
                   COUNT(CASE WHEN t.status='queued' THEN 1 END),
                   COUNT(CASE WHEN t.status='running' THEN 1 END),
                   COUNT(CASE WHEN t.status='blocked' THEN 1 END),
                   COALESCE(m.attached_at, p.attached_at), p.waiting_until, m.waiting_until
            FROM pipes p LEFT JOIN (\(members)) m ON m.pipe_id=p.id
            LEFT JOIN pipe_tasks t ON t.pipe_id=p.id AND t.status IN ('draft','queued','running','blocked')
            WHERE p.project=? GROUP BY p.id ORDER BY p.name COLLATE NOCASE
            """, [.text(project)]) { row in
                let expiry = [row.text(7), row.text(8)].compactMap { $0.flatMap(timestamps.date(from:)) }
                    .max().flatMap { $0 > now ? $0 : nil }
                return (ProjectPipe(id: row.string(0), name: row.string(1), drafts: row.int(2), queued: row.int(3),
                                    running: row.int(4), blocked: row.int(5), attachedAt: row.text(6),
                                    waiting: expiry != nil), expiry)
            }
    }

    private func pipeDetail(_ id: String, selection: BoardSelection, columns: Set<String>, named: Bool) throws -> PipeDetail {
        let worker = try query("SELECT worker FROM pipes WHERE id=?", [.text(id)], map: { $0.string(0) }).first ?? ""
        let label = "m.vendor || ' (' || m.session_name || ') | ' || m.session_id"
        let createdAt = columns.contains("created_at") ? "t.created_at" : "NULL"
        let createdBy = columns.contains("created_by") ? "t.created_by" : "NULL"
        let join = named ? "LEFT JOIN pipe_members m ON m.id=t.member_id" : ""
        let statusFilter = selection.filter.status.map { [SQLValue.text($0)] } ?? []
        let tasks = try query("""
            SELECT t.id, t.title, t.status, t.attempt, \(createdAt), \(createdBy), \(named ? label : "NULL"),
                   (SELECT COUNT(*) FROM pipe_reports r WHERE r.task_id=t.id)
            FROM pipe_tasks t \(join) WHERE t.pipe_id=? \(statusFilter.isEmpty ? "" : "AND t.status=?")
            ORDER BY t.status='done', t.id DESC LIMIT ?
            """, [.text(id)] + statusFilter + [.integer(selection.taskLimit + 1)]) { row in
                PipeTask(id: row.int(0), title: row.string(1), status: row.string(2), attempt: row.int(3),
                         createdAt: row.text(4).flatMap(timestamps.date(from:)), createdBy: row.text(5),
                         agent: row.text(6), reportCount: row.int(7))
            }
        let visible = Array(tasks.prefix(selection.taskLimit))
        let members = named ? try query("""
            SELECT m.id, \(label), EXISTS(SELECT 1 FROM pipe_tasks t WHERE t.member_id=m.id AND t.status='running')
            FROM pipe_members m WHERE m.pipe_id=? AND m.detached_at IS NULL ORDER BY m.attached_at, m.id
            """, [.text(id)]) { row in
                PipeMember(id: row.string(0), label: row.string(1), busy: row.int(2) != 0)
            } : []
        let expanded = try visible.first { $0.id == selection.expandedTask }.map {
            try taskContent($0.id, in: id, reportLimit: selection.reportLimit)
        }
        return PipeDetail(id: id, worker: worker, filter: selection.filter, tasks: visible,
                          hasMoreTasks: tasks.count > visible.count, members: members, expanded: expanded)
    }

    private func taskContent(_ id: Int, in pipe: String, reportLimit: Int) throws -> TaskContent {
        let body = try taskBody(id, in: pipe)
        let reports = try query("""
            SELECT id, task_id, body, kind, attempt, at FROM pipe_reports WHERE task_id=?
            ORDER BY id DESC LIMIT ?
            """, [.integer(id), .integer(reportLimit + 1)]) { row in
                guard let at = timestamps.date(from: row.string(5)) else {
                    throw BoardError(message: "A report has an invalid timestamp.")
                }
                return PipeReport(id: row.int(0), taskId: row.int(1), body: row.string(2),
                                  kind: row.string(3), attempt: row.int(4), at: at)
            }
        return TaskContent(id: id, body: body, reports: Array(reports.prefix(reportLimit).reversed()),
                           hasEarlierReports: reports.count > reportLimit)
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw error }
    }

    private func query<T>(_ sql: String, _ values: [SQLValue] = [], map: (SQLiteRow) throws -> T) throws -> [T] {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else { throw error }
        defer { sqlite3_finalize(prepared) }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let result: Int32
            switch value {
            case .text(let text):
                result = sqlite3_bind_text(prepared, position, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .integer(let number):
                result = sqlite3_bind_int64(prepared, position, Int64(number))
            }
            guard result == SQLITE_OK else { throw error }
        }
        var rows: [T] = []
        var result = sqlite3_step(prepared)
        while result == SQLITE_ROW {
            rows.append(try map(SQLiteRow(statement: prepared)))
            result = sqlite3_step(prepared)
        }
        guard result == SQLITE_DONE else { throw error }
        return rows
    }

    private var error: BoardError {
        BoardError(message: String(cString: sqlite3_errmsg(handle)))
    }
}

private enum SQLValue {
    case text(String), integer(Int)
}

private struct SQLiteRow {
    let statement: OpaquePointer

    func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(statement, column)) }

    func string(_ column: Int32) -> String { text(column) ?? "" }

    func text(_ column: Int32) -> String? {
        guard let start = sqlite3_column_text(statement, column) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: start, count: Int(sqlite3_column_bytes(statement, column))),
                      as: UTF8.self)
    }
}
