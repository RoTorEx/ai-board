import Darwin
import Foundation
import SQLite3

/// Clean relational SQLite WAL repository (`board.db`) using monotonic RFC 9562 UUIDv7 primary keys
/// across `projects`, `streams`, `tasks` (with per-project `seq`), `members`, `reports`,
/// `worker_thoughts`, and `agent_bindings`.
public final class PipeStore: @unchecked Sendable {
    /// Application ID `AIFL` (AI Board v2 UUIDv7 relational schema) — distinct from legacy `AIPE` and tactical `AIBD`.
    public static let applicationID = 0x4149_464C

    public static let fullSchema: [String] = [
        """
        CREATE TABLE projects (
            id TEXT PRIMARY KEY NOT NULL,
            hop_key TEXT NOT NULL UNIQUE,
            name TEXT NOT NULL,
            scope TEXT NOT NULL,
            created_at TEXT NOT NULL
        )
        """,
        """
        CREATE TABLE streams (
            id TEXT PRIMARY KEY NOT NULL,
            project_id TEXT NOT NULL REFERENCES projects(id),
            name TEXT NOT NULL COLLATE NOCASE,
            created_at TEXT NOT NULL,
            UNIQUE(project_id, name)
        )
        """,
        """
        CREATE TABLE members (
            id TEXT PRIMARY KEY NOT NULL,
            stream_id TEXT NOT NULL REFERENCES streams(id),
            vendor TEXT NOT NULL COLLATE NOCASE,
            session_name TEXT NOT NULL,
            session_id TEXT NOT NULL,
            attached_at TEXT NOT NULL,
            detached_at TEXT,
            wait_id TEXT,
            waiting_until TEXT,
            journal_path TEXT,
            live_state TEXT,
            active_tool TEXT,
            last_activity_at TEXT,
            last_journal_offset INTEGER DEFAULT 0
        )
        """,
        """
        CREATE UNIQUE INDEX active_stream_session
           ON members(stream_id, vendor, session_id) WHERE detached_at IS NULL
        """,
        """
        CREATE INDEX members_active_session_idx
           ON members(session_id) WHERE detached_at IS NULL
        """,
        """
        CREATE TABLE tasks (
            id TEXT PRIMARY KEY NOT NULL,
            project_id TEXT NOT NULL REFERENCES projects(id),
            stream_id TEXT REFERENCES streams(id),
            seq INTEGER NOT NULL,
            title TEXT NOT NULL,
            body TEXT NOT NULL,
            status TEXT NOT NULL CHECK(status IN ('draft','queued','running','waiting_review','review','blocked','done')),
            attempt INTEGER NOT NULL DEFAULT 0,
            queued_at TEXT NOT NULL,
            claimed_at TEXT,
            created_at TEXT NOT NULL,
            created_by TEXT,
            member_id TEXT REFERENCES members(id),
            UNIQUE(project_id, seq)
        )
        """,
        "CREATE INDEX tasks_stream_queue_idx ON tasks(stream_id, status, queued_at, id)",
        "CREATE INDEX tasks_project_idx ON tasks(project_id, stream_id, status, seq)",
        """
        CREATE UNIQUE INDEX one_member_running_task ON tasks(member_id)
           WHERE status='running' AND member_id IS NOT NULL
        """,
        """
        CREATE TRIGGER clear_ready_task_member AFTER UPDATE OF status ON tasks
           WHEN NEW.status IN ('draft','queued') AND NEW.member_id IS NOT NULL
           BEGIN UPDATE tasks SET member_id=NULL WHERE id=NEW.id; END
        """,
        """
        CREATE TABLE reports (
            id TEXT PRIMARY KEY NOT NULL,
            task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
            attempt INTEGER NOT NULL,
            kind TEXT NOT NULL CHECK(kind IN ('progress','blocked','done')),
            body TEXT NOT NULL,
            at TEXT NOT NULL,
            UNIQUE(task_id, attempt, kind, body)
        )
        """,
        """
        CREATE TABLE worker_thoughts (
            id INTEGER PRIMARY KEY,
            member_id TEXT NOT NULL REFERENCES members(id) ON DELETE CASCADE,
            task_id TEXT REFERENCES tasks(id) ON DELETE SET NULL,
            kind TEXT NOT NULL CHECK(kind IN ('thinking','tool_start','tool_done','assistant_note')),
            summary TEXT NOT NULL,
            created_at TEXT NOT NULL,
            source_hash TEXT NOT NULL,
            UNIQUE(member_id, source_hash)
        )
        """,
        "CREATE INDEX worker_thoughts_member_idx ON worker_thoughts(member_id, id DESC)",
        """
        CREATE TABLE agent_bindings (
            session TEXT PRIMARY KEY NOT NULL,
            scope TEXT NOT NULL
        )
        """,
        """
        CREATE TABLE assignment_requests (
            scope_id TEXT NOT NULL,
            request TEXT NOT NULL,
            task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
            PRIMARY KEY(scope_id, request)
        )
        """
    ]

    public let paths: AIBoardPaths

    public init(paths: AIBoardPaths = AIBoardPaths()) {
        self.paths = paths
    }

    public func connect(initialize: Bool = true) throws -> SQLiteConnection {
        try SQLiteConnection.openReadWrite(
            path: paths.boardDB.path,
            privateDirectory: paths.home,
            applicationID: Self.applicationID,
            schema: Self.fullSchema,
            initialize: initialize
        )
    }

    // MARK: - Internal Row Types

    public struct ProjectRow: Sendable, Equatable {
        public let id: String
        public let hopKey: String
        public let name: String
        public let scope: String
    }

    public struct StreamRow: Sendable, Equatable {
        public let id: String
        public let projectID: String
        public let projectKey: String
        public let name: String
    }

    public enum ResolvedTarget: Sendable, Equatable {
        case project(ProjectRow)
        case stream(StreamRow)
    }

    // MARK: - Hop Catalog & Projects

