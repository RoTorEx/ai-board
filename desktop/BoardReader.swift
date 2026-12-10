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
    private let fractionalTimestamps: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private let wholeTimestamps: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private func parseDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return fractionalTimestamps.date(from: raw) ?? wholeTimestamps.date(from: raw)
    }

    static func probeDatabase(at path: String) -> DatabaseProbe? {
        var metadata = stat()
        guard lstat(path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else { return nil }
        defer { free(parent) }
        let resolved = String(cString: parent) + "/" + url.lastPathComponent
        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(resolved, &connection, flags, nil) == SQLITE_OK, let connection else {
            if let connection { sqlite3_close_v2(connection) }
            return nil
        }
        defer { sqlite3_close_v2(connection) }
        sqlite3_busy_timeout(connection, 500)
        func scalarInt(_ sql: String) -> Int? {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(connection, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : nil
        }
        guard scalarInt("PRAGMA application_id") == 0x4149_5045,
              scalarInt("PRAGMA user_version") == 1 else { return nil }
        let pipes = scalarInt("SELECT COUNT(*) FROM pipes") ?? 0
        let tasks = scalarInt("SELECT COUNT(*) FROM pipe_tasks") ?? 0
        let attention = scalarInt("SELECT COUNT(*) FROM pipe_tasks WHERE status IN ('blocked','waiting_review')") ?? 0
        return DatabaseProbe(pipes: pipes, tasks: tasks, attention: attention)
    }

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
            if let connection { sqlite3_close_v2(connection) }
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

    deinit { sqlite3_close_v2(handle) }

    func snapshot(_ selection: BoardSelection, now: Date = Date()) throws -> ProjectSnapshot {
        // Check before BEGIN. A later commit is picked up on the next refresh.
        let version = try query("PRAGMA data_version", map: { $0.int(0) }).first ?? 0
        if let cache, cache.selection == selection, cache.version == version,
           cache.expiresAt.map({ $0 > now }) ?? true {
            return cache.snapshot
        }

        try execute("BEGIN")
        var committed = false
        defer {
            if !committed {
                try? execute("ROLLBACK")
            }
        }
        let columns = Set(try query("PRAGMA table_info(pipe_tasks)", map: { $0.string(1) }))
        let named = try columns.contains("member_id") && !query(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='pipe_members'", map: { $0.int(0) }
        ).isEmpty
        let summaries = try selection.project.map { try pipes(in: $0, named: named, now: now) } ?? []
        let projectOrchestrators = try selection.project.map { try orchestrators(in: $0, pipeId: nil, columns: columns) } ?? []
        let activity = try projectActivities()
        let attention = try attentionItems()
        let detail = try selection.pipe.flatMap { id -> PipeDetail? in
            guard summaries.contains(where: { $0.pipe.id == id }) else { return nil }
            return try pipeDetail(id, selection: selection, columns: columns, named: named, now: now)
        }
        let result = ProjectSnapshot(pipes: summaries.map(\.pipe), detail: detail,
                                     projectOrchestrators: projectOrchestrators,
                                     activity: activity, attention: attention)
        try execute("COMMIT")
        committed = true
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

    func latestReport(_ id: Int, in pipe: String) throws -> String {
        guard let body = try query("""
            SELECT r.body FROM pipe_reports r JOIN pipe_tasks t ON t.id=r.task_id
            WHERE r.task_id=? AND t.pipe_id=? ORDER BY r.id DESC LIMIT 1
            """, [.integer(id), .text(pipe)], map: { $0.string(0) }).first else {
            throw BoardError(message: "This task has no reports yet.")
        }
        return body
    }

    private func projectActivities() throws -> [String: ProjectActivity] {
        let rows = try query("""
            SELECT p.project, COUNT(DISTINCT p.id),
                   COUNT(CASE WHEN t.status='waiting_review' THEN 1 END),
                   COUNT(CASE WHEN t.status='blocked' THEN 1 END),
                   COUNT(CASE WHEN t.status='running' THEN 1 END),
                   COUNT(CASE WHEN t.status='queued' THEN 1 END),
                   COUNT(CASE WHEN t.status='draft' THEN 1 END)
            FROM pipes p LEFT JOIN pipe_tasks t ON t.pipe_id=p.id
            GROUP BY p.project
            """) { row in
                (row.string(0), ProjectActivity(pipes: row.int(1), waitingReview: row.int(2),
                                                blocked: row.int(3), running: row.int(4),
                                                queued: row.int(5), drafts: row.int(6)))
            }
        return Dictionary(uniqueKeysWithValues: rows)
    }

    private func attentionItems() throws -> [AttentionItem] {
        try query("""
            SELECT t.id, p.project, p.id, p.name, t.title, t.status
            FROM pipe_tasks t JOIN pipes p ON p.id=t.pipe_id
            WHERE t.status IN ('blocked','waiting_review')
            ORDER BY CASE t.status WHEN 'blocked' THEN 0 ELSE 1 END, t.id DESC
            LIMIT 25
            """) { row in
                AttentionItem(id: row.int(0), project: row.string(1), pipeId: row.string(2),
                              pipeName: row.string(3), title: row.string(4), status: row.string(5))
            }
    }

    private func pipes(in project: String, named: Bool, now: Date) throws -> [(pipe: ProjectPipe, expiry: Date?)] {
        struct MemberAggregate {
            var active = 0
            var waiting = 0
            var latestAttached: String?
            var latestWaiting: Date?
        }
        var byPipe: [String: MemberAggregate] = [:]
        if named {
            let memberRows = try query("""
                SELECT m.pipe_id, m.attached_at, m.waiting_until
                FROM pipe_members m JOIN pipes p ON p.id=m.pipe_id
                WHERE p.project=? AND m.detached_at IS NULL
                """, [.text(project)]) { row in
                    (row.string(0), row.text(1), row.text(2))
                }
            for (pipeId, attached, waitingUntil) in memberRows {
                var agg = byPipe[pipeId] ?? MemberAggregate()
                agg.active += 1
                if let attached, agg.latestAttached.map({ attached > $0 }) ?? true {
                    agg.latestAttached = attached
                }
                if let expiry = parseDate(waitingUntil), expiry > now {
                    agg.waiting += 1
                    if agg.latestWaiting.map({ expiry > $0 }) ?? true {
                        agg.latestWaiting = expiry
                    }
                }
                byPipe[pipeId] = agg
            }
        }
        return try query("""
            SELECT p.id, p.name,
                   COUNT(CASE WHEN t.status='draft' THEN 1 END),
                   COUNT(CASE WHEN t.status='queued' THEN 1 END),
                   COUNT(CASE WHEN t.status='running' THEN 1 END),
                   COUNT(CASE WHEN t.status='waiting_review' THEN 1 END),
                   COUNT(CASE WHEN t.status='review' THEN 1 END),
                   COUNT(CASE WHEN t.status='blocked' THEN 1 END),
                   COUNT(CASE WHEN t.status='done' THEN 1 END),
                   p.attached_at, p.waiting_until
            FROM pipes p LEFT JOIN pipe_tasks t ON t.pipe_id=p.id
            WHERE p.project=? GROUP BY p.id ORDER BY p.name COLLATE NOCASE
            """, [.text(project)]) { row in
                let id = row.string(0)
                let agg = byPipe[id]
                let legacyExpiry = parseDate(row.text(10)).flatMap { $0 > now ? $0 : nil }
                let expiry = [legacyExpiry, agg?.latestWaiting].compactMap { $0 }.max()
                let attachedAt = agg?.latestAttached ?? row.text(9)
                let activeAgents = (agg?.active ?? 0) > 0 ? (agg?.active ?? 0) : (attachedAt != nil ? 1 : 0)
                let waitingAgents = (agg?.active ?? 0) > 0 ? (agg?.waiting ?? 0) : (legacyExpiry != nil ? 1 : 0)
                return (ProjectPipe(id: id, name: row.string(1), drafts: row.int(2), queued: row.int(3),
                                    running: row.int(4), waitingReview: row.int(5), review: row.int(6),
                                    blocked: row.int(7), done: row.int(8), attachedAt: attachedAt,
                                    waiting: expiry != nil, activeAgents: activeAgents,
                                    waitingAgents: waitingAgents), expiry)
            }
    }

    private func pipeDetail(_ id: String, selection: BoardSelection, columns: Set<String>, named: Bool, now: Date) throws -> PipeDetail {
        let worker = try query("SELECT worker FROM pipes WHERE id=?", [.text(id)], map: { $0.string(0) }).first ?? ""
        let label = "m.vendor || ' (' || m.session_name || ') | ' || m.session_id"
        let createdAt = columns.contains("created_at") ? "t.created_at" : "NULL"
        let createdBy = columns.contains("created_by") ? "t.created_by" : "NULL"
        let memberCol = named ? "t.member_id" : "NULL"
        let join = named ? "LEFT JOIN pipe_members m ON m.id=t.member_id" : ""

        var clauses = ["t.pipe_id=?"]
        var params: [SQLValue] = [.text(id)]
        if let filterSQL = selection.filter.sqlClause {
            clauses.append(filterSQL)
        }
        let trimmedSearch = selection.search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSearch.isEmpty {
            let escaped = trimmedSearch
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let pattern = "%\(escaped)%"
            clauses.append("(t.title LIKE ? ESCAPE '\\' OR t.body LIKE ? ESCAPE '\\' OR CAST(t.id AS TEXT) = ?)")
            params += [.text(pattern), .text(pattern), .text(trimmedSearch.trimmingCharacters(in: CharacterSet(charactersIn: "#")))]
        }
        params.append(.integer(selection.taskLimit + 1))

        let order = """
            CASE t.status
                WHEN 'blocked' THEN 0
                WHEN 'waiting_review' THEN 1
                WHEN 'review' THEN 2
                WHEN 'running' THEN 3
                WHEN 'queued' THEN 4
                WHEN 'draft' THEN 5
                ELSE 6
            END, t.id DESC
            """

        let tasks = try query("""
            SELECT t.id, t.title, t.status, t.attempt, \(createdAt), \(createdBy), \(memberCol),
                   \(named ? label : "NULL"),
                   (SELECT COUNT(*) FROM pipe_reports r WHERE r.task_id=t.id)
            FROM pipe_tasks t \(join) WHERE \(clauses.joined(separator: " AND "))
            ORDER BY \(order) LIMIT ?
            """, params) { row in
                PipeTask(id: row.int(0), title: row.string(1), status: row.string(2), attempt: row.int(3),
                         createdAt: parseDate(row.text(4)), createdBy: row.text(5),
                         agentId: row.text(6), agent: row.text(7), reportCount: row.int(8))
            }
        let visible = Array(tasks.prefix(selection.taskLimit))
        var memberTasks: [String: [MemberTask]] = [:]
        var memberThoughts: [String: [WorkerThought]] = [:]
        var hasLiveColumns = false

        if named {
            let assignedRows = try query("""
                SELECT member_id, id, title, status FROM pipe_tasks
                WHERE pipe_id=? AND member_id IS NOT NULL AND status != 'done'
                ORDER BY CASE status
                    WHEN 'running' THEN 0
                    WHEN 'blocked' THEN 1
                    WHEN 'waiting_review' THEN 2
                    WHEN 'review' THEN 3
                    ELSE 4
                END, id DESC
                """, [.text(id)]) { row in
                    (row.string(0), MemberTask(id: row.int(1), title: row.string(2), status: row.string(3)))
                }
            for (memberId, task) in assignedRows {
                memberTasks[memberId, default: []].append(task)
            }

            let memberColumns = Set(try query("PRAGMA table_info(pipe_members)", map: { $0.string(1) }))
            hasLiveColumns = memberColumns.contains("live_state")
                && memberColumns.contains("active_tool")
                && memberColumns.contains("last_activity_at")

            let hasThoughts = try !query(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name='worker_thoughts'",
                map: { $0.int(0) }
            ).isEmpty
            if hasThoughts {
                let thoughtRows = try query("""
                    SELECT w.member_id, w.id, w.task_id, w.kind, w.summary, w.created_at
                    FROM worker_thoughts w
                    JOIN pipe_members m ON m.id=w.member_id
                    WHERE m.pipe_id=? AND m.detached_at IS NULL
                    ORDER BY w.id DESC
                    LIMIT 120
                    """, [.text(id)]) { row in
                        (
                            row.string(0),
                            WorkerThought(id: row.int(1), taskId: row.optionalInt(2), kind: row.string(3),
                                          summary: row.string(4), createdAt: parseDate(row.text(5)))
                        )
                    }
                for (memberId, thought) in thoughtRows {
                    if (memberThoughts[memberId]?.count ?? 0) < 25 {
                        memberThoughts[memberId, default: []].append(thought)
                    }
                }
            }
        }

        let liveSelect = hasLiveColumns
            ? "m.live_state, m.active_tool, m.last_activity_at"
            : "NULL, NULL, NULL"

        let members: [PipeMember] = named ? try query("""
            SELECT m.id, \(label), m.vendor, m.session_name, m.session_id, m.waiting_until,
                   (SELECT t.id FROM pipe_tasks t WHERE t.member_id=m.id AND t.status='running' LIMIT 1),
                   (SELECT t.title FROM pipe_tasks t WHERE t.member_id=m.id AND t.status='running' LIMIT 1),
                   \(liveSelect)
            FROM pipe_members m WHERE m.pipe_id=? AND m.detached_at IS NULL ORDER BY m.attached_at, m.id
            """, [.text(id)]) { row in
                let memberId = row.string(0)
                let waiting = parseDate(row.text(5)).map { $0 > now } ?? false
                let taskId = row.optionalInt(6)
                return PipeMember(id: memberId, label: row.string(1), vendor: row.string(2),
                                  sessionName: row.string(3), sessionId: row.string(4),
                                  busy: taskId != nil, waiting: waiting,
                                  currentTaskId: taskId, currentTaskTitle: row.text(7),
                                  tasks: memberTasks[memberId] ?? [],
                                  liveState: WorkerLiveState(raw: row.text(8)),
                                  activeTool: row.text(9),
                                  lastActivityAt: parseDate(row.text(10)),
                                  thoughts: memberThoughts[memberId] ?? [])
            } : []
        let pipeOrchestrators = try selection.project.map {
            try orchestrators(in: $0, pipeId: id, columns: columns)
        } ?? []
        let expanded = try visible.first { $0.id == selection.expandedTask }.map {
            try taskContent($0.id, in: id, reportLimit: selection.reportLimit)
        }
        return PipeDetail(id: id, worker: worker, filter: selection.filter, search: selection.search,
                          tasks: visible, hasMoreTasks: tasks.count > visible.count,
                          orchestrators: pipeOrchestrators, members: members, expanded: expanded)
    }

    private func orchestrators(in project: String, pipeId: String?, columns: Set<String>) throws -> [PipeOrchestrator] {
        let hasBindings = try !query(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='agent_bindings'", map: { $0.int(0) }
        ).isEmpty
        guard hasBindings else { return [] }
        var authoredCounts: [String: Int] = [:]
        if let pipeId, columns.contains("created_by") {
            let rows = try query("""
                SELECT created_by, COUNT(*) FROM pipe_tasks
                WHERE pipe_id=? AND created_by IS NOT NULL GROUP BY created_by
                """, [.text(pipeId)]) { row in
                    (row.string(0), row.int(1))
                }
            authoredCounts = Dictionary(uniqueKeysWithValues: rows)
        }
        let rows = try query("SELECT session, scope FROM agent_bindings ORDER BY rowid DESC") { row in
            (row.string(0), row.string(1))
        }
        var results: [PipeOrchestrator] = []
        for (session, rawScope) in rows {
            guard let data = rawScope.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["worker"] == nil,
                  object["detached_at"] == nil,
                  (object["project"] as? String) == project else { continue }
            let scopePipe = object["pipe"] as? String
            if let pipeId, let scopePipe, scopePipe != pipeId { continue }
            let author = (object["author"] as? String) ?? "Unknown vendor (Unnamed session) | \(session)"
            let vendor = (object["vendor"] as? String) ?? Self.parsedVendor(from: author) ?? "Orchestrator"
            let sessionName = (object["session_name"] as? String) ?? Self.parsedName(from: author) ?? session
            let sessionId = (object["session_id"] as? String) ?? session
            results.append(PipeOrchestrator(id: session, vendor: vendor, sessionName: sessionName,
                                            sessionId: sessionId, scopePipeId: scopePipe,
                                            author: author, authoredTasks: authoredCounts[author] ?? 0))
        }
        return results
    }

    private static func parsedVendor(from author: String) -> String? {
        guard let paren = author.firstIndex(of: "(") else { return nil }
        let vendor = author[..<paren].trimmingCharacters(in: .whitespaces)
        return vendor.isEmpty ? nil : vendor
    }

    private static func parsedName(from author: String) -> String? {
        guard let open = author.firstIndex(of: "("),
              let close = author.firstIndex(of: ")"), open < close else { return nil }
        let name = author[author.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    private func taskContent(_ id: Int, in pipe: String, reportLimit: Int) throws -> TaskContent {
        let body = try taskBody(id, in: pipe)
        let reports = try query("""
            SELECT id, task_id, body, kind, attempt, at FROM pipe_reports WHERE task_id=?
            ORDER BY id DESC LIMIT ?
            """, [.integer(id), .integer(reportLimit + 1)]) { row in
                guard let at = parseDate(row.string(5)) else {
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

    func optionalInt(_ column: Int32) -> Int? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, column))
    }

    func string(_ column: Int32) -> String { text(column) ?? "" }

    func text(_ column: Int32) -> String? {
        guard let start = sqlite3_column_text(statement, column) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: start, count: Int(sqlite3_column_bytes(statement, column))),
                      as: UTF8.self)
    }
}