    public static func projectsFromHop(hopBinary: URL = AIBoardPaths.defaultHopBinary) -> ProjectCatalog {
        struct HopEntry: Decodable {
            let domain: String?
            let scope: String?
            let name: String
            let path: String
            let available: Bool
            let jumpRoot: Bool

            enum CodingKeys: String, CodingKey {
                case domain, scope, name, path, available
                case jumpRoot = "jump_root"
            }
        }
        var catalog: [String: Project] = [:]
        var errorMessage: String?
        func list(_ arguments: [String]) throws -> [HopEntry] {
            let out = try SubprocessRunner.run(
                executable: hopBinary,
                arguments: arguments,
                captureStderr: true,
                timeoutSeconds: 5
            )
            guard out.status == 0 else {
                let err = String(decoding: out.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw BoardError(message: err.isEmpty ? "exit status \(out.status)" : err)
            }
            return try JSONDecoder().decode([HopEntry].self, from: out.stdout)
        }
        do {
            var entries = try list(["list", "--json"])
            // Before Hop 0.9 the unqualified list covered only the default scope.
            if let first = entries.first, first.domain == nil, first.scope != nil {
                entries = try list(["list", "--json", "--all-scopes"])
            }
            for entry in entries where entry.available && !entry.jumpRoot {
                guard let scope = entry.domain ?? entry.scope else {
                    throw BoardError(message: "missing Hop domain")
                }
                guard scope != "archive", !scope.hasSuffix("-archive") else { continue }
                let key = "\(scope)/\(entry.name)"
                catalog[key] = Project(id: key, uuid: nil, name: entry.name, scope: scope, path: entry.path, available: true)
            }
        } catch {
            errorMessage = "Hop could not list projects: \(error.localizedDescription)"
        }
        let sorted = catalog.values.sorted {
            if $0.scope != $1.scope { return $0.scope < $1.scope }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return ProjectCatalog(projects: sorted, hopError: errorMessage)
    }

    public func projects(hopBinary: URL = AIBoardPaths.defaultHopBinary) -> ProjectCatalog {
        let hop = Self.projectsFromHop(hopBinary: hopBinary)
        var byKey: [String: Project] = Dictionary(uniqueKeysWithValues: hop.projects.map { ($0.hopKey, $0) })

        if FileManager.default.fileExists(atPath: paths.boardDB.path),
           let conn = try? SQLiteConnection.openQueryOnly(path: paths.boardDB.path, applicationID: Self.applicationID, busyTimeoutMs: 500),
           let rows = try? conn.query("SELECT id, hop_key, name, scope FROM projects", map: { ($0.string(0), $0.string(1), $0.string(2), $0.string(3)) }) {
            for (uuid, hopKey, name, scope) in rows {
                if let existing = byKey[hopKey] {
                    byKey[hopKey] = Project(id: existing.hopKey, uuid: uuid, name: existing.name, scope: existing.scope, path: existing.path, available: existing.available)
                } else {
                    byKey[hopKey] = Project(id: hopKey, uuid: uuid, name: name, scope: scope, path: nil, available: false)
                }
            }
        }
        let sorted = byKey.values.sorted {
            if $0.scope != $1.scope { return $0.scope < $1.scope }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return ProjectCatalog(projects: sorted, hopError: hop.hopError)
    }

    /// Idempotently registers a Hop project in `projects` and returns its persistent UUIDv7 `id`.
    @discardableResult
    public func ensureProject(hopKey rawKey: String, name rawName: String? = nil, scope rawScope: String? = nil) throws -> ProjectRow {
        let key = try DomainValidation.cleanLine(rawKey, field: "project")
        let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
        let derivedScope = rawScope ?? (parts.count == 2 ? parts[0] : "local")
        let derivedName = rawName ?? (parts.count == 2 ? parts[1] : key)
        let db = try connect(initialize: true)
        return try db.transaction(write: true) {
            try ensureProjectInTransaction(db, selector: key, name: derivedName, scope: derivedScope)
        }
    }

    private func ensureProjectInTransaction(_ db: SQLiteConnection, selector: String, name: String? = nil, scope: String? = nil) throws -> ProjectRow {
        if let existing = try findProject(db, selector: selector) {
            return existing
        }
        let parts = selector.split(separator: "/", maxSplits: 1).map(String.init)
        let finalScope = scope ?? (parts.count == 2 ? parts[0] : "local")
        let finalName = name ?? (parts.count == 2 ? parts[1] : selector)
        let id = UUIDv7.generate()
        try db.run(
            "INSERT INTO projects(id, hop_key, name, scope, created_at) VALUES (?,?,?,?,?)",
            [.text(id), .text(selector), .text(finalName), .text(finalScope), .text(AIBoardTime.utcStamp())]
        )
        return ProjectRow(id: id, hopKey: selector, name: finalName, scope: finalScope)
    }

    public func findProject(_ db: SQLiteConnection, selector rawSelector: String) throws -> ProjectRow? {
        let selector = rawSelector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selector.isEmpty else { return nil }
        if UUIDv7.isUUID(selector) {
            return try db.query(
                "SELECT id, hop_key, name, scope FROM projects WHERE id=?",
                [.text(selector.lowercased())],
                map: { ProjectRow(id: $0.string(0), hopKey: $0.string(1), name: $0.string(2), scope: $0.string(3)) }
            ).first
        }
        if let exact = try db.query(
            "SELECT id, hop_key, name, scope FROM projects WHERE hop_key=?",
            [.text(selector)],
            map: { ProjectRow(id: $0.string(0), hopKey: $0.string(1), name: $0.string(2), scope: $0.string(3)) }
        ).first {
            return exact
        }
        let matches = try db.query(
            "SELECT id, hop_key, name, scope FROM projects WHERE LOWER(name)=LOWER(?)",
            [.text(selector)],
            map: { ProjectRow(id: $0.string(0), hopKey: $0.string(1), name: $0.string(2), scope: $0.string(3)) }
        )
        if matches.count == 1 { return matches[0] }
        if matches.count > 1 {
            throw BoardError(message: "project '\(selector)' is ambiguous; pass its UUID or scope/name")
        }
        return nil
    }

    public func findStream(_ db: SQLiteConnection, selector rawSelector: String, projectID: String? = nil) throws -> StreamRow? {
        let selector = rawSelector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selector.isEmpty else { return nil }
        if UUIDv7.isUUID(selector) {
            var sql = """
                SELECT s.id, s.project_id, p.hop_key, s.name
                FROM streams s JOIN projects p ON p.id=s.project_id
                WHERE s.id=?
                """
            var params: [SQLValue] = [.text(selector.lowercased())]
            if let projectID {
                sql += " AND s.project_id=?"
                params.append(.text(projectID))
            }
            return try db.query(sql, params, map: {
                StreamRow(id: $0.string(0), projectID: $0.string(1), projectKey: $0.string(2), name: $0.string(3))
            }).first
        }
        guard let projectID else { return nil }
        return try db.query(
            """
            SELECT s.id, s.project_id, p.hop_key, s.name
            FROM streams s JOIN projects p ON p.id=s.project_id
            WHERE s.project_id=? AND s.name=? COLLATE NOCASE
            LIMIT 1
            """,
            [.text(projectID), .text(selector)],
            map: { StreamRow(id: $0.string(0), projectID: $0.string(1), projectKey: $0.string(2), name: $0.string(3)) }
        ).first
    }

    /// Universal target lookup: resolves any UUIDv7 (or Hop key) into a Project or a Stream.
    public func resolveTarget(_ db: SQLiteConnection, selector rawSelector: String) throws -> ResolvedTarget? {
        let selector = rawSelector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selector.isEmpty else { return nil }
        if let stream = try findStream(db, selector: selector) {
            return .stream(stream)
        }
        if let project = try findProject(db, selector: selector) {
            return .project(project)
        }
        return nil
    }

    /// Resolves a task by UUIDv7 `id` OR per-project `seq` (e.g. `"3"` or `"#3"`).
    public func resolveTaskID(_ db: SQLiteConnection, ref rawRef: String, projectID: String? = nil, streamID: String? = nil) throws -> (id: String, seq: Int, projectID: String, streamID: String?) {
        let ref = rawRef.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard !ref.isEmpty else { throw BoardError(message: "provide a task ID or #number") }

        var clauses: [String] = []
        var params: [SQLValue] = []
        if UUIDv7.isUUID(ref) {
            clauses.append("id=?")
            params.append(.text(ref.lowercased()))
        } else if let seq = Int(ref), seq > 0 {
            guard projectID != nil || streamID != nil else {
                throw BoardError(message: "pass a task UUID or specify project/session when using #\(seq)")
            }
            clauses.append("seq=?")
            params.append(.integer(seq))
        } else {
            throw BoardError(message: "invalid task reference '\(rawRef)'; use a task UUID or #number")
        }
        if let projectID {
            clauses.append("project_id=?")
            params.append(.text(projectID))
        }
        if let streamID {
            clauses.append("stream_id=?")
            params.append(.text(streamID))
        }

        let matches = try db.query(
            "SELECT id, seq, project_id, stream_id FROM tasks WHERE \(clauses.joined(separator: " AND "))",
            params,
            map: { ($0.string(0), $0.int(1), $0.string(2), $0.text(3)) }
        )
        guard let first = matches.first else {
            throw BoardError(message: "unknown task '\(rawRef)'")
        }
        if matches.count > 1 {
            throw BoardError(message: "task reference '\(rawRef)' is ambiguous across projects; use the task UUID")
        }
        return first
    }

    // MARK: - Stream Lifecycle

    public func createStream(project projectSelector: String, name rawName: String, hopBinary: URL = AIBoardPaths.defaultHopBinary) throws -> [String: Any] {
        let name = try DomainValidation.cleanLine(rawName, field: "stream name")
        let cleanedProj = try DomainValidation.cleanLine(projectSelector, field: "project")
        let db = try connect(initialize: true)

        let result: (streamID: String, project: ProjectRow) = try db.transaction(write: true) {
            let proj: ProjectRow
            if let existing = try findProject(db, selector: cleanedProj) {
                proj = existing
            } else {
                guard !UUIDv7.isUUID(cleanedProj) else {
                    throw BoardError(message: "unknown project UUID '\(cleanedProj)'")
                }
                let hopCatalog = Self.projectsFromHop(hopBinary: hopBinary).projects
                if let match = hopCatalog.first(where: { $0.hopKey == cleanedProj || $0.name.caseInsensitiveCompare(cleanedProj) == .orderedSame }) {
                    proj = try ensureProjectInTransaction(db, selector: match.hopKey, name: match.name, scope: match.scope)
                } else {
                    proj = try ensureProjectInTransaction(db, selector: cleanedProj)
                }
            }
            let streamID = UUIDv7.generate()
            do {
                try db.run(
                    "INSERT INTO streams(id, project_id, name, created_at) VALUES (?,?,?,?)",
                    [.text(streamID), .text(proj.id), .text(name), .text(AIBoardTime.utcStamp())]
                )
            } catch {
                throw BoardError(message: "a stream named '\(name)' already exists in \(proj.hopKey)")
            }
            return (streamID, proj)
        }
        AIBoardIPC.postBoardChanged()
        return [
            "id": result.streamID,
            "project_id": result.project.id,
            "project": result.project.hopKey,
            "name": name
        ]
    }

    /// Backwards-compatible alias for `createStream`.
    public func createPipe(project: String, name: String) throws -> [String: Any] {
        try createStream(project: project, name: name)
    }

    public func renameStream(streamID: String, to rawName: String) throws -> [String: Any] {
        let name = try DomainValidation.cleanLine(rawName, field: "stream name")
        let db = try connect(initialize: false)
        try db.transaction(write: true) {
            guard let stream = try findStream(db, selector: streamID) else {
                throw BoardError(message: "unknown stream")
            }
            if stream.name == name { return }
            do {
                try db.run("UPDATE streams SET name=? WHERE id=?", [.text(name), .text(stream.id)])
            } catch {
                throw BoardError(message: "a stream named '\(name)' already exists in this project")
            }
        }
        AIBoardIPC.postBoardChanged()
        return ["id": streamID, "name": name]
    }

    public func deleteStream(streamID: String) throws -> [String: Any] {
        let db = try connect(initialize: false)
        try db.transaction(write: true) {
            guard let stream = try findStream(db, selector: streamID) else {
                throw BoardError(message: "unknown stream")
            }
            let running = try db.scalarInt("SELECT COUNT(*) FROM tasks WHERE stream_id=? AND status='running'", [.text(stream.id)]) ?? 0
            if running > 0 {
                throw BoardError(message: "resolve the in-progress task before deleting this stream")
            }
            // Return remaining non-running tasks to Project Inbox? No: delete stream tasks explicitly only if user confirmed, OR delete cleanly.
            let taskIDs = try db.query("SELECT id FROM tasks WHERE stream_id=?", [.text(stream.id)], map: { $0.string(0) })
            if !taskIDs.isEmpty {
                let ph = Array(repeating: "?", count: taskIDs.count).joined(separator: ",")
                let vals = taskIDs.map(SQLValue.text)
                try db.run("DELETE FROM assignment_requests WHERE task_id IN (\(ph))", vals)
                try db.run("DELETE FROM reports WHERE task_id IN (\(ph))", vals)
                try db.run("DELETE FROM tasks WHERE id IN (\(ph))", vals)
            }
            try db.run("DELETE FROM worker_thoughts WHERE member_id IN (SELECT id FROM members WHERE stream_id=?)", [.text(stream.id)])
            try db.run("DELETE FROM members WHERE stream_id=?", [.text(stream.id)])
            try db.run("DELETE FROM streams WHERE id=?", [.text(stream.id)])
            // Mark any stream-scoped bindings as detached.
            let bindings = try db.query("SELECT session, scope FROM agent_bindings", map: { ($0.string(0), $0.string(1)) })
            let now = AIBoardTime.utcStamp()
            for (session, raw) in bindings {
                guard let data = raw.data(using: .utf8),
                      var scope = try? JSONDecoder().decode(AgentBindingScope.self, from: data),
                      scope.streamID == stream.id, scope.detachedAt == nil else { continue }
                scope.detachedAt = now
                if let encoded = try? JSONEncoder().encode(scope), let str = String(data: encoded, encoding: .utf8) {
                    try db.run("UPDATE agent_bindings SET scope=? WHERE session=?", [.text(str), .text(session)])
                }
            }
        }
        AIBoardIPC.postBoardChanged()
        return ["id": streamID, "deleted": true]
    }

    public func detachMember(streamID: String, memberID: String) throws -> [String: Any] {
        let db = try connect(initialize: false)
        try db.transaction(write: true) {
            guard let row = try db.query(
                "SELECT detached_at FROM members WHERE id=? AND stream_id=?",
                [.text(memberID), .text(streamID)],
                map: { $0.text(0) }
            ).first else {
                throw BoardError(message: "unknown agent in this stream")
            }
            if row != nil { return }
            let busy = try db.scalarInt("SELECT COUNT(*) FROM tasks WHERE member_id=? AND status='running'", [.text(memberID)]) ?? 0
            if busy > 0 {
                throw BoardError(message: "resolve the in-progress task before detaching this agent")
            }
            try db.run(
                "UPDATE members SET detached_at=?, wait_id=NULL, waiting_until=NULL WHERE id=?",
                [.text(AIBoardTime.utcStamp()), .text(memberID)]
            )
        }
        AIBoardIPC.postBoardChanged()
        return ["stream_id": streamID, "member_id": memberID, "detached": true]
    }

    public func detachOrchestrator(session: String) throws -> [String: Any] {
        let db = try connect(initialize: false)
        try db.transaction(write: true) {
            guard let raw = try db.scalarText("SELECT scope FROM agent_bindings WHERE session=?", [.text(session)]),
                  let data = raw.data(using: .utf8),
                  var scope = try? JSONDecoder().decode(AgentBindingScope.self, from: data),
                  !scope.isWorker else {
                throw BoardError(message: "unknown orchestrator session")
            }
            if scope.detachedAt == nil {
                scope.detachedAt = AIBoardTime.utcStamp()
                let encoded = try JSONEncoder().encode(scope)
                try db.run("UPDATE agent_bindings SET scope=? WHERE session=?", [.text(String(decoding: encoded, as: UTF8.self)), .text(session)])
            }
        }
        AIBoardIPC.postBoardChanged()
        return ["session": session, "detached": true]
    }

    // MARK: - Task Mutations

    public func createTask(
        project rawProject: String?,
        streamID rawStream: String? = nil,
        title rawTitle: String,
        body rawBody: String,
        request rawRequest: String? = nil,
        draft: Bool = false,
        author: String = "User",
        hopBinary: URL = AIBoardPaths.defaultHopBinary
    ) throws -> [String: Any] {
        let title = try DomainValidation.cleanLine(rawTitle, field: "task title")
        let body = try DomainValidation.validateBody(rawBody, allowEmpty: draft)
        let request = try rawRequest.map { try DomainValidation.cleanLine($0, field: "assignment request") }
        let cleanedProject = try rawProject.map { try DomainValidation.cleanLine($0, field: "project") }
        let cleanedStream = try rawStream.map { try DomainValidation.cleanLine($0, field: "stream") }
        guard cleanedProject != nil || cleanedStream != nil else {
            throw BoardError(message: "provide a project or stream ID for the task")
        }

        let db = try connect(initialize: true)
        let outcome: (id: String, seq: Int, projectID: String, projectKey: String, streamID: String?) = try db.transaction(write: true) {
            let proj: ProjectRow
            let resolvedStreamID: String?

            if let cleanedStream {
                if let stream = try findStream(db, selector: cleanedStream) {
                    if let cleanedProject, let explicitProj = try findProject(db, selector: cleanedProject), explicitProj.id != stream.projectID {
                        throw BoardError(message: "target stream belongs to another project")
                    }
                    proj = ProjectRow(id: stream.projectID, hopKey: stream.projectKey, name: "", scope: "")
                    resolvedStreamID = stream.id
                } else if let cleanedProject, let explicitProj = try findProject(db, selector: cleanedProject),
                          let stream = try findStream(db, selector: cleanedStream, projectID: explicitProj.id) {
                    proj = explicitProj
                    resolvedStreamID = stream.id
                } else {
                    throw BoardError(message: "unknown stream '\(cleanedStream)'")
                }
            } else {
                let pSel = cleanedProject!
                if let existing = try findProject(db, selector: pSel) {
                    proj = existing
                } else {
                    guard !UUIDv7.isUUID(pSel) else {
                        throw BoardError(message: "unknown project UUID '\(pSel)'")
                    }
                    let hopCatalog = Self.projectsFromHop(hopBinary: hopBinary).projects
                    if let match = hopCatalog.first(where: { $0.hopKey == pSel || $0.name.caseInsensitiveCompare(pSel) == .orderedSame }) {
                        proj = try ensureProjectInTransaction(db, selector: match.hopKey, name: match.name, scope: match.scope)
                    } else {
                        proj = try ensureProjectInTransaction(db, selector: pSel)
                    }
                }
                resolvedStreamID = nil
            }

            let scopeKey = resolvedStreamID ?? proj.id
            if let request {
                if let prior = try db.query(
                    """
                    SELECT t.id, t.seq, t.title, t.body, t.stream_id FROM assignment_requests r
                    JOIN tasks t ON t.id=r.task_id WHERE r.scope_id=? AND r.request=?
                    """,
                    [.text(scopeKey), .text(request)],
                    map: { ($0.string(0), $0.int(1), $0.string(2), $0.string(3), $0.text(4)) }
                ).first {
                    if prior.2 != title || prior.3 != body {
                        throw BoardError(message: "this assignment request already has different task text")
                    }
                    return (prior.0, prior.1, proj.id, proj.hopKey, prior.4)
                }
            }

            let nextSeq = (try db.scalarInt("SELECT COALESCE(MAX(seq), 0) FROM tasks WHERE project_id=?", [.text(proj.id)]) ?? 0) + 1
            let taskID = UUIDv7.generate()
            let now = AIBoardTime.utcStamp()
            try db.run(
                """
                INSERT INTO tasks(id, project_id, stream_id, seq, title, body, status, queued_at, created_at, created_by)
                VALUES (?,?,?,?,?,?,?,?,?,?)
                """,
                [
                    .text(taskID), .text(proj.id), resolvedStreamID.map(SQLValue.text) ?? .null,
                    .integer(nextSeq), .text(title), .text(body), .text(draft ? "draft" : "queued"),
                    .text(now), .text(now), .text(author)
                ]
            )
            if let request {
                try db.run(
                    "INSERT INTO assignment_requests(scope_id, request, task_id) VALUES (?,?,?)",
                    [.text(scopeKey), .text(request), .text(taskID)]
                )
            }
            return (taskID, nextSeq, proj.id, proj.hopKey, resolvedStreamID)
        }
        AIBoardIPC.postBoardChanged()
        return [
            "id": outcome.id,
            "seq": outcome.seq,
            "project_id": outcome.projectID,
            "project": outcome.projectKey,
            "stream_id": outcome.streamID ?? NSNull(),
            "title": title
        ]
    }

    public func moveTask(
        taskRef: String,
        toStreamSelector: String?,
        expectedProjectID: String? = nil
    ) throws -> [String: Any] {
        let db = try connect(initialize: false)
        let outcome: (id: String, seq: Int, projectID: String, streamID: String?, status: String, title: String) = try db.transaction(write: true) {
            let resolved = try resolveTaskID(db, ref: taskRef, projectID: expectedProjectID)
            guard let row = try db.query(
                "SELECT status, queued_at, title FROM tasks WHERE id=?",
                [.text(resolved.id)],
                map: { ($0.string(0), $0.string(1), $0.string(2)) }
            ).first else {
                throw BoardError(message: "unknown task '\(taskRef)'")
            }
            if row.0 == "running" {
                throw BoardError(message: "resolve or pause the in-progress task before moving it to another stream")
            }
            let targetStreamID: String?
            if let sel = toStreamSelector?.trimmingCharacters(in: .whitespacesAndNewlines), !sel.isEmpty {
                guard let target = try findStream(db, selector: sel, projectID: resolved.projectID) else {
                    throw BoardError(message: "target stream not found in this project")
                }
                targetStreamID = target.id
            } else {
                targetStreamID = nil
            }
            if resolved.streamID == targetStreamID {
                return (resolved.id, resolved.seq, resolved.projectID, targetStreamID, row.0, row.2)
            }
            let queuedAt = (row.0 == "queued" && targetStreamID != nil) ? AIBoardTime.utcStamp() : row.1
            try db.run(
                "UPDATE tasks SET stream_id=?, member_id=NULL, queued_at=? WHERE id=?",
                [targetStreamID.map(SQLValue.text) ?? .null, .text(queuedAt), .text(resolved.id)]
            )
            return (resolved.id, resolved.seq, resolved.projectID, targetStreamID, row.0, row.2)
        }
        AIBoardIPC.postBoardChanged()
        return [
            "id": outcome.id,
            "seq": outcome.seq,
            "project_id": outcome.projectID,
            "stream_id": outcome.streamID ?? NSNull(),
            "status": outcome.status,
            "title": outcome.title
        ]
    }

    public func setReadiness(taskRef: String, ready: Bool, projectID: String? = nil, streamID: String? = nil) throws -> [String: Any] {
        let targetStatus = ready ? "queued" : "draft"
        let db = try connect(initialize: false)
        let info: (id: String, seq: Int) = try db.transaction(write: true) {
            let resolved = try resolveTaskID(db, ref: taskRef, projectID: projectID, streamID: streamID)
            guard let row = try db.query(
                "SELECT status, body, queued_at FROM tasks WHERE id=?",
                [.text(resolved.id)],
                map: { ($0.string(0), $0.string(1), $0.string(2)) }
            ).first else {
                throw BoardError(message: "unknown task '\(taskRef)'")
            }
            guard row.0 == "draft" || row.0 == "queued" else {
                throw BoardError(message: "readiness can only change for a draft or an unclaimed ready task")
            }
            if row.0 != targetStatus {
                if ready && row.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw BoardError(message: "add instructions before marking the task ready")
                }
                let queuedAt = ready ? AIBoardTime.utcStamp() : row.2
                try db.run("UPDATE tasks SET status=?, queued_at=? WHERE id=?", [.text(targetStatus), .text(queuedAt), .text(resolved.id)])
            }
            return (resolved.id, resolved.seq)
        }
        AIBoardIPC.postBoardChanged()
        return ["id": info.id, "seq": info.seq, "status": targetStatus]
    }

    public func editTask(taskRef: String, title rawTitle: String, body rawBody: String, projectID: String? = nil, streamID: String? = nil) throws -> [String: Any] {
        let title = try DomainValidation.cleanLine(rawTitle, field: "task title")
        let db = try connect(initialize: false)
        let info: (id: String, seq: Int, status: String) = try db.transaction(write: true) {
            let resolved = try resolveTaskID(db, ref: taskRef, projectID: projectID, streamID: streamID)
            guard let current = try db.scalarText("SELECT status FROM tasks WHERE id=?", [.text(resolved.id)]) else {
                throw BoardError(message: "unknown task '\(taskRef)'")
            }
            guard current == "draft" || current == "queued" else {
                throw BoardError(message: "only a draft or an unclaimed ready task can be edited")
            }
            let body = try DomainValidation.validateBody(rawBody, allowEmpty: current == "draft")
            try db.run("UPDATE tasks SET title=?, body=? WHERE id=?", [.text(title), .text(body), .text(resolved.id)])
            return (resolved.id, resolved.seq, current)
        }
        AIBoardIPC.postBoardChanged()
        return ["id": info.id, "seq": info.seq, "status": info.status]
    }

    public func requestChanges(taskRef: String, feedback rawFeedback: String, memberID: String? = nil, projectID: String? = nil, streamID: String? = nil) throws -> [String: Any] {
        let feedback = try DomainValidation.validateBody(rawFeedback).trimmingCharacters(in: .whitespacesAndNewlines)
        let db = try connect(initialize: false)
        let info: (id: String, seq: Int, status: String) = try db.transaction(write: true) {
            let resolved = try resolveTaskID(db, ref: taskRef, projectID: projectID, streamID: streamID)
            guard let row = try db.query(
                "SELECT status, body, attempt, queued_at, stream_id FROM tasks WHERE id=?",
                [.text(resolved.id)],
                map: { ($0.string(0), $0.string(1), $0.int(2), $0.string(3), $0.text(4)) }
            ).first else {
                throw BoardError(message: "unknown task '\(taskRef)'")
            }
            if row.0 == "running" {
                throw BoardError(message: "resolve or pause the in-progress task before requesting changes")
            }
            let heading = row.2 > 0 ? "### Review feedback (after attempt \(row.2))" : "### Review feedback"
            let existing = row.1.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
            let updatedBody = existing.isEmpty ? "\(heading)\n\n\(feedback)" : "\(existing)\n\n---\n\n\(heading)\n\n\(feedback)"
            let now = AIBoardTime.utcStamp()

            let status: String
            let owner: SQLValue
            let attempt: Int
            let claimedAt: SQLValue
            let queuedAt: String

            if let memberID {
                guard let taskStreamID = row.4 else {
                    throw BoardError(message: "assign this task to a stream before assigning it to an agent")
                }
                guard let mStream = try db.scalarText("SELECT stream_id FROM members WHERE id=? AND detached_at IS NULL", [.text(memberID)]),
                      mStream == taskStreamID else {
                    throw BoardError(message: "select an active agent attached to this stream")
                }
                if (try db.scalarInt("SELECT COUNT(*) FROM tasks WHERE member_id=? AND status='running'", [.text(memberID)]) ?? 0) > 0 {
                    throw BoardError(message: "this agent already has an in-progress task")
                }
                status = "running"
                owner = .text(memberID)
                attempt = row.2 + 1
                claimedAt = .text(now)
                queuedAt = row.3
            } else {
                status = "queued"
                owner = .null
                attempt = row.2
                claimedAt = .null
                queuedAt = now
            }

            try db.run(
                "UPDATE tasks SET body=?, status=?, member_id=?, attempt=?, claimed_at=?, queued_at=? WHERE id=?",
                [.text(updatedBody), .text(status), owner, .integer(attempt), claimedAt, .text(queuedAt), .text(resolved.id)]
            )
            return (resolved.id, resolved.seq, status)
        }
        AIBoardIPC.postBoardChanged()
        return ["id": info.id, "seq": info.seq, "status": info.status]
    }

    public func setStatus(taskRef: String, status: String, memberID: String? = nil, projectID: String? = nil, streamID: String? = nil) throws -> [String: Any] {
        let db = try connect(initialize: false)
        let info: (id: String, seq: Int) = try db.transaction(write: true) {
            let resolved = try resolveTaskID(db, ref: taskRef, projectID: projectID, streamID: streamID)
            guard let row = try db.query(
                "SELECT status, body, attempt, claimed_at, queued_at, member_id, stream_id FROM tasks WHERE id=?",
                [.text(resolved.id)],
                map: { ($0.string(0), $0.string(1), $0.int(2), $0.text(3), $0.string(4), $0.text(5), $0.text(6)) }
            ).first else {
                throw BoardError(message: "unknown task '\(taskRef)'")
            }
            if row.0 == status { return (resolved.id, resolved.seq) }
            if (status == "queued" || status == "running") && row.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw BoardError(message: "add instructions before marking the task ready")
            }
            var owner = row.5
            var attempt = row.2
            var claimedAt = row.3
            var queuedAt = row.4
            if status == "running" {
                guard let taskStreamID = row.6 else {
                    throw BoardError(message: "assign this task to a stream before starting it")
                }
                guard let memberID else {
                    throw BoardError(message: "select an active worker in this stream to start the task")
                }
                guard let mStream = try db.scalarText("SELECT stream_id FROM members WHERE id=? AND detached_at IS NULL", [.text(memberID)]),
                      mStream == taskStreamID else {
                    throw BoardError(message: "select an active agent attached to this stream")
                }
                if (try db.scalarInt("SELECT COUNT(*) FROM tasks WHERE member_id=? AND status='running'", [.text(memberID)]) ?? 0) > 0 {
                    throw BoardError(message: "this agent already has an in-progress task")
                }
                owner = memberID
                attempt += 1
                claimedAt = AIBoardTime.utcStamp()
            } else if status == "draft" || status == "queued" {
                owner = nil
                claimedAt = nil
                if status == "queued" { queuedAt = AIBoardTime.utcStamp() }
            }
            try db.run(
                "UPDATE tasks SET status=?, member_id=?, attempt=?, claimed_at=?, queued_at=? WHERE id=?",
                [.text(status), owner.map(SQLValue.text) ?? .null, .integer(attempt), claimedAt.map(SQLValue.text) ?? .null, .text(queuedAt), .text(resolved.id)]
            )
            return (resolved.id, resolved.seq)
        }
        AIBoardIPC.postBoardChanged()
        return ["id": info.id, "seq": info.seq, "status": status]
    }

    public func deleteTask(taskRef: String, projectID: String? = nil, streamID: String? = nil) throws -> [String: Any] {
        let db = try connect(initialize: false)
        let info: (id: String, seq: Int) = try db.transaction(write: true) {
            let resolved = try resolveTaskID(db, ref: taskRef, projectID: projectID, streamID: streamID)
            guard let status = try db.scalarText("SELECT status FROM tasks WHERE id=?", [.text(resolved.id)]) else {
                throw BoardError(message: "unknown task '\(taskRef)'")
            }
            if status == "running" {
                throw BoardError(message: "resolve the in-progress task before deleting it")
            }
            try db.run("DELETE FROM assignment_requests WHERE task_id=?", [.text(resolved.id)])
            try db.run("DELETE FROM reports WHERE task_id=?", [.text(resolved.id)])
            try db.run("DELETE FROM tasks WHERE id=?", [.text(resolved.id)])
            return (resolved.id, resolved.seq)
        }
        AIBoardIPC.postBoardChanged()
        return ["id": info.id, "seq": info.seq, "deleted": true]
    }

    public func clearDone(streamID: String) throws -> [String: Any] {
        let db = try connect(initialize: false)
        let deleted: Int = try db.transaction(write: true) {
            guard let stream = try findStream(db, selector: streamID) else {
                throw BoardError(message: "unknown stream")
            }
            let ids = try db.query("SELECT id FROM tasks WHERE stream_id=? AND status='done'", [.text(stream.id)], map: { $0.string(0) })
            if !ids.isEmpty {
                let ph = Array(repeating: "?", count: ids.count).joined(separator: ",")
                let vals = ids.map(SQLValue.text)
                try db.run("DELETE FROM assignment_requests WHERE task_id IN (\(ph))", vals)
                try db.run("DELETE FROM reports WHERE task_id IN (\(ph))", vals)
                try db.run("DELETE FROM tasks WHERE id IN (\(ph))", vals)
            }
            return ids.count
        }
        AIBoardIPC.postBoardChanged()
        return ["stream_id": streamID, "deleted": deleted]
    }

    // MARK: - Worker Claim, Resume, Report, Retry & Reports

    public func currentTask(memberID: String) throws -> ClaimedTaskRecord? {
        let db = try connect(initialize: false)
        return try db.transaction(write: false) {
            guard let streamID = try db.scalarText("SELECT stream_id FROM members WHERE id=? AND detached_at IS NULL", [.text(memberID)]) else {
                throw BoardError(message: "agent session is detached or unknown")
            }
            return try db.query(
                """
                SELECT id, seq, stream_id, title, body, status, attempt, queued_at, claimed_at, member_id
                FROM tasks WHERE stream_id=? AND member_id=? AND status='running' LIMIT 1
                """,
                [.text(streamID), .text(memberID)],
                map: {
                    ClaimedTaskRecord(
                        id: $0.string(0), seq: $0.int(1), streamID: $0.string(2), title: $0.string(3),
                        body: $0.string(4), status: $0.string(5), attempt: $0.int(6),
                        queuedAt: $0.string(7), claimedAt: $0.text(8), memberID: $0.text(9)
                    )
                }
            ).first
        }
    }

    public func claim(memberID: String, wait: Double = 0) throws -> ClaimedTaskRecord? {
        try DomainValidation.validateWait(wait)
        let db = try connect(initialize: false)
        let waitID = UUIDv7.generate()
        let deadline = Date().addingTimeInterval(wait)
        let until = AIBoardTime.utcStamp(deadline)
        var waitingRegistered = false

        defer {
            if waitingRegistered {
                _ = try? db.transaction(write: true) {
                    try db.run("UPDATE members SET wait_id=NULL, waiting_until=NULL WHERE id=? AND wait_id=?", [.text(memberID), .text(waitID)])
                }
                AIBoardIPC.postBoardChanged()
            }
        }

        while true {
            let claimed: ClaimedTaskRecord? = try db.transaction(write: true) {
                guard let streamID = try db.scalarText("SELECT stream_id FROM members WHERE id=? AND detached_at IS NULL", [.text(memberID)]) else {
                    throw BoardError(message: "agent session is detached or unknown")
                }
                if let running = try db.query(
                    """
                    SELECT id, seq, stream_id, title, body, status, attempt, queued_at, claimed_at, member_id
                    FROM tasks WHERE stream_id=? AND member_id=? AND status='running' LIMIT 1
                    """,
                    [.text(streamID), .text(memberID)],
                    map: {
                        ClaimedTaskRecord(
                            id: $0.string(0), seq: $0.int(1), streamID: $0.string(2), title: $0.string(3),
                            body: $0.string(4), status: $0.string(5), attempt: $0.int(6),
                            queuedAt: $0.string(7), claimedAt: $0.text(8), memberID: $0.text(9)
                        )
                    }
                ).first {
                    if waitingRegistered {
                        try db.run("UPDATE members SET wait_id=NULL, waiting_until=NULL WHERE id=? AND wait_id=?", [.text(memberID), .text(waitID)])
                        waitingRegistered = false
                        return running
                    }
                    throw BoardError(message: "this worker already has an in-progress task", isRunningTaskConflict: true)
                }
                if let next = try db.query(
                    "SELECT id, seq, title, body, attempt, queued_at FROM tasks WHERE stream_id=? AND status='queued' ORDER BY queued_at, id LIMIT 1",
                    [.text(streamID)],
                    map: { ($0.string(0), $0.int(1), $0.string(2), $0.string(3), $0.int(4), $0.string(5)) }
                ).first {
                    let now = AIBoardTime.utcStamp()
                    let nextAttempt = next.4 + 1
                    try db.run(
                        "UPDATE tasks SET status='running', attempt=?, claimed_at=?, member_id=? WHERE id=?",
                        [.integer(nextAttempt), .text(now), .text(memberID), .text(next.0)]
                    )
                    try db.run("UPDATE members SET wait_id=NULL, waiting_until=NULL WHERE id=?", [.text(memberID)])
                    waitingRegistered = false
                    return ClaimedTaskRecord(
                        id: next.0, seq: next.1, streamID: streamID, title: next.2, body: next.3,
                        status: "running", attempt: nextAttempt, queuedAt: next.5, claimedAt: now, memberID: memberID
                    )
                }
                if wait > 0 && Date() < deadline && !waitingRegistered {
                    try db.run("UPDATE members SET wait_id=?, waiting_until=? WHERE id=?", [.text(waitID), .text(until), .text(memberID)])
                    waitingRegistered = true
                }
                return nil
            }
            if let claimed {
                AIBoardIPC.postBoardChanged()
                return claimed
            }
            if waitingRegistered { AIBoardIPC.postBoardChanged() }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return nil }
            Thread.sleep(forTimeInterval: min(0.25, remaining))
        }
    }

    public func report(
        memberID: String,
        taskRef: String,
        attempt: Int,
        kind: ReportKind,
        body rawBody: String,
        forReview: Bool = false
    ) throws -> [String: Any] {
        let body = try DomainValidation.validateBody(rawBody)
        if forReview && kind != .done {
            throw BoardError(message: "use a done report to send a task for review")
        }
        let db = try connect(initialize: false)
        let outcome: (reportID: String, taskID: String, seq: Int) = try db.transaction(write: true) {
            guard let mRow = try db.query(
                "SELECT m.stream_id, s.project_id FROM members m JOIN streams s ON s.id=m.stream_id WHERE m.id=? AND m.detached_at IS NULL",
                [.text(memberID)],
                map: { ($0.string(0), $0.string(1)) }
            ).first else {
                throw BoardError(message: "agent session is detached or unknown")
            }
            let resolved = try resolveTaskID(db, ref: taskRef, projectID: mRow.1, streamID: mRow.0)
            guard let task = try db.query(
                "SELECT status, attempt, member_id FROM tasks WHERE id=? AND stream_id=?",
                [.text(resolved.id), .text(mRow.0)],
                map: { ($0.string(0), $0.int(1), $0.text(2)) }
            ).first else {
                throw BoardError(message: "task does not belong to this stream")
            }
            if task.2 != memberID {
                throw BoardError(message: "task belongs to another agent in this stream")
            }
            if let existing = try db.scalarText(
                "SELECT id FROM reports WHERE task_id=? AND attempt=? AND kind=? AND body=?",
                [.text(resolved.id), .integer(attempt), .text(kind.rawValue), .text(body)]
            ) {
                if forReview && task.0 == "done" && task.1 == attempt {
                    try db.run("UPDATE tasks SET status='waiting_review' WHERE id=?", [.text(resolved.id)])
                }
                return (existing, resolved.id, resolved.seq)
            }
            if task.0 != "running" || task.1 != attempt {
                throw BoardError(message: "the task attempt is no longer running")
            }
            let reportID = UUIDv7.generate()
            try db.run(
                "INSERT INTO reports(id, task_id, attempt, kind, body, at) VALUES (?,?,?,?,?,?)",
                [.text(reportID), .text(resolved.id), .integer(attempt), .text(kind.rawValue), .text(body), .text(AIBoardTime.utcStamp())]
            )
            if kind != .progress {
                let nextStatus = forReview ? "waiting_review" : kind.rawValue
                try db.run("UPDATE tasks SET status=? WHERE id=?", [.text(nextStatus), .text(resolved.id)])
            }
            return (reportID, resolved.id, resolved.seq)
        }
        AIBoardIPC.postBoardChanged()
        return ["id": outcome.reportID, "task_id": outcome.taskID, "seq": outcome.seq]
    }

    public func reports(streamID: String, after: Int = 0, limit: Int = 25, wait: Double = 0) throws -> (reports: [PipeReport], cursor: Int) {
        try DomainValidation.validatePage(after: after, limit: limit)
        try DomainValidation.validateWait(wait)
        let db = try connect(initialize: false)
        let deadline = Date().addingTimeInterval(wait)
        while true {
            let entries: [PipeReport] = try db.transaction(write: false) {
                guard try findStream(db, selector: streamID) != nil else {
                    throw BoardError(message: "unknown stream")
                }
                return try db.query(
                    """
                    SELECT r.rowid, r.id, r.task_id, t.seq, t.title, r.body, r.kind, r.attempt, r.at
                    FROM reports r JOIN tasks t ON t.id=r.task_id
                    WHERE t.stream_id=? AND r.rowid>? ORDER BY r.rowid LIMIT ?
                    """,
                    [.text(streamID), .integer(after), .integer(limit)]
                ) { row in
                    let rawAt = row.string(8)
                    return PipeReport(
                        id: row.string(1), cursor: row.int(0), taskId: row.string(2), taskSeq: row.int(3),
                        title: row.string(4), body: row.string(5), kind: row.string(6),
                        attempt: row.int(7), at: AIBoardTime.parseISO8601(rawAt) ?? Date(), atRaw: rawAt
                    )
                }
            }
            if !entries.isEmpty {
                return (entries, entries.last?.cursor ?? after)
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return ([], after) }
            Thread.sleep(forTimeInterval: min(0.25, remaining))
        }
    }

    public func retry(streamID: String, taskRef: String, attempt: Int) throws -> [String: Any] {
        let db = try connect(initialize: false)
        let info: (id: String, seq: Int) = try db.transaction(write: true) {
            guard let stream = try findStream(db, selector: streamID) else {
                throw BoardError(message: "unknown stream")
            }
            let resolved = try resolveTaskID(db, ref: taskRef, projectID: stream.projectID, streamID: stream.id)
            let changed = try db.run(
                "UPDATE tasks SET status='queued', queued_at=?, claimed_at=NULL, member_id=NULL WHERE id=? AND stream_id=? AND status='running' AND attempt=?",
                [.text(AIBoardTime.utcStamp()), .text(resolved.id), .text(stream.id), .integer(attempt)]
            )
            if changed == 0 {
                throw BoardError(message: "only the current running task attempt can be retried")
            }
            return (resolved.id, resolved.seq)
        }
        AIBoardIPC.postBoardChanged()
        return ["id": info.id, "seq": info.seq, "status": "queued"]
    }

    // MARK: - Agent Sessions & Bindings (Universal UUIDv7 Target Support)

    public func readBinding(_ db: SQLiteConnection, session: String) throws -> AgentBindingScope {
        let normalized = session.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let raw = try db.scalarText("SELECT scope FROM agent_bindings WHERE session=?", [.text(normalized)]),
              let data = raw.data(using: .utf8),
              let scope = try? JSONDecoder().decode(AgentBindingScope.self, from: data) else {
            throw BoardError(message: "unknown agent session; bind this session first")
        }
        if scope.detachedAt != nil {
            throw BoardError(message: "this agent session was detached; bind a new session")
        }
        if scope.database != db.identity.jsonArray {
            throw BoardError(message: "this binding belongs to a different board database")
        }
        return scope
    }

    public func bindAgent(
        target: String? = nil,
        streamSelector: String? = nil,
        projectSelector: String? = nil,
        role rawRole: String? = nil,
        checkout: URL? = nil,
        vendor rawVendor: String? = nil,
        sessionName rawSessionName: String? = nil,
        sessionID rawSessionID: String? = nil,
        journalPath: String? = nil,
        hopBinary: URL = AIBoardPaths.defaultHopBinary
    ) throws -> [String: Any] {
        let chosen = target ?? streamSelector ?? projectSelector
        guard let chosen, !chosen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BoardError(message: "provide a project or stream UUID (target)")
        }

        let db = try connect(initialize: true)
        let dbIdentity = db.identity.jsonArray
        let resolvedTarget: ResolvedTarget

        if let found = try resolveTarget(db, selector: chosen) {
            resolvedTarget = found
        } else if !UUIDv7.isUUID(chosen) {
            // Try matching an unregistered Hop project key/name for convenience.
            let hopCatalog = Self.projectsFromHop(hopBinary: hopBinary).projects
            let matches = hopCatalog.filter { $0.hopKey == chosen || $0.name.caseInsensitiveCompare(chosen) == .orderedSame }
            guard let match = matches.first, matches.count == 1 else {
                throw BoardError(message: "unknown target '\(chosen)'; pass a project or stream UUID")
            }
            let proj = try db.transaction(write: true) {
                try ensureProjectInTransaction(db, selector: match.hopKey, name: match.name, scope: match.scope)
            }
            resolvedTarget = .project(proj)
        } else {
            throw BoardError(message: "unknown target UUID '\(chosen)'")
        }

        let finalRole: String
        switch resolvedTarget {
        case .project:
            if let r = rawRole, r != "orchestrator" {
                throw BoardError(message: "only orchestrators can bind directly to a project; pass a stream ID for a worker")
            }
            finalRole = "orchestrator"
        case .stream:
            finalRole = rawRole ?? "worker"
            guard finalRole == "worker" || finalRole == "orchestrator" else {
                throw BoardError(message: "role must be 'worker' or 'orchestrator'")
            }
        }

        let vendor = try rawVendor.map { try DomainValidation.cleanLine($0, field: "vendor") } ?? "Agent"
        let sessionName = try rawSessionName.map { try DomainValidation.cleanLine($0, field: "session name") } ?? "Session"
        let handle = UUIDv7.generate()
        let externalID = try rawSessionID.map { try DomainValidation.cleanLine($0, field: "session id") } ?? handle
        let identity = SessionIdentity(vendor: vendor, sessionName: sessionName, sessionID: externalID)
        let now = AIBoardTime.utcStamp()

        switch resolvedTarget {
        case .project(let proj):
            let scope = AgentBindingScope(
                database: dbIdentity, projectID: proj.id, project: proj.hopKey, role: "orchestrator",
                streamID: nil, memberID: nil, author: identity.label,
                vendor: vendor, sessionName: sessionName, sessionID: externalID, attachedAt: now
            )
            let encoded = try JSONEncoder().encode(scope)
            try db.transaction(write: true) {
                try db.run("INSERT INTO agent_bindings(session, scope) VALUES (?,?)", [.text(handle), .text(String(decoding: encoded, as: UTF8.self))])
            }
            AIBoardIPC.postBoardChanged()
            return [
                "session": handle,
                "role": "orchestrator",
                "scope": "project",
                "project_id": proj.id,
                "project": proj.hopKey,
                "author": identity.label
            ]

        case .stream(let stream):
            if finalRole == "orchestrator" {
                let scope = AgentBindingScope(
                    database: dbIdentity, projectID: stream.projectID, project: stream.projectKey, role: "orchestrator",
                    streamID: stream.id, memberID: nil, author: identity.label,
                    vendor: vendor, sessionName: sessionName, sessionID: externalID, attachedAt: now
                )
                let encoded = try JSONEncoder().encode(scope)
                try db.transaction(write: true) {
                    try db.run("INSERT INTO agent_bindings(session, scope) VALUES (?,?)", [.text(handle), .text(String(decoding: encoded, as: UTF8.self))])
                }
                AIBoardIPC.postBoardChanged()
                return [
                    "session": handle,
                    "role": "orchestrator",
                    "scope": "stream",
                    "project_id": stream.projectID,
                    "project": stream.projectKey,
                    "stream_id": stream.id,
                    "stream": stream.name,
                    "author": identity.label
                ]
            }

            // Worker binding: verify project checkout via Hop (or explicit checkout path).
            let verified = try verifyCheckout(projectKey: stream.projectKey, checkout: checkout, hopBinary: hopBinary)
            let memberID: String = try db.transaction(write: true) {
                if let existing = try db.scalarText(
                    "SELECT id FROM members WHERE stream_id=? AND vendor=? AND session_id=? AND detached_at IS NULL",
                    [.text(stream.id), .text(vendor), .text(externalID)]
                ) {
                    try db.run("UPDATE members SET session_name=?, attached_at=? WHERE id=?", [.text(sessionName), .text(now), .text(existing)])
                    return existing
                }
                let id = UUIDv7.generate()
                try db.run(
                    "INSERT INTO members(id, stream_id, vendor, session_name, session_id, attached_at) VALUES (?,?,?,?,?,?)",
                    [.text(id), .text(stream.id), .text(vendor), .text(sessionName), .text(externalID), .text(now)]
                )
                return id
            }
            let scope = AgentBindingScope(
                database: dbIdentity, projectID: stream.projectID, project: stream.projectKey, role: "worker",
                streamID: stream.id, memberID: memberID,
                checkout: verified.checkout.path, checkoutID: verified.checkoutID, gitRoot: verified.gitRoot,
                author: identity.label, vendor: vendor, sessionName: sessionName, sessionID: externalID, attachedAt: now
            )
            let encoded = try JSONEncoder().encode(scope)
            try db.transaction(write: true) {
                try db.run("INSERT INTO agent_bindings(session, scope) VALUES (?,?)", [.text(handle), .text(String(decoding: encoded, as: UTF8.self))])
            }
            WorkerTelemetryService(paths: paths).attachJournalPath(
                db: db, memberID: memberID, sessionID: externalID, vendor: vendor, explicitJournal: journalPath
            )
            AIBoardIPC.postBoardChanged()
            return [
                "session": handle,
                "role": "worker",
                "member_id": memberID,
                "project_id": stream.projectID,
                "project": stream.projectKey,
                "stream_id": stream.id,
                "stream": stream.name,
                "checkout": verified.checkout.path,
                "agent": identity.label
            ]
        }
    }

    public func validateWorkerBinding(_ db: SQLiteConnection, scope: AgentBindingScope, currentDirectory: URL? = nil) throws -> String {
        guard let memberID = scope.memberID, let checkoutPath = scope.checkout else {
            throw BoardError(message: "this command requires a worker binding")
        }
        guard let streamID = try db.scalarText("SELECT stream_id FROM members WHERE id=? AND detached_at IS NULL", [.text(memberID)]),
              streamID == scope.streamID else {
            throw BoardError(message: "the worker session was detached; bind again")
        }
        let checkoutURL = URL(fileURLWithPath: checkoutPath).resolvingSymlinksInPath().standardizedFileURL
        let currentURL = (currentDirectory ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
            .resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: checkoutURL.path, isDirectory: &isDir), isDir.boolValue,
              Self.isRelative(currentURL, to: checkoutURL),
              let actualID = try? FileIdentity.of(path: checkoutURL.path).jsonArray,
              actualID == scope.checkoutID else {
            throw BoardError(message: "run this worker command from the bound checkout at \(checkoutPath)")
        }
        let currentGit = Self.gitPath(in: currentURL, option: "--show-toplevel")?.path
        if currentGit != scope.gitRoot {
            throw BoardError(message: "run this worker command from the bound checkout at \(checkoutPath)")
        }
        return memberID
    }

    public func resolveStreamForScope(_ db: SQLiteConnection, scope: AgentBindingScope, selector: String?) throws -> String {
        if let boundStream = scope.streamID {
            if let selector, !selector.isEmpty {
                guard let found = try findStream(db, selector: selector, projectID: scope.projectID), found.id == boundStream else {
                    throw BoardError(message: "that stream is outside this agent binding")
                }
            }
            return boundStream
        }
        guard let selector, !selector.isEmpty else {
            throw BoardError(message: "choose a stream in the bound project")
        }
        guard let found = try findStream(db, selector: selector, projectID: scope.projectID) else {
            throw BoardError(message: "that stream is outside this agent binding")
        }
        return found.id
    }

    public func taskPage(
        _ db: SQLiteConnection,
        projectID: String? = nil,
        streamID: String? = nil,
        unassignedOnly: Bool = false,
        after: Int = 0,
        limit: Int = 25,
        includeDrafts: Bool = true
    ) throws -> [String: Any] {
        try DomainValidation.validatePage(after: after, limit: limit)
        var clauses = ["t.rowid>?", "(? OR t.status!='draft')"]
        var params: [SQLValue] = [.integer(after), .integer(includeDrafts ? 1 : 0)]
        if let projectID {
            clauses.append("t.project_id=?")
            params.append(.text(projectID))
        }
        if let streamID {
            clauses.append("t.stream_id=?")
            params.append(.text(streamID))
        } else if unassignedOnly {
            clauses.append("t.stream_id IS NULL")
        }
        params.append(.integer(limit))
        let rows: [(cursor: Int, obj: [String: Any])] = try db.query(
            """
            SELECT t.rowid, t.id, t.seq, t.title, t.status, t.attempt, t.stream_id, s.name
            FROM tasks t LEFT JOIN streams s ON s.id=t.stream_id
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY t.rowid LIMIT ?
            """,
            params
        ) {
            let obj: [String: Any] = [
                "id": $0.string(1),
                "seq": $0.int(2),
                "title": $0.string(3),
                "status": $0.string(4),
                "attempt": $0.int(5),
                "stream_id": $0.text(6) ?? NSNull(),
                "stream": $0.text(7) ?? NSNull()
            ]
            return ($0.int(0), obj)
        }
        let cursor = rows.last?.cursor ?? after
        return ["tasks": rows.map(\.obj), "cursor": cursor]
    }

    public func taskDetail(_ db: SQLiteConnection, scope: AgentBindingScope, taskRef: String) throws -> [String: Any] {
        let resolved = try resolveTaskID(db, ref: taskRef, projectID: scope.projectID, streamID: scope.streamID)
        guard let row = try db.query(
            """
            SELECT t.id, t.seq, s.name, t.stream_id, t.title, t.body, t.status, t.attempt, t.created_at, t.created_by, t.member_id
            FROM tasks t LEFT JOIN streams s ON s.id=t.stream_id
            WHERE t.id=? AND t.project_id=? AND (? IS NULL OR t.stream_id=?) AND (NOT ? OR t.status!='draft')
            """,
            [
                .text(resolved.id), .text(scope.projectID),
                scope.streamID.map(SQLValue.text) ?? .null, scope.streamID.map(SQLValue.text) ?? .null,
                .integer(scope.isWorker ? 1 : 0)
            ],
            map: {
                ($0.string(0), $0.int(1), $0.text(2), $0.text(3), $0.string(4), $0.string(5), $0.string(6), $0.int(7), $0.text(8), $0.text(9), $0.text(10))
            }
        ).first else {
            throw BoardError(message: "that task is outside this agent binding")
        }
        var result: [String: Any] = [
            "id": row.0,
            "seq": row.1,
            "stream": row.2 ?? NSNull(),
            "stream_id": row.3 ?? NSNull(),
            "title": row.4,
            "body": row.5,
            "status": row.6,
            "attempt": row.7,
            "created_at": row.8 ?? NSNull(),
            "created_by": row.9 ?? NSNull()
        ]
        if let memberID = row.10,
           let label = try db.scalarText("SELECT vendor || ' (' || session_name || ') | ' || session_id FROM members WHERE id=?", [.text(memberID)]) {
            result["agent"] = label
        }
        return result
    }

    public func agentStatus(_ db: SQLiteConnection, scope: AgentBindingScope) throws -> Any {
        let snap = try readSnapshot(db, selection: BoardSelection(
            project: scope.project, pipe: nil, filter: .all, taskLimit: 50, expandedTask: nil, reportLimit: 20
        ))
        let telemetry = WorkerTelemetryService(paths: paths)
        if !scope.isWorker {
            let filtered = snap.pipes.filter { scope.streamID == nil || $0.id == scope.streamID }
            return try filtered.map { row -> [String: Any] in
                [
                    "id": row.id, "name": row.name, "drafts": row.drafts, "queued": row.queued,
                    "running": row.running, "waiting_review": row.waitingReview, "review": row.review,
                    "blocked": row.blocked, "done": row.done, "waiting": row.waiting,
                    "workers": try telemetry.streamWorkerSummaries(db: db, streamID: row.id).map { $0.toJSONObject() }
                ]
            }
        }
        let streamID = scope.streamID ?? ""
        let memberID = scope.memberID ?? ""
        let streamRow = snap.pipes.first { $0.id == streamID }
        let running = try db.query(
            "SELECT id, seq, attempt, title FROM tasks WHERE stream_id=? AND member_id=? AND status='running' LIMIT 1",
            [.text(streamID), .text(memberID)],
            map: { ($0.string(0), $0.int(1), $0.int(2), $0.string(3)) }
        ).first
        let live = telemetry.memberLiveFields(db: db, memberID: memberID)
        let runningObj: Any = running.map {
            ["id": $0.0, "seq": $0.1, "receipt": "\($0.0).\($0.2)", "title": $0.3] as [String: Any]
        } ?? NSNull()
        let out: [String: Any] = [
            "project_id": scope.projectID,
            "project": scope.project,
            "stream_id": streamID,
            "stream": streamRow?.name ?? "",
            "queued": streamRow?.queued ?? 0,
            "running": runningObj,
            "waiting_review": streamRow?.waitingReview ?? 0,
            "blocked": streamRow?.blocked ?? 0,
            "done": streamRow?.done ?? 0,
            "live_state": live.liveState.rawValue,
            "active_tool": (live.activeTool as Any?) ?? NSNull(),
            "last_activity_at": (live.lastActivityAt as Any?) ?? NSNull()
        ]
        return out
    }

    public func overviewJSON(project: String? = nil, selectedStream: String? = nil) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: paths.boardDB.path) else {
            return ["projects": [], "streams": [], "detail": NSNull()]
        }
        let db = try connect(initialize: false)
        let telemetry = WorkerTelemetryService(paths: paths)
        return try db.transaction(write: false) {
            let projRow = try project.flatMap { try findProject(db, selector: $0) }
            let projRows = try db.query("SELECT id, hop_key, name, scope FROM projects ORDER BY scope, name COLLATE NOCASE") {
                ["id": $0.string(0), "hop_key": $0.string(1), "name": $0.string(2), "scope": $0.string(3)] as [String: Any]
            }
            let streamWhere = projRow != nil ? "WHERE s.project_id=?" : ""
            let streamParams: [SQLValue] = projRow.map { [.text($0.id)] } ?? []
            var streams: [[String: Any]] = try db.query(
                """
                SELECT s.id, s.project_id, p.hop_key, s.name,
                       COUNT(CASE WHEN t.status='draft' THEN 1 END),
                       COUNT(CASE WHEN t.status='queued' THEN 1 END),
                       COUNT(CASE WHEN t.status='running' THEN 1 END),
                       COUNT(CASE WHEN t.status='waiting_review' THEN 1 END),
                       COUNT(CASE WHEN t.status='review' THEN 1 END),
                       COUNT(CASE WHEN t.status='blocked' THEN 1 END),
                       COUNT(CASE WHEN t.status='done' THEN 1 END)
                FROM streams s JOIN projects p ON p.id=s.project_id
                LEFT JOIN tasks t ON t.stream_id=s.id
                \(streamWhere)
                GROUP BY s.id ORDER BY p.hop_key, s.name COLLATE NOCASE
                """,
                streamParams
            ) {
                [
                    "id": $0.string(0), "project_id": $0.string(1), "project": $0.string(2), "name": $0.string(3),
                    "drafts": $0.int(4), "queued": $0.int(5), "running": $0.int(6),
                    "waiting_review": $0.int(7), "review": $0.int(8), "blocked": $0.int(9), "done": $0.int(10)
                ] as [String: Any]
            }
            for idx in streams.indices {
                let sid = streams[idx]["id"] as! String
                streams[idx]["workers"] = try telemetry.streamWorkerSummaries(db: db, streamID: sid).map { $0.toJSONObject() }
            }
            var detail: Any = NSNull()
            if let selectedStream, let st = try findStream(db, selector: selectedStream, projectID: projRow?.id) {
                let tasks: [[String: Any]] = try db.query(
                    "SELECT id, seq, stream_id, title, body, status, attempt, queued_at, claimed_at FROM tasks WHERE stream_id=? ORDER BY seq DESC",
                    [.text(st.id)]
                ) {
                    [
                        "id": $0.string(0), "seq": $0.int(1), "stream_id": $0.text(2) ?? NSNull(),
                        "title": $0.string(3), "body": $0.string(4), "status": $0.string(5),
                        "attempt": $0.int(6), "queued_at": $0.string(7), "claimed_at": $0.text(8) ?? NSNull()
                    ]
                }
                let reps: [[String: Any]] = try db.query(
                    """
                    SELECT r.id, r.task_id, t.seq, r.attempt, r.kind, r.body, r.at, t.title
                    FROM reports r JOIN tasks t ON t.id=r.task_id
                    WHERE t.stream_id=? ORDER BY r.rowid
                    """,
                    [.text(st.id)]
                ) {
                    [
                        "id": $0.string(0), "task_id": $0.string(1), "seq": $0.int(2),
                        "attempt": $0.int(3), "kind": $0.string(4), "body": $0.string(5),
                        "at": $0.string(6), "title": $0.string(7)
                    ]
                }
                detail = [
                    "id": st.id, "project_id": st.projectID, "name": st.name,
                    "tasks": tasks, "reports": reps,
                    "workers": try telemetry.streamWorkerSummaries(db: db, streamID: st.id).map { $0.toJSONObject() }
                ] as [String: Any]
            }
            return ["projects": projRows, "streams": streams, "detail": detail]
        }
    }

    // MARK: - Native Desktop Snapshot Reader

    public func readSnapshot(_ db: SQLiteConnection, selection: BoardSelection, now: Date = Date()) throws -> ProjectSnapshot {
        try db.transaction(write: false) {
            let projRow = try selection.project.flatMap { try findProject(db, selector: $0) }
            let streams = try projRow.map { try readStreams(db, project: $0, now: now) } ?? []
            let projectOrchs = try projRow.map { try readOrchestrators(db, projectID: $0.id, streamID: nil) } ?? []
            let activity = try readProjectActivities(db)
            let attention = try readAttentionItems(db)

            let detail: PipeDetail? = try selection.pipe.flatMap { id in
                guard let projRow, let stream = streams.first(where: { $0.id == id }) else { return nil }
                return try readStreamDetail(db, stream: stream, project: projRow, selection: selection, now: now)
            }
            let projectTasks: ProjectTaskDetail? = try (selection.project != nil && detail == nil)
                ? readProjectTaskDetail(db, projectKey: selection.project!, projectRow: projRow, selection: selection)
                : nil
            let projectMembers: [PipeMember] = try (projRow != nil && detail == nil)
                ? readMembers(db, projectID: projRow!.id, streamID: nil, now: now)
                : []

            return ProjectSnapshot(
                projectId: projRow?.id,
                pipes: streams,
                detail: detail,
                projectTasks: projectTasks,
                projectOrchestrators: projectOrchs,
                projectMembers: projectMembers,
                activity: activity,
                attention: attention
            )
        }
    }

    public func taskBody(_ db: SQLiteConnection, id: String) throws -> String {
        guard let body = try db.scalarText("SELECT body FROM tasks WHERE id=?", [.text(id)]) else {
            throw BoardError(message: "The selected task is no longer available.")
        }
        return body
    }

    public func latestReport(_ db: SQLiteConnection, id: String) throws -> String {
        guard let body = try db.scalarText("SELECT body FROM reports WHERE task_id=? ORDER BY rowid DESC LIMIT 1", [.text(id)]) else {
            throw BoardError(message: "This task has no reports yet.")
        }
        return body
    }

    private func readProjectActivities(_ db: SQLiteConnection) throws -> [String: ProjectActivity] {
        var streamCounts: [String: Int] = [:]
        for (pid, count) in try db.query("SELECT project_id, COUNT(*) FROM streams GROUP BY project_id", map: { ($0.string(0), $0.int(1)) }) {
            streamCounts[pid] = count
        }
        struct TaskAgg {
            var waitingReview = 0, blocked = 0, running = 0, queued = 0, drafts = 0, unassigned = 0, done = 0
        }
        var taskCounts: [String: TaskAgg] = [:]
        let tRows = try db.query(
            """
            SELECT project_id,
                   COUNT(CASE WHEN status='waiting_review' THEN 1 END),
                   COUNT(CASE WHEN status='blocked' THEN 1 END),
                   COUNT(CASE WHEN status='running' THEN 1 END),
                   COUNT(CASE WHEN status='queued' THEN 1 END),
                   COUNT(CASE WHEN status='draft' THEN 1 END),
                   COUNT(CASE WHEN stream_id IS NULL THEN 1 END),
                   COUNT(CASE WHEN status='done' THEN 1 END)
            FROM tasks GROUP BY project_id
            """
        ) {
            (
                $0.string(0),
                TaskAgg(
                    waitingReview: $0.int(1), blocked: $0.int(2), running: $0.int(3),
                    queued: $0.int(4), drafts: $0.int(5), unassigned: $0.int(6), done: $0.int(7)
                )
            )
        }
        for (pid, agg) in tRows { taskCounts[pid] = agg }

        let projects = try db.query("SELECT id, hop_key FROM projects", map: { ($0.string(0), $0.string(1)) })
        var result: [String: ProjectActivity] = [:]
        for (pid, hopKey) in projects {
            let t = taskCounts[pid] ?? TaskAgg()
            result[hopKey] = ProjectActivity(
                projectId: pid,
                pipes: streamCounts[pid] ?? 0,
                waitingReview: t.waitingReview, blocked: t.blocked, running: t.running,
                queued: t.queued, drafts: t.drafts, unassigned: t.unassigned, done: t.done
            )
        }
        return result
    }

    private func readAttentionItems(_ db: SQLiteConnection) throws -> [AttentionItem] {
        try db.query(
            """
            SELECT t.id, t.seq, p.hop_key, p.id, t.stream_id, COALESCE(s.name, 'Project Inbox'), t.title, t.status
            FROM tasks t
            JOIN projects p ON p.id=t.project_id
            LEFT JOIN streams s ON s.id=t.stream_id
            WHERE t.status IN ('blocked','waiting_review')
            ORDER BY CASE t.status WHEN 'blocked' THEN 0 ELSE 1 END, t.id DESC
            LIMIT 25
            """
        ) {
            AttentionItem(
                id: $0.string(0), seq: $0.int(1), project: $0.string(2), projectId: $0.string(3),
                pipeId: $0.text(4), pipeName: $0.string(5), title: $0.string(6), status: $0.string(7)
            )
        }
    }

    private func readStreams(_ db: SQLiteConnection, project: ProjectRow, now: Date) throws -> [ProjectPipe] {
        struct MemberAgg {
            var active = 0
            var waiting = 0
            var latestAttached: String?
            var latestWaiting: Date?
        }
        var byStream: [String: MemberAgg] = [:]
        let mRows = try db.query(
            """
            SELECT m.stream_id, m.attached_at, m.waiting_until
            FROM members m JOIN streams s ON s.id=m.stream_id
            WHERE s.project_id=? AND m.detached_at IS NULL
            """,
            [.text(project.id)]
        ) { ($0.string(0), $0.text(1), $0.text(2)) }
        for (sid, attached, waitingUntil) in mRows {
            var agg = byStream[sid] ?? MemberAgg()
            agg.active += 1
            if let attached, agg.latestAttached.map({ attached > $0 }) ?? true { agg.latestAttached = attached }
            if let expiry = AIBoardTime.parseISO8601(waitingUntil), expiry > now {
                agg.waiting += 1
                if agg.latestWaiting.map({ expiry > $0 }) ?? true { agg.latestWaiting = expiry }
            }
            byStream[sid] = agg
        }
        return try db.query(
            """
            SELECT s.id, s.name,
                   COUNT(CASE WHEN t.status='draft' THEN 1 END),
                   COUNT(CASE WHEN t.status='queued' THEN 1 END),
                   COUNT(CASE WHEN t.status='running' THEN 1 END),
                   COUNT(CASE WHEN t.status='waiting_review' THEN 1 END),
                   COUNT(CASE WHEN t.status='review' THEN 1 END),
                   COUNT(CASE WHEN t.status='blocked' THEN 1 END),
                   COUNT(CASE WHEN t.status='done' THEN 1 END)
            FROM streams s LEFT JOIN tasks t ON t.stream_id=s.id
            WHERE s.project_id=? GROUP BY s.id ORDER BY s.name COLLATE NOCASE
            """,
            [.text(project.id)]
        ) { row in
            let id = row.string(0)
            let agg = byStream[id]
            return ProjectPipe(
                id: id, name: row.string(1), project: project.hopKey, projectId: project.id,
                drafts: row.int(2), queued: row.int(3), running: row.int(4),
                waitingReview: row.int(5), review: row.int(6), blocked: row.int(7), done: row.int(8),
                attachedAt: agg?.latestAttached, waiting: agg?.latestWaiting != nil,
                activeAgents: agg?.active ?? 0, waitingAgents: agg?.waiting ?? 0
            )
        }
    }

    private func readTaskContent(_ db: SQLiteConnection, taskID: String, reportLimit: Int) throws -> TaskContent {
        let body = try taskBody(db, id: taskID)
        let reps = try db.query(
            """
            SELECT r.rowid, r.id, r.task_id, t.seq, r.body, r.kind, r.attempt, r.at
            FROM reports r JOIN tasks t ON t.id=r.task_id
            WHERE r.task_id=? ORDER BY r.rowid DESC LIMIT ?
            """,
            [.text(taskID), .integer(reportLimit + 1)]
        ) { row -> PipeReport in
            let rawAt = row.string(7)
            return PipeReport(
                id: row.string(1), cursor: row.int(0), taskId: row.string(2), taskSeq: row.int(3),
                body: row.string(4), kind: row.string(5), attempt: row.int(6),
                at: AIBoardTime.parseISO8601(rawAt) ?? Date(), atRaw: rawAt
            )
        }
        return TaskContent(
            id: taskID, body: body,
            reports: Array(reps.prefix(reportLimit).reversed()),
            hasEarlierReports: reps.count > reportLimit
        )
    }

    private func readProjectTaskDetail(
        _ db: SQLiteConnection,
        projectKey: String,
        projectRow: ProjectRow?,
        selection: BoardSelection
    ) throws -> ProjectTaskDetail {
        guard let projectRow else {
            return ProjectTaskDetail(
                project: projectKey, projectId: nil, filter: selection.filter, search: selection.search,
                tasks: [], hasMoreTasks: false, unassignedCount: 0, reviewCount: 0, queuedCount: 0,
                activeCount: 0, draftsCount: 0, doneCount: 0, totalCount: 0, expanded: nil
            )
        }
        let counts = try db.query(
            """
            SELECT COUNT(CASE WHEN stream_id IS NULL THEN 1 END),
                   COUNT(CASE WHEN status IN ('waiting_review','review') THEN 1 END),
                   COUNT(CASE WHEN status='queued' THEN 1 END),
                   COUNT(CASE WHEN status IN ('running','blocked') THEN 1 END),
                   COUNT(CASE WHEN status='draft' THEN 1 END),
                   COUNT(CASE WHEN status='done' THEN 1 END),
                   COUNT(*)
            FROM tasks WHERE project_id=?
            """,
            [.text(projectRow.id)],
            map: { ($0.int(0), $0.int(1), $0.int(2), $0.int(3), $0.int(4), $0.int(5), $0.int(6)) }
        ).first ?? (0, 0, 0, 0, 0, 0, 0)

        let label = "m.vendor || ' (' || m.session_name || ') | ' || m.session_id"
        var clauses = ["t.project_id=?"]
        var params: [SQLValue] = [.text(projectRow.id)]
        if let filterSQL = selection.filter.sqlClause { clauses.append(filterSQL) }
        let trimmedSearch = selection.search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSearch.isEmpty {
            let escaped = trimmedSearch
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let pattern = "%\(escaped)%"
            let num = trimmedSearch.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            clauses.append("(t.title LIKE ? ESCAPE '\\' OR t.body LIKE ? ESCAPE '\\' OR COALESCE(s.name, '') LIKE ? ESCAPE '\\' OR CAST(t.seq AS TEXT) = ? OR t.id = ?)")
            params += [.text(pattern), .text(pattern), .text(pattern), .text(num), .text(trimmedSearch.lowercased())]
        }
        params.append(.integer(selection.taskLimit + 1))

        let order = """
            CASE WHEN t.stream_id IS NULL THEN 0 ELSE 1 END,
            CASE t.status
                WHEN 'blocked' THEN 0 WHEN 'waiting_review' THEN 1 WHEN 'review' THEN 2
                WHEN 'running' THEN 3 WHEN 'queued' THEN 4 WHEN 'draft' THEN 5 ELSE 6
            END, t.seq DESC
            """
        let tasks = try db.query(
            """
            SELECT t.id, t.seq, t.title, t.status, t.attempt, t.created_at, t.created_by, t.member_id,
                   \(label),
                   (SELECT COUNT(*) FROM reports r WHERE r.task_id=t.id),
                   t.stream_id, s.name
            FROM tasks t LEFT JOIN streams s ON s.id=t.stream_id LEFT JOIN members m ON m.id=t.member_id
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY \(order) LIMIT ?
            """,
            params
        ) { row in
            PipeTask(
                id: row.string(0), seq: row.int(1), title: row.string(2), status: row.string(3),
                attempt: row.int(4), createdAt: AIBoardTime.parseISO8601(row.text(5)), createdBy: row.text(6),
                agentId: row.text(7), agent: row.text(8), reportCount: row.int(9),
                pipeId: row.text(10), pipeName: row.text(11), project: projectRow.hopKey, projectId: projectRow.id
            )
        }
        let visible = Array(tasks.prefix(selection.taskLimit))
        let expanded: TaskContent? = try visible.first { $0.id == selection.expandedTask }.map { task in
            try readTaskContent(db, taskID: task.id, reportLimit: selection.reportLimit)
        }
        return ProjectTaskDetail(
            project: projectRow.hopKey, projectId: projectRow.id, filter: selection.filter, search: selection.search,
            tasks: visible, hasMoreTasks: tasks.count > visible.count,
            unassignedCount: counts.0, reviewCount: counts.1, queuedCount: counts.2,
            activeCount: counts.3, draftsCount: counts.4, doneCount: counts.5,
            totalCount: counts.6, expanded: expanded
        )
    }

    private func readStreamDetail(
        _ db: SQLiteConnection,
        stream: ProjectPipe,
        project: ProjectRow,
        selection: BoardSelection,
        now: Date
    ) throws -> PipeDetail {
        let label = "m.vendor || ' (' || m.session_name || ') | ' || m.session_id"
        var clauses = ["t.stream_id=?"]
        var params: [SQLValue] = [.text(stream.id)]
        if let filterSQL = selection.filter.sqlClause { clauses.append(filterSQL) }
        let trimmedSearch = selection.search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSearch.isEmpty {
            let escaped = trimmedSearch
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let pattern = "%\(escaped)%"
            let num = trimmedSearch.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            clauses.append("(t.title LIKE ? ESCAPE '\\' OR t.body LIKE ? ESCAPE '\\' OR CAST(t.seq AS TEXT) = ? OR t.id = ?)")
            params += [.text(pattern), .text(pattern), .text(num), .text(trimmedSearch.lowercased())]
        }
        params.append(.integer(selection.taskLimit + 1))

        let order = """
            CASE t.status
                WHEN 'blocked' THEN 0 WHEN 'waiting_review' THEN 1 WHEN 'review' THEN 2
                WHEN 'running' THEN 3 WHEN 'queued' THEN 4 WHEN 'draft' THEN 5 ELSE 6
            END, t.seq DESC
            """
        let tasks = try db.query(
            """
            SELECT t.id, t.seq, t.title, t.status, t.attempt, t.created_at, t.created_by, t.member_id,
                   \(label),
                   (SELECT COUNT(*) FROM reports r WHERE r.task_id=t.id)
            FROM tasks t LEFT JOIN members m ON m.id=t.member_id
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY \(order) LIMIT ?
            """,
            params
        ) { row in
            PipeTask(
                id: row.string(0), seq: row.int(1), title: row.string(2), status: row.string(3),
                attempt: row.int(4), createdAt: AIBoardTime.parseISO8601(row.text(5)), createdBy: row.text(6),
                agentId: row.text(7), agent: row.text(8), reportCount: row.int(9),
                pipeId: stream.id, pipeName: stream.name, project: project.hopKey, projectId: project.id
            )
        }
        let visible = Array(tasks.prefix(selection.taskLimit))
        let members = try readMembers(db, projectID: project.id, streamID: stream.id, now: now)
        let orchs = try readOrchestrators(db, projectID: project.id, streamID: stream.id)
        let expanded: TaskContent? = try visible.first { $0.id == selection.expandedTask }.map { task in
            try readTaskContent(db, taskID: task.id, reportLimit: selection.reportLimit)
        }
        return PipeDetail(
            id: stream.id, filter: selection.filter, search: selection.search,
            tasks: visible, hasMoreTasks: tasks.count > visible.count,
            orchestrators: orchs, members: members, expanded: expanded
        )
    }

    private func readMembers(_ db: SQLiteConnection, projectID: String, streamID: String?, now: Date) throws -> [PipeMember] {
        let label = "m.vendor || ' (' || m.session_name || ') | ' || m.session_id"
        var memberTasks: [String: [MemberTask]] = [:]
        var memberThoughts: [String: [WorkerThought]] = [:]

        let assignedWhere = streamID != nil ? "t.stream_id=?" : "t.project_id=?"
        let assignedParam: SQLValue = .text(streamID ?? projectID)
        let assigned = try db.query(
            """
            SELECT t.member_id, t.id, t.seq, t.title, t.status
            FROM tasks t
            WHERE \(assignedWhere) AND t.member_id IS NOT NULL AND t.status != 'done'
            ORDER BY CASE t.status WHEN 'running' THEN 0 WHEN 'blocked' THEN 1 WHEN 'waiting_review' THEN 2 WHEN 'review' THEN 3 ELSE 4 END, t.seq DESC
            """,
            [assignedParam]
        ) { ($0.string(0), MemberTask(id: $0.string(1), seq: $0.int(2), title: $0.string(3), status: $0.string(4))) }
        for (mID, task) in assigned { memberTasks[mID, default: []].append(task) }

        let thoughtWhere = streamID != nil ? "m.stream_id=? AND m.detached_at IS NULL" : "s.project_id=? AND m.detached_at IS NULL"
        let thoughtParam: SQLValue = .text(streamID ?? projectID)
        let tRows = try db.query(
            """
            SELECT w.member_id, w.id, w.task_id, w.kind, w.summary, w.created_at
            FROM worker_thoughts w
            JOIN members m ON m.id=w.member_id
            JOIN streams s ON s.id=m.stream_id
            WHERE \(thoughtWhere)
            ORDER BY w.id DESC LIMIT 200
            """,
            [thoughtParam]
        ) { row -> (String, WorkerThought) in
            let rawAt = row.string(5)
            return (
                row.string(0),
                WorkerThought(
                    id: row.int(1), taskId: row.text(2), kind: row.string(3),
                    summary: row.string(4), createdAt: AIBoardTime.parseISO8601(rawAt), createdAtRaw: rawAt
                )
            )
        }
        for (mID, thought) in tRows where (memberThoughts[mID]?.count ?? 0) < 25 {
            memberThoughts[mID, default: []].append(thought)
        }

        let memberWhere = streamID != nil ? "m.stream_id=? AND m.detached_at IS NULL" : "s.project_id=? AND m.detached_at IS NULL"
        let memberParam: SQLValue = .text(streamID ?? projectID)
        return try db.query(
            """
            SELECT m.id, \(label), m.vendor, m.session_name, m.session_id, m.waiting_until,
                   (SELECT t.id FROM tasks t WHERE t.member_id=m.id AND t.status='running' LIMIT 1),
                   (SELECT t.seq FROM tasks t WHERE t.member_id=m.id AND t.status='running' LIMIT 1),
                   (SELECT t.title FROM tasks t WHERE t.member_id=m.id AND t.status='running' LIMIT 1),
                   m.live_state, m.active_tool, m.last_activity_at, m.stream_id, s.name
            FROM members m JOIN streams s ON s.id=m.stream_id
            WHERE \(memberWhere)
            ORDER BY s.name COLLATE NOCASE, m.attached_at, m.id
            """,
            [memberParam]
        ) { row in
            let memberID = row.string(0)
            let waiting = AIBoardTime.parseISO8601(row.text(5)).map { $0 > now } ?? false
            let taskID = row.text(6)
            return PipeMember(
                id: memberID, label: row.string(1), vendor: row.string(2),
                sessionName: row.string(3), sessionId: row.string(4),
                pipeId: row.text(12), pipeName: row.text(13),
                busy: taskID != nil, waiting: waiting,
                currentTaskId: taskID, currentTaskSeq: row.optionalInt(7), currentTaskTitle: row.text(8),
                tasks: memberTasks[memberID] ?? [],
                liveState: WorkerLiveState(raw: row.text(9)),
                activeTool: row.text(10),
                lastActivityAt: AIBoardTime.parseISO8601(row.text(11)),
                thoughts: memberThoughts[memberID] ?? []
            )
        }
    }

    private func readOrchestrators(_ db: SQLiteConnection, projectID: String, streamID: String?) throws -> [PipeOrchestrator] {
        var authored: [String: Int] = [:]
        let authoredWhere = streamID != nil ? "stream_id=? AND created_by IS NOT NULL" : "project_id=? AND created_by IS NOT NULL"
        let authoredParam: SQLValue = .text(streamID ?? projectID)
        let aRows = try db.query("SELECT created_by, COUNT(*) FROM tasks WHERE \(authoredWhere) GROUP BY created_by", [authoredParam]) {
            ($0.string(0), $0.int(1))
        }
        authored = Dictionary(uniqueKeysWithValues: aRows)

        let streamNames = Dictionary(
            uniqueKeysWithValues: try db.query("SELECT id, name FROM streams WHERE project_id=?", [.text(projectID)]) { ($0.string(0), $0.string(1)) }
        )
        let rows = try db.query("SELECT session, scope FROM agent_bindings ORDER BY rowid DESC") { ($0.string(0), $0.string(1)) }
        var results: [PipeOrchestrator] = []
        for (session, raw) in rows {
            guard let data = raw.data(using: .utf8),
                  let scope = try? JSONDecoder().decode(AgentBindingScope.self, from: data),
                  !scope.isWorker, scope.detachedAt == nil, scope.projectID == projectID else { continue }
            if let streamID, let boundStream = scope.streamID, boundStream != streamID { continue }
            let author = scope.author ?? "Orchestrator | \(session)"
            results.append(PipeOrchestrator(
                id: session,
                vendor: scope.vendor ?? "Orchestrator",
                sessionName: scope.sessionName ?? session,
                sessionId: scope.sessionID ?? session,
                scopePipeId: scope.streamID,
                scopePipeName: scope.streamID.flatMap { streamNames[$0] },
                author: author,
                authoredTasks: authored[author] ?? 0
            ))
        }
        return results
    }

    // MARK: - Checkout Verification Helpers

    private func verifyCheckout(projectKey: String, checkout: URL?, hopBinary: URL) throws -> (checkout: URL, checkoutID: [Int], gitRoot: String?) {
        let hopProjects = Self.projectsFromHop(hopBinary: hopBinary).projects
        let projectPath = hopProjects.first(where: { $0.hopKey == projectKey })?.path
        guard let projectPath, !projectPath.isEmpty else {
            throw BoardError(message: "the worker project checkout is unavailable in Hop")
        }
        let expectedURL = URL(fileURLWithPath: projectPath).resolvingSymlinksInPath().standardizedFileURL
        let candidateURL = (checkout ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidateURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw BoardError(message: "worker checkout directory does not exist: \(candidateURL.path)")
        }
        let expectedGit = Self.gitPath(in: expectedURL, option: "--git-common-dir")
        let candidateGit = Self.gitPath(in: candidateURL, option: "--git-common-dir")
        let matchesPath = Self.isRelative(candidateURL, to: expectedURL)
        let matchesWorktree = expectedGit != nil && candidateGit == expectedGit
        guard matchesPath || matchesWorktree else {
            throw BoardError(message: "run worker bind from the Hop project checkout at \(expectedURL.path)")
        }
        let boundRoot = matchesPath ? expectedURL : (Self.gitPath(in: candidateURL, option: "--show-toplevel") ?? candidateURL)
        let identity = try FileIdentity.of(path: boundRoot.path).jsonArray
        let gitTop = Self.gitPath(in: boundRoot, option: "--show-toplevel")?.path
        return (boundRoot, identity, gitTop)
    }

    public static func isRelative(_ child: URL, to parent: URL) -> Bool {
        let c = child.standardizedFileURL.pathComponents
        let p = parent.standardizedFileURL.pathComponents
        guard c.count >= p.count else { return false }
        return Array(c.prefix(p.count)) == p
    }

    public static func gitPath(in dir: URL, option: String) -> URL? {
        guard let out = try? SubprocessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", dir.path, "rev-parse", option],
            captureStderr: false,
            timeoutSeconds: 3
        ), out.status == 0 else { return nil }
        let raw = String(decoding: out.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let url = raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : dir.appending(path: raw)
        return url.resolvingSymlinksInPath().standardizedFileURL
    }

    // MARK: - Probing, Discovery, CLI Linking & Legacy Tactical Import

    public static func probeDatabase(at path: String) -> DatabaseProbe? {
        guard let conn = try? SQLiteConnection.openQueryOnly(path: path, applicationID: applicationID, busyTimeoutMs: 500) else {
            return nil
        }
        let streams = (try? conn.scalarInt("SELECT COUNT(*) FROM streams")) ?? 0
        let tasks = (try? conn.scalarInt("SELECT COUNT(*) FROM tasks")) ?? 0
        let attention = (try? conn.scalarInt("SELECT COUNT(*) FROM tasks WHERE status IN ('blocked','waiting_review')")) ?? 0
        return DatabaseProbe(streams: streams, tasks: tasks, attention: attention)
    }

    public static func discoverDatabases(
        paths: AIBoardPaths = AIBoardPaths(),
        projects: [Project],
        currentDB: String,
        savedCustom: [String]
    ) -> [DiscoveredDatabase] {
        var candidates: [(path: String, label: String, source: String)] = []
        var seen = Set<String>()

        func add(_ rawPath: String, label: String, source: String, requireExists: Bool) {
            let norm = AIBoardPaths.standardize(rawPath).path
            guard !seen.contains(norm) else { return }
            let exists = FileManager.default.fileExists(atPath: norm)
            if requireExists && !exists { return }
            if exists && probeDatabase(at: norm) == nil && norm != AIBoardPaths.standardize(currentDB).path {
                return
            }
            seen.insert(norm)
            candidates.append((norm, label, source))
        }

        add(paths.boardDB.path, label: paths.boardDB.lastPathComponent, source: "AI Board", requireExists: false)
        let curNorm = AIBoardPaths.standardize(currentDB).path
        add(curNorm, label: URL(fileURLWithPath: curNorm).lastPathComponent, source: "Active", requireExists: false)

        for custom in savedCustom {
            let norm = AIBoardPaths.standardize(custom).path
            add(norm, label: URL(fileURLWithPath: norm).lastPathComponent, source: "Custom", requireExists: true)
        }
        for project in projects where project.available {
            guard let projPath = project.path else { continue }
            for rel in [".ai-board/board.db", "board.db"] {
                let candidate = URL(fileURLWithPath: projPath).appending(path: rel).path
                add(candidate, label: "\(project.name)/\(rel)", source: "Project", requireExists: true)
            }
        }

        return candidates.map { item in
            let exists = FileManager.default.fileExists(atPath: item.path)
            let probe = exists ? probeDatabase(at: item.path) : nil
            return DiscoveredDatabase(
                path: item.path, label: item.label, source: item.source, exists: exists,
                pipes: probe?.streams ?? 0, tasks: probe?.tasks ?? 0, attention: probe?.attention ?? 0
            )
        }
    }

    public static func discoverCLI() -> CLIInstallation {
        let bundled = AIBoardPaths.bundledCLIExecutable()?.path
        let link = AIBoardPaths.standardCLILinkURL
        let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        return CLIInstallation(
            bundledPath: bundled,
            linkPath: link.path,
            linkTarget: target,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "AIBoardReleaseVersion") as? String ?? AIBoardMetadata.version
        )
    }

    public static func linkBundledCLI(to destination: URL = AIBoardPaths.standardCLILinkURL) throws -> String {
        guard let bundled = AIBoardPaths.bundledCLIExecutable() else {
            throw BoardError(message: "Open the installed AI Board.app to link the bundled ai-board CLI.")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) || (try? fm.destinationOfSymbolicLink(atPath: destination.path)) != nil {
            try fm.removeItem(at: destination)
        }
        try fm.createSymbolicLink(at: destination, withDestinationURL: bundled)
        return destination.path
    }

    /// Safely copies a legacy tactical `board.db` (`AIBD`) into `~/.ai-board/tactical.db` via SQLite Online Backup API.
    public func importLegacyDatabases(
        from legacyDir: URL = AIBoardPaths.legacyToolbeltHome,
        overwrite: Bool = false
    ) throws -> [String: Any] {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.home, withIntermediateDirectories: true)
        _ = chmod(paths.home.path, 0o700)

        var imported: [String] = []
        var skipped: [String] = []

        let legacyTactical = legacyDir.appending(path: "board.db")
        if fm.fileExists(atPath: legacyTactical.path),
           (try? SQLiteConnection.openQueryOnly(path: legacyTactical.path, applicationID: TacticalStore.applicationID, busyTimeoutMs: 500)) != nil {
            if fm.fileExists(atPath: paths.tacticalDB.path) && !overwrite {
                skipped.append("tactical.db")
            } else {
                try SQLiteConnection.safeBackup(from: legacyTactical.path, to: paths.tacticalDB.path)
                imported.append("tactical.db")
            }
        }
        if !imported.isEmpty { AIBoardIPC.postBoardChanged() }
        return [
            "source": legacyDir.path,
            "destination": paths.home.path,
            "imported": imported,
            "skipped": skipped
        ]
    }
}
