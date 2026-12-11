import Darwin
import Foundation
import SQLite3

/// Unified SQLite WAL repository for pipes, tasks, reports, named sessions, agent bindings,
/// Hop project discovery, and native desktop snapshots.
public final class PipeStore: @unchecked Sendable {
    public static let applicationID = 0x4149_5045 // AIPE

    public static let memberTelemetryColumns: [(String, String)] = [
        ("journal_path", "TEXT"),
        ("live_state", "TEXT"),
        ("active_tool", "TEXT"),
        ("last_activity_at", "TEXT"),
        ("last_journal_offset", "INTEGER DEFAULT 0")
    ]

    public static let telemetrySchema: [String] = [
        """
        CREATE TABLE IF NOT EXISTS worker_thoughts (
            id INTEGER PRIMARY KEY,
            member_id TEXT NOT NULL REFERENCES pipe_members(id) ON DELETE CASCADE,
            task_id INTEGER REFERENCES pipe_tasks(id) ON DELETE SET NULL,
            kind TEXT NOT NULL CHECK(kind IN ('thinking', 'tool_start', 'tool_done', 'assistant_note')),
            summary TEXT NOT NULL,
            created_at TEXT NOT NULL,
            source_hash TEXT NOT NULL,
            UNIQUE(member_id, source_hash)
        )
        """,
        "CREATE INDEX IF NOT EXISTS worker_thoughts_member_idx ON worker_thoughts(member_id, id DESC)",
        "CREATE INDEX IF NOT EXISTS pipe_members_active_session_idx ON pipe_members(session_id) WHERE detached_at IS NULL"
    ]

    public static let memberSchema: [String] = [
        """
        CREATE TABLE IF NOT EXISTS pipe_members (
            id TEXT PRIMARY KEY NOT NULL, pipe_id TEXT NOT NULL REFERENCES pipes(id),
            vendor TEXT NOT NULL COLLATE NOCASE, session_name TEXT NOT NULL, session_id TEXT NOT NULL,
            attached_at TEXT NOT NULL, detached_at TEXT, wait_id TEXT, waiting_until TEXT,
            journal_path TEXT, live_state TEXT, active_tool TEXT, last_activity_at TEXT,
            last_journal_offset INTEGER DEFAULT 0
        )
        """,
        """
        CREATE UNIQUE INDEX IF NOT EXISTS active_pipe_session
           ON pipe_members(pipe_id, vendor, session_id) WHERE detached_at IS NULL
        """,
        """
        CREATE TRIGGER IF NOT EXISTS named_pipe_requires_member
           BEFORE UPDATE OF attached_at ON pipes
           WHEN NEW.attached_at IS NOT NULL AND EXISTS (SELECT 1 FROM pipe_members WHERE pipe_id=NEW.id)
           BEGIN SELECT RAISE(ABORT, 'this pipe uses named agent sessions'); END
        """
    ] + telemetrySchema

    public static func taskSchema(table: String) -> String {
        """
        CREATE TABLE \(table) (
            id INTEGER PRIMARY KEY, project TEXT, pipe_id TEXT REFERENCES pipes(id),
            title TEXT NOT NULL, body TEXT NOT NULL,
            status TEXT NOT NULL CHECK(status IN ('draft','queued','running','waiting_review','review','blocked','done')),
            attempt INTEGER NOT NULL DEFAULT 0, queued_at TEXT NOT NULL, claimed_at TEXT,
            created_at TEXT, created_by TEXT, member_id TEXT REFERENCES pipe_members(id)
        )
        """
    }

    public static let taskObjects: [String] = [
        "CREATE INDEX pipe_tasks_inbox ON pipe_tasks(pipe_id, status, queued_at, id)",
        "CREATE INDEX pipe_tasks_project_idx ON pipe_tasks(project, pipe_id, status, id)",
        """
        CREATE UNIQUE INDEX one_legacy_running_task ON pipe_tasks(pipe_id)
           WHERE status='running' AND member_id IS NULL AND pipe_id IS NOT NULL
        """,
        """
        CREATE UNIQUE INDEX one_member_running_task ON pipe_tasks(member_id)
           WHERE status='running' AND member_id IS NOT NULL
        """,
        """
        CREATE TRIGGER record_task_creation AFTER INSERT ON pipe_tasks
           WHEN NEW.created_at IS NULL
           BEGIN UPDATE pipe_tasks SET created_at=NEW.queued_at WHERE id=NEW.id; END
        """,
        """
        CREATE TRIGGER clear_ready_task_member AFTER UPDATE OF status ON pipe_tasks
           WHEN NEW.status IN ('draft','queued') AND NEW.member_id IS NOT NULL
           BEGIN UPDATE pipe_tasks SET member_id=NULL WHERE id=NEW.id; END
        """
    ]

    public static let fullSchema: [String] = [
        """
        CREATE TABLE pipes (
            id TEXT PRIMARY KEY NOT NULL, project TEXT NOT NULL, name TEXT NOT NULL COLLATE NOCASE,
            worker TEXT NOT NULL UNIQUE, attached_at TEXT, wait_id TEXT, waiting_until TEXT,
            UNIQUE(project, name)
        )
        """,
        taskSchema(table: "pipe_tasks")
    ] + taskObjects + [
        """
        CREATE TABLE pipe_reports (
            id INTEGER PRIMARY KEY, task_id INTEGER NOT NULL REFERENCES pipe_tasks(id),
            attempt INTEGER NOT NULL, kind TEXT NOT NULL CHECK(kind IN ('progress','blocked','done')),
            body TEXT NOT NULL, at TEXT NOT NULL, UNIQUE(task_id, attempt, kind, body)
        )
        """
    ] + memberSchema

    public let paths: AIBoardPaths

    public init(paths: AIBoardPaths = AIBoardPaths()) {
        self.paths = paths
    }

    public func connect(initialize: Bool = true) throws -> SQLiteConnection {
        try SQLiteConnection.openReadWrite(
            path: paths.tasksDB.path,
            privateDirectory: paths.home,
            applicationID: Self.applicationID,
            schema: Self.fullSchema,
            initialize: initialize
        )
    }

    public static func generateKey(prefix: String) -> String {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return "\(prefix)-\(hex)"
    }

    // MARK: - Schema Introspection & Migrations

    public static func supportsMembers(_ db: SQLiteConnection) throws -> Bool {
        guard let sql = try db.scalarText("SELECT sql FROM sqlite_master WHERE type='table' AND name='pipe_tasks'") else {
            return false
        }
        return sql.contains("'draft'") && sql.contains("created_at") && sql.contains("member_id") && sql.contains("'waiting_review'")
    }

    public static func supportsProjectTasks(_ db: SQLiteConnection) throws -> Bool {
        guard let sql = try db.scalarText("SELECT sql FROM sqlite_master WHERE type='table' AND name='pipe_tasks'") else {
            return false
        }
        let cols = try db.tableColumns("pipe_tasks")
        return cols.contains("project") && !sql.contains("pipe_id TEXT NOT NULL")
    }

    public static func hasTelemetrySchema(_ db: SQLiteConnection) throws -> Bool {
        guard try db.tableExists("worker_thoughts") else { return false }
        let cols = try db.tableColumns("pipe_members")
        return memberTelemetryColumns.allSatisfy { cols.contains($0.0) }
    }

    public static func ensureTelemetrySchema(_ db: SQLiteConnection) throws {
        if try hasTelemetrySchema(db) { return }
        try db.transaction(write: true) {
            guard try db.tableExists("pipe_members") else { return }
            let existing = try db.tableColumns("pipe_members")
            for (column, definition) in memberTelemetryColumns where !existing.contains(column) {
                try db.execute("ALTER TABLE pipe_members ADD COLUMN \(column) \(definition)")
            }
            for stmt in telemetrySchema {
                try db.execute(stmt)
            }
        }
    }

    @discardableResult
    public static func taskWrite<T>(_ db: SQLiteConnection, _ body: () throws -> T) throws -> T {
        if try supportsMembers(db) && supportsProjectTasks(db) {
            return try db.transaction(write: true, body)
        }
        try db.execute("PRAGMA foreign_keys=OFF")
        defer { try? db.execute("PRAGMA foreign_keys=ON") }
        return try db.transaction(write: true) {
            if !(try supportsMembers(db) && supportsProjectTasks(db)) {
                let objects = try db.query(
                    """
                    SELECT name, sql FROM sqlite_master WHERE tbl_name='pipe_tasks'
                    AND type IN ('index','trigger') AND sql IS NOT NULL ORDER BY type, name
                    """
                ) { ($0.string(0), $0.string(1)) }
                for stmt in memberSchema {
                    try db.execute(stmt)
                }
                let existing = try db.tableColumns("pipe_tasks")
                var insertCols = ["id", "project", "pipe_id", "title", "body", "status", "attempt", "queued_at", "claimed_at"]
                let projectExpr = existing.contains("project")
                    ? "COALESCE(pipe_tasks.project, (SELECT p.project FROM pipes p WHERE p.id=pipe_tasks.pipe_id))"
                    : "(SELECT p.project FROM pipes p WHERE p.id=pipe_tasks.pipe_id)"
                var selectCols = ["id", projectExpr, "pipe_id", "title", "body", "status", "attempt", "queued_at", "claimed_at"]
                for col in ["created_at", "created_by", "member_id"] where existing.contains(col) {
                    insertCols.append(col)
                    selectCols.append(col)
                }
                try db.execute(taskSchema(table: "pipe_tasks_next"))
                try db.execute(
                    "INSERT INTO pipe_tasks_next (\(insertCols.joined(separator: ", "))) SELECT \(selectCols.joined(separator: ", ")) FROM pipe_tasks"
                )
                try db.execute("DROP TABLE pipe_tasks")
                try db.execute("ALTER TABLE pipe_tasks_next RENAME TO pipe_tasks")
                for stmt in taskObjects {
                    try db.execute(stmt)
                }
                let builtIn: Set<String> = [
                    "pipe_tasks_inbox", "pipe_tasks_project_idx", "one_running_task", "one_legacy_running_task",
                    "one_member_running_task", "record_task_creation", "clear_ready_task_member"
                ]
                for (name, sql) in objects where !builtIn.contains(name) {
                    try db.execute(sql)
                }
            }
            let result = try body()
            let fkViolation = try !db.query("PRAGMA foreign_key_check") { $0.string(0) }.isEmpty
            if fkViolation {
                throw BoardError(message: "task upgrade could not preserve the task references")
            }
            return result
        }
    }

    // MARK: - Hop Catalog & Projects

    public static func projectsFromHop(hopBinary: URL = AIBoardPaths.defaultHopBinary) -> ProjectCatalog {
        struct HopEntry: Decodable {
            let scope: String
            let name: String
            let path: String
            let available: Bool
            let jumpRoot: Bool

            enum CodingKeys: String, CodingKey {
                case scope, name, path, available
                case jumpRoot = "jump_root"
            }
        }
        var catalog: [String: Project] = [:]
        var errorMessage: String?
        do {
            let out = try SubprocessRunner.run(
                executable: hopBinary,
                arguments: ["list", "--json", "--all-scopes"],
                captureStderr: true,
                timeoutSeconds: 5
            )
            guard out.status == 0 else {
                let err = String(decoding: out.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw BoardError(message: err.isEmpty ? "exit status \(out.status)" : err)
            }
            let entries = try JSONDecoder().decode([HopEntry].self, from: out.stdout)
            for entry in entries where entry.available && !entry.jumpRoot && entry.scope != "archive" {
                let key = "\(entry.scope)/\(entry.name)"
                catalog[key] = Project(id: key, name: entry.name, scope: entry.scope, path: entry.path, available: true)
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
        let loaded = Self.projectsFromHop(hopBinary: hopBinary)
        guard FileManager.default.fileExists(atPath: paths.tasksDB.path),
              let db = try? connect(initialize: false) else {
            return loaded
        }
        var catalog = Dictionary(uniqueKeysWithValues: loaded.projects.map { ($0.id, $0) })
        if let rows = try? db.query("SELECT DISTINCT project FROM pipes", map: { $0.string(0) }) {
            for project in rows where catalog[project] == nil {
                let parts = project.split(separator: "/", maxSplits: 1).map(String.init)
                let scope = parts.count == 2 ? parts[0] : ""
                let name = parts.count == 2 ? parts[1] : project
                catalog[project] = Project(id: project, name: name, scope: scope, path: nil, available: false)
            }
        }
        let sorted = catalog.values.sorted {
            if $0.scope != $1.scope { return $0.scope < $1.scope }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return ProjectCatalog(projects: sorted, hopError: loaded.hopError)
    }

    public func resolveProject(_ selector: String, hopBinary: URL = AIBoardPaths.defaultHopBinary) throws -> Project {
        let loaded = projects(hopBinary: hopBinary)
        let exact = loaded.projects.filter { $0.id == selector }
        let matches = exact.isEmpty
            ? loaded.projects.filter { $0.name.caseInsensitiveCompare(selector) == .orderedSame }
            : exact
        if matches.count > 1 {
            throw BoardError(message: "ambiguous project name; use the Hop scope/name key")
        }
        guard let first = matches.first else {
            throw BoardError(message: loaded.hopError ?? "the selected project is unavailable in Hop")
        }
        return first
    }

    // MARK: - Pipe CRUD & Lifecycle

    private struct PipeRow {
        let id: String
        let project: String
        let name: String
        let worker: String
        let attachedAt: String?
        let waitID: String?
        let waitingUntil: String?
    }

    private struct WorkerRow {
        let pipeID: String
        let project: String
        let pipeName: String
        let workerRef: String
        let memberID: String?
        let attachedAt: String?
        let waitID: String?
        let waitingUntil: String?
    }

    private func getPipeRow(_ db: SQLiteConnection, pipeID: String) throws -> PipeRow {
        guard let row = try db.query(
            "SELECT id, project, name, worker, attached_at, wait_id, waiting_until FROM pipes WHERE id=?",
            [.text(pipeID)],
            map: {
                PipeRow(
                    id: $0.string(0), project: $0.string(1), name: $0.string(2), worker: $0.string(3),
                    attachedAt: $0.text(4), waitID: $0.text(5), waitingUntil: $0.text(6)
                )
            }
        ).first else {
            throw BoardError(message: "unknown pipe")
        }
        return row
    }

    private func getWorkerRow(_ db: SQLiteConnection, worker: String, requireAttached: Bool = true) throws -> WorkerRow {
        let row: WorkerRow?
        if try worker.hasPrefix("M-") && Self.supportsMembers(db) {
            row = try db.query(
                """
                SELECT p.id, p.project, p.name, m.id, m.id, m.attached_at, m.wait_id, m.waiting_until
                FROM pipe_members m JOIN pipes p ON p.id=m.pipe_id
                WHERE m.id=? AND m.detached_at IS NULL
                """,
                [.text(worker)]
            ) {
                WorkerRow(
                    pipeID: $0.string(0), project: $0.string(1), pipeName: $0.string(2),
                    workerRef: $0.string(3), memberID: $0.text(4), attachedAt: $0.text(5),
                    waitID: $0.text(6), waitingUntil: $0.text(7)
                )
            }.first
        } else {
            row = try db.query(
                "SELECT id, project, name, worker, attached_at, wait_id, waiting_until FROM pipes WHERE worker=?",
                [.text(worker)]
            ) {
                WorkerRow(
                    pipeID: $0.string(0), project: $0.string(1), pipeName: $0.string(2),
                    workerRef: $0.string(3), memberID: nil, attachedAt: $0.text(4),
                    waitID: $0.text(5), waitingUntil: $0.text(6)
                )
            }.first
        }
        guard let row else {
            throw BoardError(message: "unknown worker reference")
        }
        if requireAttached && row.attachedAt == nil {
            throw BoardError(message: "attach this worker before claiming or reporting")
        }
        return row
    }

    private func runningTask(_ db: SQLiteConnection, pipeID: String, memberID: String? = nil) throws -> ClaimedTaskRecord? {
        let hasMemberCol = try db.tableColumns("pipe_tasks").contains("member_id")
        let memberSelect = hasMemberCol ? "member_id" : "NULL"
        let sql: String
        let params: [SQLValue]
        if let memberID {
            sql = "SELECT id, pipe_id, title, body, status, attempt, queued_at, claimed_at, \(memberSelect) FROM pipe_tasks WHERE pipe_id=? AND status='running' AND member_id=? LIMIT 1"
            params = [.text(pipeID), .text(memberID)]
        } else {
            sql = "SELECT id, pipe_id, title, body, status, attempt, queued_at, claimed_at, \(memberSelect) FROM pipe_tasks WHERE pipe_id=? AND status='running' LIMIT 1"
            params = [.text(pipeID)]
        }
        return try db.query(sql, params) {
            ClaimedTaskRecord(
                id: $0.int(0), pipeID: $0.string(1), title: $0.string(2), body: $0.string(3),
                status: $0.string(4), attempt: $0.int(5), queuedAt: $0.string(6),
                claimedAt: $0.text(7), memberID: $0.text(8)
            )
        }.first
    }

    public func createPipe(project rawProject: String, name rawName: String) throws -> [String: Any] {
        let project = try DomainValidation.cleanLine(rawProject, field: "project")
        let name = try DomainValidation.cleanLine(rawName, field: "pipe name")
        let pipeID = Self.generateKey(prefix: "P")
        let db = try connect(initialize: true)
        try db.transaction(write: true) {
            let exists = try !db.query("SELECT 1 FROM pipes WHERE project=? AND name=?", [.text(project), .text(name)]) { $0.int(0) }.isEmpty
            if exists {
                throw BoardError(message: "\(project) already has a pipe named '\(name)'")
            }
            try db.run(
                "INSERT INTO pipes(id, project, name, worker) VALUES (?,?,?,?)",
                [.text(pipeID), .text(project), .text(name), .text(Self.generateKey(prefix: "W"))]
            )
        }
        AIBoardIPC.postBoardChanged()
        return ["id": pipeID, "project": project, "name": name]
    }

    public func renamePipe(pipeID: String, to rawName: String) throws -> [String: Any] {
        let name = try DomainValidation.cleanLine(rawName, field: "pipe name")
        let db = try connect(initialize: false)
        let project: String = try db.transaction(write: true) {
            let row = try getPipeRow(db, pipeID: pipeID)
            let dup = try !db.query(
                "SELECT 1 FROM pipes WHERE project=? AND name=? AND id!=?",
                [.text(row.project), .text(name), .text(pipeID)]
            ) { $0.int(0) }.isEmpty
            if dup {
                throw BoardError(message: "\(row.project) already has a pipe named '\(name)'")
            }
            try db.run("UPDATE pipes SET name=? WHERE id=?", [.text(name), .text(pipeID)])
            return row.project
        }
        AIBoardIPC.postBoardChanged()
        return ["id": pipeID, "project": project, "name": name]
    }

    public func deletePipe(pipeID: String) throws -> [String: Any] {
        let db = try connect(initialize: false)
        try db.transaction(write: true) {
            _ = try getPipeRow(db, pipeID: pipeID)
            if try runningTask(db, pipeID: pipeID) != nil {
                throw BoardError(message: "resolve the pipe's in-progress tasks before deleting it")
            }
            if try db.tableExists("pipe_assignment_requests") {
                try db.run("DELETE FROM pipe_assignment_requests WHERE pipe_id=?", [.text(pipeID)])
            }
            if try db.tableExists("worker_thoughts") {
                try db.run("DELETE FROM worker_thoughts WHERE member_id IN (SELECT id FROM pipe_members WHERE pipe_id=?)", [.text(pipeID)])
            }
            try db.run("DELETE FROM pipe_reports WHERE task_id IN (SELECT id FROM pipe_tasks WHERE pipe_id=?)", [.text(pipeID)])
            try db.run("DELETE FROM pipe_tasks WHERE pipe_id=?", [.text(pipeID)])
            if try db.tableExists("pipe_members") {
                try db.run("DELETE FROM pipe_members WHERE pipe_id=?", [.text(pipeID)])
            }
            try db.run("DELETE FROM pipes WHERE id=?", [.text(pipeID)])
        }
        AIBoardIPC.postBoardChanged()
        return ["id": pipeID, "deleted": true]
    }

    public func invite(pipeID: String) throws -> String {
        let db = try connect(initialize: false)
        return try getPipeRow(db, pipeID: pipeID).worker
    }

    public func replaceWorker(pipeID: String) throws -> [String: Any] {
        let db = try connect(initialize: false)
        try db.transaction(write: true) {
            _ = try getPipeRow(db, pipeID: pipeID)
            if try runningTask(db, pipeID: pipeID) != nil {
                throw BoardError(message: "resolve the running task before replacing its worker")
            }
            try db.run(
                "UPDATE pipes SET worker=?, attached_at=NULL, wait_id=NULL, waiting_until=NULL WHERE id=?",
                [.text(Self.generateKey(prefix: "W")), .text(pipeID)]
            )
        }
        AIBoardIPC.postBoardChanged()
        return ["id": pipeID]
    }

    public func attachLegacyWorker(_ worker: String) throws -> [String: String] {
        let db = try connect(initialize: false)
        let info: [String: String] = try db.transaction(write: true) {
            let row = try getWorkerRow(db, worker: worker, requireAttached: false)
            if row.memberID != nil {
                throw BoardError(message: "use the pipe invitation to attach a worker")
            }
            try db.run(
                "UPDATE pipes SET attached_at=COALESCE(attached_at, ?) WHERE id=?",
                [.text(AIBoardTime.utcStamp()), .text(row.pipeID)]
            )
            return ["id": row.pipeID, "project": row.project, "name": row.pipeName]
        }
        AIBoardIPC.postBoardChanged()
        return info
    }

    public func attachMember(
        _ db: SQLiteConnection,
        invitation: String,
        identity: SessionIdentity
    ) throws -> String {
        let pipe = try getWorkerRow(db, worker: invitation, requireAttached: false)
        if pipe.memberID != nil {
            throw BoardError(message: "use the pipe invitation to attach a worker")
        }
        if let prior = try db.scalarText(
            """
            SELECT id FROM pipe_members
            WHERE pipe_id=? AND vendor=? AND session_id=? AND detached_at IS NULL
            """,
            [.text(pipe.pipeID), .text(identity.vendor), .text(identity.sessionID)]
        ) {
            try db.run("UPDATE pipe_members SET session_name=? WHERE id=?", [.text(identity.sessionName), .text(prior)])
            return prior
        }
        if pipe.attachedAt != nil {
            if try runningTask(db, pipeID: pipe.pipeID) != nil {
                throw BoardError(message: "resolve the classic worker's current task before adding named sessions")
            }
            try db.run("UPDATE pipes SET attached_at=NULL, wait_id=NULL, waiting_until=NULL WHERE id=?", [.text(pipe.pipeID)])
        }
        let memberID = Self.generateKey(prefix: "M")
        try db.run(
            """
            INSERT INTO pipe_members(id, pipe_id, vendor, session_name, session_id, attached_at)
            VALUES (?,?,?,?,?,?)
            """,
            [
                .text(memberID), .text(pipe.pipeID), .text(identity.vendor),
                .text(identity.sessionName), .text(identity.sessionID), .text(AIBoardTime.utcStamp())
            ]
        )
        return memberID
    }

    public func detachMember(pipeID: String, memberID: String) throws -> [String: Any] {
        let db = try connect(initialize: false)
        try db.transaction(write: true) {
            let row = try getWorkerRow(db, worker: memberID, requireAttached: true)
            if row.pipeID != pipeID || row.memberID == nil {
                throw BoardError(message: "unknown agent in this pipe")
            }
            if try runningTask(db, pipeID: pipeID, memberID: memberID) != nil {
                throw BoardError(message: "resolve the agent's in-progress task before detaching")
            }
            try db.run(
                "UPDATE pipe_members SET detached_at=?, wait_id=NULL, waiting_until=NULL WHERE id=?",
                [.text(AIBoardTime.utcStamp()), .text(memberID)]
            )
        }
        AIBoardIPC.postBoardChanged()
        return ["id": memberID, "detached": true]
    }

    public func detachOrchestrator(session: String) throws -> [String: Any] {
        let db = try connect(initialize: false)
        try db.transaction(write: true) {
            guard try db.tableExists("agent_bindings"),
                  let rawScope = try db.scalarText("SELECT scope FROM agent_bindings WHERE session=?", [.text(session)]),
                  let data = rawScope.data(using: .utf8),
                  var scope = try? JSONDecoder().decode(AgentBindingScope.self, from: data) else {
                throw BoardError(message: "unknown orchestrator session")
            }
            if scope.isWorker {
                throw BoardError(message: "use detach-agent for a worker session")
            }
            if scope.detachedAt == nil {
                scope.detachedAt = AIBoardTime.utcStamp()
                let encoded = try String(decoding: JSONEncoder().encode(scope), as: UTF8.self)
                try db.run("UPDATE agent_bindings SET scope=? WHERE session=?", [.text(encoded), .text(session)])
            }
        }
        AIBoardIPC.postBoardChanged()
        return ["session": session, "detached": true]
    }

    // MARK: - Task Mutations

    public func createTask(
        project rawProject: String?,
        pipeID: String? = nil,
        title rawTitle: String,
        body rawBody: String,
        request rawRequest: String? = nil,
        draft: Bool = false,
        author: String = "User"
    ) throws -> [String: Any] {
        let title = try DomainValidation.cleanLine(rawTitle, field: "task title")
        let body = try DomainValidation.validateBody(rawBody, allowEmpty: draft)
        let request = try rawRequest.map { try DomainValidation.cleanLine($0, field: "assignment request") }
        let cleanedProject = try rawProject.map { try DomainValidation.cleanLine($0, field: "project") }
        guard cleanedProject != nil || pipeID != nil else {
            throw BoardError(message: "provide a project or stream for the task")
        }
        let db = try connect(initialize: pipeID == nil)
        let outcome: (id: Int, project: String, pipeID: String?) = try Self.taskWrite(db) {
            let resolvedProject: String
            if let pipeID {
                let pipe = try getPipeRow(db, pipeID: pipeID)
                if let cleanedProject, pipe.project != cleanedProject {
                    throw BoardError(message: "target stream belongs to another project")
                }
                resolvedProject = pipe.project
            } else {
                resolvedProject = cleanedProject!
            }

            if let request {
                if let pipeID {
                    try db.execute(
                        """
                        CREATE TABLE IF NOT EXISTS pipe_assignment_requests (
                            pipe_id TEXT NOT NULL REFERENCES pipes(id), request TEXT NOT NULL,
                            task_id INTEGER NOT NULL REFERENCES pipe_tasks(id), PRIMARY KEY(pipe_id, request)
                        )
                        """
                    )
                    if let prior = try db.query(
                        """
                        SELECT t.id, t.title, t.body FROM pipe_assignment_requests r
                        JOIN pipe_tasks t ON t.id=r.task_id WHERE r.pipe_id=? AND r.request=?
                        """,
                        [.text(pipeID), .text(request)],
                        map: { ($0.int(0), $0.string(1), $0.string(2)) }
                    ).first {
                        if prior.1 != title || prior.2 != body {
                            throw BoardError(message: "this assignment request already has different task text")
                        }
                        return (prior.0, resolvedProject, pipeID)
                    }
                } else {
                    try db.execute(
                        """
                        CREATE TABLE IF NOT EXISTS project_assignment_requests (
                            project TEXT NOT NULL, request TEXT NOT NULL,
                            task_id INTEGER NOT NULL REFERENCES pipe_tasks(id), PRIMARY KEY(project, request)
                        )
                        """
                    )
                    if let prior = try db.query(
                        """
                        SELECT t.id, t.title, t.body, t.pipe_id FROM project_assignment_requests r
                        JOIN pipe_tasks t ON t.id=r.task_id WHERE r.project=? AND r.request=?
                        """,
                        [.text(resolvedProject), .text(request)],
                        map: { ($0.int(0), $0.string(1), $0.string(2), $0.text(3)) }
                    ).first {
                        if prior.1 != title || prior.2 != body {
                            throw BoardError(message: "this assignment request already has different task text")
                        }
                        return (prior.0, resolvedProject, prior.3)
                    }
                }
            }
            let now = AIBoardTime.utcStamp()
            try db.run(
                """
                INSERT INTO pipe_tasks(project, pipe_id, title, body, status, queued_at, created_at, created_by)
                VALUES (?,?,?,?,?,?,?,?)
                """,
                [
                    .text(resolvedProject), pipeID.map(SQLValue.text) ?? .null,
                    .text(title), .text(body), .text(draft ? "draft" : "queued"),
                    .text(now), .text(now), .text(author)
                ]
            )
            let createdID = db.lastInsertRowID
            if let request {
                if let pipeID {
                    try db.run(
                        "INSERT INTO pipe_assignment_requests VALUES (?,?,?)",
                        [.text(pipeID), .text(request), .integer(createdID)]
                    )
                } else {
                    try db.run(
                        "INSERT INTO project_assignment_requests VALUES (?,?,?)",
                        [.text(resolvedProject), .text(request), .integer(createdID)]
                    )
                }
            }
            return (createdID, resolvedProject, pipeID)
        }
        AIBoardIPC.postBoardChanged()
        return ["id": outcome.id, "project": outcome.project, "pipe_id": outcome.pipeID ?? NSNull()]
    }

    public func enqueue(
        pipeID: String,
        title rawTitle: String,
        body rawBody: String,
        request rawRequest: String? = nil,
        draft: Bool = false,
        author: String = "User"
    ) throws -> [String: Any] {
        try createTask(project: nil, pipeID: pipeID, title: rawTitle, body: rawBody, request: rawRequest, draft: draft, author: author)
    }

    public func moveTask(
        taskID: Int,
        toPipeID: String?,
        expectedProject: String? = nil
    ) throws -> [String: Any] {
        let db = try connect(initialize: false)
        let outcome: (project: String, pipeID: String?, status: String) = try Self.taskWrite(db) {
            guard let row = try db.query(
                """
                SELECT t.status, COALESCE(t.project, p.project), t.pipe_id, t.queued_at
                FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id
                WHERE t.id=?
                """,
                [.integer(taskID)],
                map: { ($0.string(0), $0.text(1), $0.text(2), $0.string(3)) }
            ).first else {
                throw BoardError(message: "unknown task #\(taskID)")
            }
            guard let taskProject = row.1 else {
                throw BoardError(message: "task #\(taskID) has no project")
            }
            if let expectedProject, taskProject != expectedProject {
                throw BoardError(message: "task #\(taskID) belongs to another project")
            }
            if row.0 == "running" {
                throw BoardError(message: "resolve or pause the in-progress task before moving it to another stream")
            }
            if let toPipeID {
                let targetPipe = try getPipeRow(db, pipeID: toPipeID)
                if targetPipe.project != taskProject {
                    throw BoardError(message: "target stream belongs to another project")
                }
            }
            if row.2 == toPipeID {
                return (taskProject, toPipeID, row.0)
            }
            let queuedAt = (row.0 == "queued" && toPipeID != nil) ? AIBoardTime.utcStamp() : row.3
            try db.run(
                "UPDATE pipe_tasks SET project=?, pipe_id=?, member_id=NULL, queued_at=? WHERE id=?",
                [.text(taskProject), toPipeID.map(SQLValue.text) ?? .null, .text(queuedAt), .integer(taskID)]
            )
            return (taskProject, toPipeID, row.0)
        }
        AIBoardIPC.postBoardChanged()
        return ["id": taskID, "project": outcome.project, "pipe_id": outcome.pipeID ?? NSNull(), "status": outcome.status]
    }

    private func taskWhereClause(pipeID: String?, project: String?, taskID: Int) -> (sql: String, params: [SQLValue]) {
        var clauses = ["t.id=?"]
        var params: [SQLValue] = [.integer(taskID)]
        if let pipeID {
            clauses.append("t.pipe_id=?")
            params.append(.text(pipeID))
        }
        if let project {
            clauses.append("COALESCE(t.project, p.project)=?")
            params.append(.text(project))
        }
        return (clauses.joined(separator: " AND "), params)
    }

    public func setReadiness(pipeID: String?, taskID: Int, ready: Bool, project: String? = nil) throws -> [String: Any] {
        let targetStatus = ready ? "queued" : "draft"
        let db = try connect(initialize: false)
        try Self.taskWrite(db) {
            let filter = taskWhereClause(pipeID: pipeID, project: project, taskID: taskID)
            guard let row = try db.query(
                "SELECT t.status, t.body, t.queued_at FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id WHERE \(filter.sql)",
                filter.params,
                map: { ($0.string(0), $0.string(1), $0.string(2)) }
            ).first else {
                throw BoardError(message: pipeID == nil ? "unknown task #\(taskID)" : "unknown task in this pipe")
            }
            guard row.0 == "draft" || row.0 == "queued" else {
                throw BoardError(message: "readiness can only change for a draft or an unclaimed ready task")
            }
            if row.0 != targetStatus {
                if ready && row.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw BoardError(message: "add instructions before marking the task ready")
                }
                let queuedAt = ready ? AIBoardTime.utcStamp() : row.2
                try db.run(
                    "UPDATE pipe_tasks SET status=?, queued_at=? WHERE id=?",
                    [.text(targetStatus), .text(queuedAt), .integer(taskID)]
                )
            }
        }
        AIBoardIPC.postBoardChanged()
        return ["id": taskID, "status": targetStatus]
    }

    public func editDraft(pipeID: String?, taskID: Int, title rawTitle: String, body rawBody: String, project: String? = nil) throws -> [String: Any] {
        let title = try DomainValidation.cleanLine(rawTitle, field: "task title")
        let body = try DomainValidation.validateBody(rawBody, allowEmpty: true)
        let db = try connect(initialize: false)
        try Self.taskWrite(db) {
            let filter = taskWhereClause(pipeID: pipeID, project: project, taskID: taskID)
            guard let status = try db.scalarText(
                "SELECT t.status FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id WHERE \(filter.sql)",
                filter.params
            ), status == "draft" else {
                throw BoardError(message: "only a draft in this pipe can be edited")
            }
            try db.run(
                "UPDATE pipe_tasks SET title=?, body=?, queued_at=? WHERE id=? AND status='draft'",
                [.text(title), .text(body), .text(AIBoardTime.utcStamp()), .integer(taskID)]
            )
        }
        AIBoardIPC.postBoardChanged()
        return ["id": taskID, "status": "draft"]
    }

    public func editTask(pipeID: String?, taskID: Int, title rawTitle: String, body rawBody: String, project: String? = nil) throws -> [String: Any] {
        let title = try DomainValidation.cleanLine(rawTitle, field: "task title")
        let db = try connect(initialize: false)
        let status: String = try Self.taskWrite(db) {
            let filter = taskWhereClause(pipeID: pipeID, project: project, taskID: taskID)
            guard let current = try db.scalarText(
                "SELECT t.status FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id WHERE \(filter.sql)",
                filter.params
            ) else {
                throw BoardError(message: pipeID == nil ? "unknown task #\(taskID)" : "unknown task in this pipe")
            }
            guard current == "draft" || current == "queued" else {
                throw BoardError(message: "only a draft or an unclaimed ready task can be edited")
            }
            let body = try DomainValidation.validateBody(rawBody, allowEmpty: current == "draft")
            try db.run(
                "UPDATE pipe_tasks SET title=?, body=? WHERE id=?",
                [.text(title), .text(body), .integer(taskID)]
            )
            return current
        }
        AIBoardIPC.postBoardChanged()
        return ["id": taskID, "status": status]
    }

    public func requestChanges(pipeID: String?, taskID: Int, feedback rawFeedback: String, memberID: String? = nil, project: String? = nil) throws -> [String: Any] {
        let feedback = try DomainValidation.validateBody(rawFeedback).trimmingCharacters(in: .whitespacesAndNewlines)
        let db = try connect(initialize: false)
        let finalStatus: String = try Self.taskWrite(db) {
            let filter = taskWhereClause(pipeID: pipeID, project: project, taskID: taskID)
            guard let row = try db.query(
                "SELECT t.status, t.body, t.attempt, t.queued_at, t.pipe_id FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id WHERE \(filter.sql)",
                filter.params,
                map: { ($0.string(0), $0.string(1), $0.int(2), $0.string(3), $0.text(4)) }
            ).first else {
                throw BoardError(message: pipeID == nil ? "unknown task #\(taskID)" : "unknown task in this pipe")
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
                guard let resolvedPipeID = row.4 else {
                    throw BoardError(message: "assign this task to a stream before assigning it to an agent")
                }
                let worker = try getWorkerRow(db, worker: memberID, requireAttached: true)
                if worker.pipeID != resolvedPipeID {
                    throw BoardError(message: "select an agent attached to this pipe")
                }
                if try runningTask(db, pipeID: resolvedPipeID, memberID: worker.memberID) != nil {
                    throw BoardError(message: "this agent already has an in-progress task")
                }
                status = "running"
                owner = worker.memberID.map(SQLValue.text) ?? .null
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
                "UPDATE pipe_tasks SET body=?, status=?, member_id=?, attempt=?, claimed_at=?, queued_at=? WHERE id=?",
                [.text(updatedBody), .text(status), owner, .integer(attempt), claimedAt, .text(queuedAt), .integer(taskID)]
            )
            return status
        }
        AIBoardIPC.postBoardChanged()
        return ["id": taskID, "status": finalStatus]
    }

    public func setStatus(pipeID: String?, taskID: Int, status: String, memberID: String? = nil, project: String? = nil) throws -> [String: Any] {
        let db = try connect(initialize: false)
        try Self.taskWrite(db) {
            let filter = taskWhereClause(pipeID: pipeID, project: project, taskID: taskID)
            guard let row = try db.query(
                "SELECT t.status, t.body, t.attempt, t.claimed_at, t.queued_at, t.member_id, t.pipe_id FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id WHERE \(filter.sql)",
                filter.params,
                map: { ($0.string(0), $0.string(1), $0.int(2), $0.text(3), $0.string(4), $0.text(5), $0.text(6)) }
            ).first else {
                throw BoardError(message: pipeID == nil ? "unknown task #\(taskID)" : "unknown task in this pipe")
            }
            if row.0 == status { return }
            if (status == "queued" || status == "running") && row.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw BoardError(message: "add instructions before marking the task ready")
            }
            var owner = row.5
            var attempt = row.2
            var claimedAt = row.3
            var queuedAt = row.4
            if status == "running" {
                guard let resolvedPipeID = row.6 else {
                    throw BoardError(message: "assign this task to a stream before starting it")
                }
                let targetRef = try memberID ?? getPipeRow(db, pipeID: resolvedPipeID).worker
                let worker = try getWorkerRow(db, worker: targetRef, requireAttached: true)
                if worker.pipeID != resolvedPipeID {
                    throw BoardError(message: "select an agent attached to this pipe")
                }
                if try runningTask(db, pipeID: resolvedPipeID, memberID: worker.memberID) != nil {
                    throw BoardError(message: "this agent already has an in-progress task")
                }
                owner = worker.memberID
                attempt += 1
                claimedAt = AIBoardTime.utcStamp()
            } else if status == "draft" || status == "queued" {
                owner = nil
                claimedAt = nil
                if status == "queued" {
                    queuedAt = AIBoardTime.utcStamp()
                }
            }
            try db.run(
                "UPDATE pipe_tasks SET status=?, member_id=?, attempt=?, claimed_at=?, queued_at=? WHERE id=?",
                [
                    .text(status), owner.map(SQLValue.text) ?? .null, .integer(attempt),
                    claimedAt.map(SQLValue.text) ?? .null, .text(queuedAt), .integer(taskID)
                ]
            )
        }
        AIBoardIPC.postBoardChanged()
        return ["id": taskID, "status": status]
    }

    public func deleteTask(pipeID: String?, taskID: Int, project: String? = nil) throws -> [String: Any] {
        let db = try connect(initialize: false)
        try Self.taskWrite(db) {
            let filter = taskWhereClause(pipeID: pipeID, project: project, taskID: taskID)
            guard let status = try db.scalarText(
                "SELECT t.status FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id WHERE \(filter.sql)",
                filter.params
            ) else {
                throw BoardError(message: pipeID == nil ? "unknown task #\(taskID)" : "unknown task in this pipe")
            }
            if status == "running" {
                throw BoardError(message: "resolve the in-progress task before deleting it")
            }
            if try db.tableExists("pipe_assignment_requests") {
                try db.run("DELETE FROM pipe_assignment_requests WHERE task_id=?", [.integer(taskID)])
            }
            if try db.tableExists("project_assignment_requests") {
                try db.run("DELETE FROM project_assignment_requests WHERE task_id=?", [.integer(taskID)])
            }
            try db.run("DELETE FROM pipe_reports WHERE task_id=?", [.integer(taskID)])
            try db.run("DELETE FROM pipe_tasks WHERE id=?", [.integer(taskID)])
        }
        AIBoardIPC.postBoardChanged()
        return ["id": taskID, "deleted": true]
    }

    public func clearDone(pipeID: String) throws -> [String: Any] {
        let db = try connect(initialize: false)
        let deleted: Int = try db.transaction(write: true) {
            _ = try getPipeRow(db, pipeID: pipeID)
            let ids = try db.query("SELECT id FROM pipe_tasks WHERE pipe_id=? AND status='done'", [.text(pipeID)]) { $0.int(0) }
            if !ids.isEmpty {
                let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                let idValues = ids.map(SQLValue.integer)
                if try db.tableExists("pipe_assignment_requests") {
                    try db.run(
                        "DELETE FROM pipe_assignment_requests WHERE pipe_id=? AND task_id IN (\(placeholders))",
                        [.text(pipeID)] + idValues
                    )
                }
                try db.run("DELETE FROM pipe_reports WHERE task_id IN (\(placeholders))", idValues)
                try db.run(
                    "DELETE FROM pipe_tasks WHERE pipe_id=? AND id IN (\(placeholders))",
                    [.text(pipeID)] + idValues
                )
            }
            return ids.count
        }
        AIBoardIPC.postBoardChanged()
        return ["pipe_id": pipeID, "deleted": deleted]
    }

    public func retry(pipeID: String, taskID: Int, attempt: Int) throws -> [String: Any] {
        let db = try connect(initialize: false)
        try Self.taskWrite(db) {
            let changed = try db.run(
                """
                UPDATE pipe_tasks SET status='queued', queued_at=?, claimed_at=NULL, member_id=NULL
                WHERE pipe_id=? AND id=? AND attempt=? AND status IN ('blocked','running')
                """,
                [.text(AIBoardTime.utcStamp()), .text(pipeID), .integer(taskID), .integer(attempt)]
            )
            if changed == 0 {
                throw BoardError(message: "the selected task attempt is no longer blocked or running")
            }
        }
        AIBoardIPC.postBoardChanged()
        return ["id": taskID]
    }

    // MARK: - Claim, Resume & Reports

    public func currentTask(worker: String) throws -> ClaimedTaskRecord? {
        let db = try connect(initialize: false)
        return try db.transaction(write: false) {
            let scope = try getWorkerRow(db, worker: worker, requireAttached: true)
            return try runningTask(db, pipeID: scope.pipeID, memberID: scope.memberID)
        }
    }

    private func waitTarget(for worker: String) -> (table: String, column: String) {
        worker.hasPrefix("M-") ? ("pipe_members", "id") : ("pipes", "worker")
    }

    private func claimOnce(
        _ db: SQLiteConnection,
        worker: String,
        waitID: String? = nil,
        waitingUntil: String? = nil
    ) throws -> (task: ClaimedTaskRecord?, pipeID: String) {
        try db.transaction(write: true) {
            let scope = try getWorkerRow(db, worker: worker, requireAttached: true)
            if let existingUntil = scope.waitingUntil, existingUntil > AIBoardTime.utcStamp(), scope.waitID != waitID {
                throw BoardError(message: "this worker already has a waiting claim")
            }
            if try runningTask(db, pipeID: scope.pipeID, memberID: scope.memberID) != nil {
                throw BoardError(message: "this worker already has a running task; use current to resume it", isRunningTaskConflict: true)
            }
            let target = waitTarget(for: worker)
            let queued = try db.query(
                "SELECT id, pipe_id, title, body, attempt, queued_at FROM pipe_tasks WHERE pipe_id=? AND status='queued' ORDER BY queued_at, id LIMIT 1",
                [.text(scope.pipeID)]
            ) { ($0.int(0), $0.string(1), $0.string(2), $0.string(3), $0.int(4), $0.string(5)) }.first

            if let row = queued {
                let attempt = row.4 + 1
                let claimedAt = AIBoardTime.utcStamp()
                if let memberID = scope.memberID {
                    try db.run(
                        "UPDATE pipe_tasks SET status='running', attempt=?, claimed_at=?, member_id=? WHERE id=?",
                        [.integer(attempt), .text(claimedAt), .text(memberID), .integer(row.0)]
                    )
                } else {
                    try db.run(
                        "UPDATE pipe_tasks SET status='running', attempt=?, claimed_at=? WHERE id=?",
                        [.integer(attempt), .text(claimedAt), .integer(row.0)]
                    )
                }
                try db.run("UPDATE \(target.table) SET wait_id=NULL, waiting_until=NULL WHERE \(target.column)=?", [.text(worker)])
                let claimed = ClaimedTaskRecord(
                    id: row.0, pipeID: row.1, title: row.2, body: row.3, status: "running",
                    attempt: attempt, queuedAt: row.5, claimedAt: claimedAt, memberID: scope.memberID
                )
                return (claimed, scope.pipeID)
            }

            if let waitID, let waitingUntil {
                try db.run(
                    "UPDATE \(target.table) SET wait_id=?, waiting_until=? WHERE \(target.column)=?",
                    [.text(waitID), .text(waitingUntil), .text(worker)]
                )
            }
            return (nil, scope.pipeID)
        }
    }

    private func claimAssigned(_ db: SQLiteConnection, worker: String, waitID: String) throws -> ClaimedTaskRecord? {
        try db.transaction(write: true) {
            let scope = try getWorkerRow(db, worker: worker, requireAttached: true)
            guard let assigned = try runningTask(db, pipeID: scope.pipeID, memberID: scope.memberID) else {
                return nil
            }
            let target = waitTarget(for: worker)
            try db.run(
                "UPDATE \(target.table) SET wait_id=NULL, waiting_until=NULL WHERE \(target.column)=? AND wait_id=?",
                [.text(worker), .text(waitID)]
            )
            return assigned
        }
    }

    public func claim(worker: String, wait: Double = 0) throws -> ClaimedTaskRecord? {
        try DomainValidation.validateWait(wait)
        let db = try connect(initialize: false)
        if wait == 0 {
            let result = try claimOnce(db, worker: worker).task
            if result != nil { AIBoardIPC.postBoardChanged() }
            return result
        }
        let waitID = Self.generateKey(prefix: "wait")
        let deadline = Date().addingTimeInterval(wait)
        let until = AIBoardTime.utcStamp(deadline)
        var waitingRegistered = false

        defer {
            if waitingRegistered {
                let target = waitTarget(for: worker)
                try? db.transaction(write: true) {
                    if try target.table == "pipes" || Self.supportsMembers(db) {
                        try db.run(
                            "UPDATE \(target.table) SET wait_id=NULL, waiting_until=NULL WHERE \(target.column)=? AND wait_id=?",
                            [.text(worker), .text(waitID)]
                        )
                    }
                }
                AIBoardIPC.postBoardChanged()
            }
        }

        let initial = try claimOnce(db, worker: worker, waitID: waitID, waitingUntil: until)
        if let task = initial.task {
            AIBoardIPC.postBoardChanged()
            return task
        }
        waitingRegistered = true
        AIBoardIPC.postBoardChanged()

        while Date() < deadline {
            let scope = try getWorkerRow(db, worker: worker, requireAttached: true)
            if try runningTask(db, pipeID: initial.pipeID, memberID: scope.memberID) != nil {
                if let assigned = try claimAssigned(db, worker: worker, waitID: waitID) {
                    waitingRegistered = false
                    AIBoardIPC.postBoardChanged()
                    return assigned
                }
            }
            let hasReady = try !db.query(
                "SELECT 1 FROM pipe_tasks WHERE pipe_id=? AND status='queued' LIMIT 1",
                [.text(initial.pipeID)]
            ) { $0.int(0) }.isEmpty
            if hasReady {
                do {
                    if let task = try claimOnce(db, worker: worker, waitID: waitID).task {
                        waitingRegistered = false
                        AIBoardIPC.postBoardChanged()
                        return task
                    }
                } catch let err as BoardError where err.isRunningTaskConflict {
                    if let assigned = try claimAssigned(db, worker: worker, waitID: waitID) {
                        waitingRegistered = false
                        AIBoardIPC.postBoardChanged()
                        return assigned
                    }
                    throw err
                }
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining > 0 {
                Thread.sleep(forTimeInterval: min(0.2, remaining))
            }
        }
        return nil
    }

    public func report(
        worker: String,
        taskID: Int,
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
        let writeReport: () throws -> Int = {
            let scope = try self.getWorkerRow(db, worker: worker, requireAttached: true)
            let hasMemberCol = try db.tableColumns("pipe_tasks").contains("member_id")
            let memberSelect = hasMemberCol ? "member_id" : "NULL"
            guard let task = try db.query(
                "SELECT status, attempt, \(memberSelect) FROM pipe_tasks WHERE id=? AND pipe_id=?",
                [.integer(taskID), .text(scope.pipeID)],
                map: { ($0.string(0), $0.int(1), $0.text(2)) }
            ).first else {
                throw BoardError(message: "task does not belong to this pipe")
            }
            if task.2 != scope.memberID {
                throw BoardError(message: "task belongs to another agent in this pipe")
            }
            if let existing = try db.scalarInt(
                "SELECT id FROM pipe_reports WHERE task_id=? AND attempt=? AND kind=? AND body=?",
                [.integer(taskID), .integer(attempt), .text(kind.rawValue), .text(body)]
            ) {
                if forReview && task.0 == "done" && task.1 == attempt {
                    try db.run("UPDATE pipe_tasks SET status='waiting_review' WHERE id=?", [.integer(taskID)])
                }
                return existing
            }
            if task.0 != "running" || task.1 != attempt {
                throw BoardError(message: "the task attempt is no longer running")
            }
            try db.run(
                "INSERT INTO pipe_reports(task_id, attempt, kind, body, at) VALUES (?,?,?,?,?)",
                [.integer(taskID), .integer(attempt), .text(kind.rawValue), .text(body), .text(AIBoardTime.utcStamp())]
            )
            let insertedID = db.lastInsertRowID
            if kind != .progress {
                let nextStatus = forReview ? "waiting_review" : kind.rawValue
                try db.run("UPDATE pipe_tasks SET status=? WHERE id=?", [.text(nextStatus), .integer(taskID)])
            }
            return insertedID
        }
        let reportID = try forReview ? Self.taskWrite(db, writeReport) : db.transaction(write: true, writeReport)
        AIBoardIPC.postBoardChanged()
        return ["id": reportID, "task_id": taskID]
    }

    public func reports(pipeID: String, after: Int = 0, limit: Int = 25, wait: Double = 0) throws -> (reports: [PipeReport], cursor: Int) {
        try DomainValidation.validatePage(after: after, limit: limit)
        try DomainValidation.validateWait(wait)
        let db = try connect(initialize: false)
        let deadline = Date().addingTimeInterval(wait)
        while true {
            let entries: [PipeReport] = try db.transaction(write: false) {
                _ = try getPipeRow(db, pipeID: pipeID)
                return try db.query(
                    """
                    SELECT r.id, r.task_id, t.title, r.body, r.kind, r.attempt, r.at
                    FROM pipe_reports r JOIN pipe_tasks t ON t.id=r.task_id
                    WHERE t.pipe_id=? AND r.id>? ORDER BY r.id LIMIT ?
                    """,
                    [.text(pipeID), .integer(after), .integer(limit)]
                ) { row in
                    let rawAt = row.string(6)
                    return PipeReport(
                        id: row.int(0), taskId: row.int(1), title: row.string(2),
                        body: row.string(3), kind: row.string(4), attempt: row.int(5),
                        at: AIBoardTime.parseISO8601(rawAt) ?? Date(), atRaw: rawAt
                    )
                }
            }
            let remaining = deadline.timeIntervalSinceNow
            if !entries.isEmpty || remaining <= 0 {
                return (entries, entries.last?.id ?? after)
            }
            Thread.sleep(forTimeInterval: min(0.2, remaining))
        }
    }

    // MARK: - Agent Bindings, Scope & Checkout Verification

    private static func gitPath(in directory: URL, option: String) -> URL? {
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("GIT_") { env.removeValue(forKey: key) }
        guard let out = try? SubprocessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", directory.path, "rev-parse", "--path-format=absolute", option],
            environment: env,
            timeoutSeconds: 5
        ), out.status == 0 else {
            return nil
        }
        let text = String(decoding: out.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : URL(fileURLWithPath: text).resolvingSymlinksInPath().standardizedFileURL
    }

    private static func isRelative(_ child: URL, to parent: URL) -> Bool {
        let c = child.resolvingSymlinksInPath().standardizedFileURL.path
        let p = parent.resolvingSymlinksInPath().standardizedFileURL.path
        return c == p || c.hasPrefix(p.hasSuffix("/") ? p : p + "/")
    }

    private static func checkedCheckout(registered rawRegistered: String, selected rawSelected: URL) throws -> (checkout: URL, gitRoot: URL?) {
        let registered = URL(fileURLWithPath: rawRegistered).resolvingSymlinksInPath().standardizedFileURL
        let selected = rawSelected.resolvingSymlinksInPath().standardizedFileURL
        var regIsDir: ObjCBool = false
        var selIsDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: registered.path, isDirectory: &regIsDir), regIsDir.boolValue,
              FileManager.default.fileExists(atPath: selected.path, isDirectory: &selIsDir), selIsDir.boolValue else {
            throw BoardError(message: "the worker checkout must be a directory")
        }
        let regGit = gitPath(in: registered, option: "--show-toplevel")
        let selGit = gitPath(in: selected, option: "--show-toplevel")
        if regGit == selGit && isRelative(selected, to: registered) {
            return (registered, selGit)
        }
        if let regGit, let selGit, regGit != selGit {
            let relPath = registered.path.hasPrefix(regGit.path)
                ? String(registered.path.dropFirst(regGit.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                : ""
            let candidate = relPath.isEmpty ? selGit : selGit.appending(path: relPath).standardizedFileURL
            if isRelative(selected, to: candidate),
               let common = gitPath(in: registered, option: "--git-common-dir"),
               common == gitPath(in: selected, option: "--git-common-dir") {
                return (candidate, selGit)
            }
        }
        throw BoardError(message: "select the registered project checkout at \(registered.path) or one of its worktrees")
    }

    public func bindAgent(
        pipeSelector: String? = nil,
        workerInvitation: String? = nil,
        projectSelector: String? = nil,
        role: String? = nil,
        checkout: URL? = nil,
        vendor: String? = nil,
        sessionName: String? = nil,
        sessionID: String? = nil,
        journalPath: String? = nil,
        hopBinary: URL = AIBoardPaths.defaultHopBinary
    ) throws -> [String: Any] {
        let handle = "A-\(String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)))"
        let identity: SessionIdentity?
        if vendor != nil || sessionName != nil || sessionID != nil {
            guard let vendor, let sessionName else {
                throw BoardError(message: "provide both --vendor and --session-name for a named session")
            }
            identity = SessionIdentity(
                vendor: try DomainValidation.cleanLine(vendor, field: "vendor"),
                sessionName: try DomainValidation.cleanLine(sessionName, field: "session name"),
                sessionID: try DomainValidation.cleanLine(sessionID ?? handle, field: "session ID")
            )
        } else {
            identity = nil
        }

        let db = try connect(initialize: false)
        var invitation = workerInvitation
        var targetPipe: PipeRow?

        if let pipeSelector {
            let p = try getPipeRow(db, pipeID: pipeSelector)
            targetPipe = p
            let chosenRole = role ?? "worker"
            if chosenRole == "worker" {
                invitation = p.worker
            } else if chosenRole != "orchestrator" {
                throw BoardError(message: "role must be 'worker' or 'orchestrator'")
            }
        } else if let role {
            if workerInvitation != nil && role != "worker" {
                throw BoardError(message: "--worker can only bind a worker role")
            }
            if projectSelector != nil && role != "orchestrator" {
                throw BoardError(message: "--project can only bind an orchestrator role")
            }
        }

        let isWorker = invitation != nil
        var scope: AgentBindingScope
        let boundProject: Project
        var workerPipeRow: WorkerRow?

        if let invitation {
            let p = try getWorkerRow(db, worker: invitation, requireAttached: false)
            if p.memberID != nil {
                throw BoardError(message: "use the pipe invitation to bind a session")
            }
            workerPipeRow = p
            boundProject = try resolveProject(p.project, hopBinary: hopBinary)
            guard boundProject.available, let projectPath = boundProject.path else {
                throw BoardError(message: "the worker project checkout is unavailable in Hop")
            }
            let selectedCheckout = checkout ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let checked = try Self.checkedCheckout(registered: projectPath, selected: selectedCheckout)
            let checkoutID = try FileIdentity.of(path: checked.checkout.path).jsonArray
            scope = AgentBindingScope(
                database: db.identity.jsonArray,
                project: boundProject.id,
                pipe: p.pipeID,
                worker: invitation,
                checkout: checked.checkout.path,
                checkoutID: checkoutID,
                gitRoot: checked.gitRoot?.path
            )
        } else {
            if checkout != nil {
                throw BoardError(message: "--checkout is for worker bindings")
            }
            let sel = targetPipe?.project ?? projectSelector ?? ""
            boundProject = try resolveProject(sel, hopBinary: hopBinary)
            scope = AgentBindingScope(
                database: db.identity.jsonArray,
                project: boundProject.id,
                role: "orchestrator",
                pipe: targetPipe?.id,
                attachedAt: AIBoardTime.utcStamp()
            )
        }

        if let identity {
            scope.author = identity.label
            scope.vendor = identity.vendor
            scope.sessionName = identity.sessionName
            scope.sessionID = identity.sessionID
        }

        let attachOperation: () throws -> Void = {
            if let invitation {
                if let identity {
                    scope.worker = try self.attachMember(db, invitation: invitation, identity: identity)
                } else {
                    try db.run(
                        "UPDATE pipes SET attached_at=COALESCE(attached_at, ?) WHERE id=?",
                        [.text(AIBoardTime.utcStamp()), .text(scope.pipe ?? "")]
                    )
                }
            }
            try db.execute("CREATE TABLE IF NOT EXISTS agent_bindings (session TEXT PRIMARY KEY NOT NULL, scope TEXT NOT NULL)")
            let encoded = try String(decoding: JSONEncoder().encode(scope), as: UTF8.self)
            try db.run("INSERT INTO agent_bindings VALUES (?,?)", [.text(handle), .text(encoded)])
        }

        if isWorker && identity != nil {
            try Self.taskWrite(db, attachOperation)
        } else {
            try db.transaction(write: true, attachOperation)
        }

        var attachedJournal: String?
        if isWorker, let identity, let memberID = scope.worker {
            attachedJournal = WorkerTelemetryService(paths: paths).attachJournalPath(
                db: db,
                memberID: memberID,
                sessionID: identity.sessionID,
                vendor: identity.vendor,
                explicitJournal: journalPath
            )
        }

        AIBoardIPC.postBoardChanged()

        var result: [String: Any] = ["session": handle, "project": boundProject.id]
        if let workerPipeRow {
            result["pipe"] = workerPipeRow.pipeName
            result["pipe_id"] = workerPipeRow.pipeID
            if let co = scope.checkout { result["checkout"] = co }
            if identity != nil, let m = scope.worker { result["member_id"] = m }
            if let attachedJournal { result["journal_path"] = attachedJournal }
        } else if let targetPipe {
            result["pipe"] = targetPipe.name
            result["pipe_id"] = targetPipe.id
        }
        if let author = scope.author {
            result["author"] = author
        }
        return result
    }

    public func readBinding(_ db: SQLiteConnection, handle: String) throws -> AgentBindingScope {
        guard DomainValidation.isSessionHandle(handle) else {
            throw BoardError(message: "invalid agent session handle")
        }
        guard try db.tableExists("agent_bindings"),
              let raw = try db.scalarText("SELECT scope FROM agent_bindings WHERE session=?", [.text(handle)]),
              let data = raw.data(using: .utf8),
              let scope = try? JSONDecoder().decode(AgentBindingScope.self, from: data) else {
            throw BoardError(message: "no binding for this session in this database")
        }
        if scope.detachedAt != nil {
            throw BoardError(message: "this agent session has been detached")
        }
        if scope.database != db.identity.jsonArray {
            throw BoardError(message: "this agent session belongs to a different database")
        }
        return scope
    }

    public func resolvePipe(_ db: SQLiteConnection, scope: AgentBindingScope, selector: String?) throws -> String {
        if let boundPipe = scope.pipe, selector == nil {
            return boundPipe
        }
        guard let selector else {
            throw BoardError(message: "choose a pipe in the bound project")
        }
        guard let found = try db.scalarText(
            "SELECT id FROM pipes WHERE project=? AND (id=? OR name=?) ORDER BY id=? DESC LIMIT 1",
            [.text(scope.project), .text(selector), .text(selector), .text(selector)]
        ) else {
            throw BoardError(message: "that pipe is outside this agent binding")
        }
        if let boundPipe = scope.pipe, found != boundPipe {
            throw BoardError(message: "that pipe is outside this agent binding")
        }
        return found
    }

    public func validateWorkerBinding(_ db: SQLiteConnection, scope: AgentBindingScope, currentDirectory: URL? = nil) throws -> String {
        guard let worker = scope.worker, let checkoutPath = scope.checkout else {
            throw BoardError(message: "this command requires a worker binding")
        }
        let workerRow = try getWorkerRow(db, worker: worker, requireAttached: true)
        if workerRow.pipeID != scope.pipe || workerRow.project != scope.project {
            throw BoardError(message: "the worker assignment changed; bind the current worker")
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
        return worker
    }

    public func taskPage(
        _ db: SQLiteConnection,
        project: String? = nil,
        pipeID: String?,
        unassignedOnly: Bool = false,
        after: Int,
        limit: Int,
        includeDrafts: Bool
    ) throws -> [String: Any] {
        try DomainValidation.validatePage(after: after, limit: limit)
        let hasProjectCol = try db.tableColumns("pipe_tasks").contains("project")
        let projectExpr = hasProjectCol ? "COALESCE(t.project, p.project)" : "p.project"
        var clauses = ["t.id>?", "(? OR t.status!='draft')"]
        var params: [SQLValue] = [.integer(after), .integer(includeDrafts ? 1 : 0)]
        if let pipeID {
            clauses.append("t.pipe_id=?")
            params.append(.text(pipeID))
        } else if unassignedOnly {
            clauses.append("t.pipe_id IS NULL")
        }
        if let project {
            clauses.append("\(projectExpr)=?")
            params.append(.text(project))
        }
        params.append(.integer(limit))
        let rows: [[String: Any]] = try db.query(
            """
            SELECT t.id, t.title, t.status, t.attempt, t.pipe_id, p.name
            FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY t.id LIMIT ?
            """,
            params
        ) {
            var obj: [String: Any] = [
                "id": $0.int(0), "title": $0.string(1), "status": $0.string(2), "attempt": $0.int(3)
            ]
            if let pid = $0.text(4) { obj["pipe_id"] = pid }
            if let pname = $0.text(5) { obj["pipe"] = pname }
            return obj
        }
        let cursor = (rows.last?["id"] as? Int) ?? after
        return ["tasks": rows, "cursor": cursor]
    }

    public func taskDetail(_ db: SQLiteConnection, scope: AgentBindingScope, taskID: Int) throws -> [String: Any] {
        let hideDrafts = scope.isWorker ? 1 : 0
        let boundPipe: SQLValue = scope.pipe.map(SQLValue.text) ?? .null
        let hasMembers = try Self.supportsMembers(db)
        let hasProjectCol = try db.tableColumns("pipe_tasks").contains("project")
        let projectExpr = hasProjectCol ? "COALESCE(t.project, p.project)" : "p.project"
        let extraCols = hasMembers ? "t.created_at, t.created_by, t.member_id" : "NULL, NULL, NULL"
        guard let row = try db.query(
            """
            SELECT t.id, p.name, t.pipe_id, t.title, t.body, t.status, t.attempt, \(extraCols)
            FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id
            WHERE t.id=? AND \(projectExpr)=? AND (? IS NULL OR t.pipe_id=?) AND (NOT ? OR t.status!='draft')
            """,
            [.integer(taskID), .text(scope.project), boundPipe, boundPipe, .integer(hideDrafts)],
            map: {
                ($0.int(0), $0.text(1), $0.text(2), $0.string(3), $0.string(4), $0.string(5), $0.int(6), $0.text(7), $0.text(8), $0.text(9))
            }
        ).first else {
            throw BoardError(message: "that task is outside this agent binding")
        }
        var result: [String: Any] = [
            "id": row.0, "pipe": row.1 ?? NSNull(), "pipe_id": row.2 ?? NSNull(),
            "title": row.3, "body": row.4, "status": row.5, "attempt": row.6
        ]
        if hasMembers {
            result["created_at"] = row.7 as Any
            result["created_by"] = row.8 as Any
            if let memberID = row.9,
               let label = try db.scalarText(
                   "SELECT vendor || ' (' || session_name || ') | ' || session_id FROM pipe_members WHERE id=?",
                   [.text(memberID)]
               ) {
                result["agent"] = label
            }
        }
        return result
    }

    public func agentStatus(_ db: SQLiteConnection, scope: AgentBindingScope) throws -> Any {
        let snap = try readSnapshot(db, selection: BoardSelection(
            project: scope.project, pipe: nil, filter: .all, taskLimit: 50, expandedTask: nil, reportLimit: 20
        ))
        let telemetry = WorkerTelemetryService(paths: paths)
        if !scope.isWorker {
            let filtered = snap.pipes.filter { scope.pipe == nil || $0.id == scope.pipe }
            return try filtered.map { row -> [String: Any] in
                [
                    "id": row.id, "name": row.name, "drafts": row.drafts, "queued": row.queued,
                    "running": row.running, "waiting_review": row.waitingReview, "review": row.review,
                    "blocked": row.blocked, "done": row.done, "waiting": row.waiting,
                    "attached": row.attachedAt != nil,
                    "workers": try telemetry.pipeWorkerSummaries(db: db, pipeID: row.id).map { $0.toJSONObject() }
                ]
            }
        }
        guard let pipeID = scope.pipe,
              let pipeSummary = snap.pipes.first(where: { $0.id == pipeID }),
              let workerRef = scope.worker else {
            throw BoardError(message: "unknown worker pipe")
        }
        let worker = try getWorkerRow(db, worker: workerRef, requireAttached: true)
        let busy = try runningTask(db, pipeID: worker.pipeID, memberID: worker.memberID) != nil
        let state = busy ? "busy" : (pipeSummary.queued > 0 ? "ready" : "idle")
        let waiting = worker.waitingUntil.map { $0 > AIBoardTime.utcStamp() } ?? false
        let live = telemetry.memberLiveFields(db: db, memberID: worker.memberID)
        return [
            "state": state,
            "queued": pipeSummary.queued,
            "blocked": pipeSummary.blocked,
            "waiting_review": pipeSummary.waitingReview,
            "waiting": waiting,
            "live_state": live.liveState.rawValue,
            "active_tool": live.activeTool as Any,
            "last_activity_at": live.lastActivityAt as Any
        ] as [String: Any]
    }

    public func overviewJSON(project: String? = nil, selectedPipe: String? = nil) throws -> [String: Any] {
        let db = try connect(initialize: false)
        let telemetry = WorkerTelemetryService(paths: paths)
        return try db.transaction(write: false) {
            let projParam: SQLValue = project.map(SQLValue.text) ?? .null
            let rows = try db.query(
                """
                SELECT p.id, p.name, p.project, p.attached_at, p.waiting_until,
                       COUNT(CASE WHEN t.status='draft' THEN 1 END),
                       COUNT(CASE WHEN t.status='queued' THEN 1 END),
                       COUNT(CASE WHEN t.status='running' THEN 1 END),
                       COUNT(CASE WHEN t.status='waiting_review' THEN 1 END),
                       COUNT(CASE WHEN t.status='review' THEN 1 END),
                       COUNT(CASE WHEN t.status='blocked' THEN 1 END),
                       COUNT(CASE WHEN t.status='done' THEN 1 END)
                FROM pipes p LEFT JOIN pipe_tasks t ON t.pipe_id=p.id
                WHERE (? IS NULL OR p.project=?)
                GROUP BY p.id ORDER BY p.project, p.name
                """,
                [projParam, projParam]
            ) { row -> [String: Any] in
                let now = AIBoardTime.utcStamp()
                let waitingUntil = row.text(4)
                return [
                    "id": row.string(0), "name": row.string(1), "project": row.string(2),
                    "attached_at": row.text(3) as Any, "waiting_until": waitingUntil as Any,
                    "drafts": row.int(5), "queued": row.int(6), "running": row.int(7),
                    "waiting_review": row.int(8), "review": row.int(9), "blocked": row.int(10),
                    "done": row.int(11),
                    "waiting": waitingUntil.map { $0 > now } ?? false
                ]
            }
            let named = try Self.supportsMembers(db)
            var summaries = rows
            if named {
                let now = AIBoardTime.utcStamp()
                for idx in summaries.indices {
                    let pid = summaries[idx]["id"] as! String
                    if let active = try db.query(
                        "SELECT MAX(attached_at), MAX(waiting_until) FROM pipe_members WHERE pipe_id=? AND detached_at IS NULL",
                        [.text(pid)],
                        map: { ($0.text(0), $0.text(1)) }
                    ).first {
                        if let att = active.0 { summaries[idx]["attached_at"] = att }
                        if let w = active.1, w > now { summaries[idx]["waiting"] = true }
                    }
                    summaries[idx]["workers"] = try telemetry.pipeWorkerSummaries(db: db, pipeID: pid).map { $0.toJSONObject() }
                }
            }
            var detail: [String: Any]?
            if let selectedPipe, summaries.contains(where: { ($0["id"] as? String) == selectedPipe }) {
                let worker = try getPipeRow(db, pipeID: selectedPipe).worker
                let tasks: [[String: Any]] = try db.query(
                    "SELECT id, pipe_id, title, body, status, attempt, queued_at, claimed_at FROM pipe_tasks WHERE pipe_id=? ORDER BY id DESC",
                    [.text(selectedPipe)]
                ) {
                    [
                        "id": $0.int(0), "pipe_id": $0.string(1), "title": $0.string(2), "body": $0.string(3),
                        "status": $0.string(4), "attempt": $0.int(5), "queued_at": $0.string(6), "claimed_at": $0.text(7) as Any
                    ]
                }
                let reps: [[String: Any]] = try db.query(
                    """
                    SELECT r.id, r.task_id, r.attempt, r.kind, r.body, r.at, t.title
                    FROM pipe_reports r JOIN pipe_tasks t ON t.id=r.task_id
                    WHERE t.pipe_id=? ORDER BY r.id
                    """,
                    [.text(selectedPipe)]
                ) {
                    [
                        "id": $0.int(0), "task_id": $0.int(1), "attempt": $0.int(2), "kind": $0.string(3),
                        "body": $0.string(4), "at": $0.string(5), "title": $0.string(6)
                    ]
                }
                detail = [
                    "id": selectedPipe, "worker": worker, "tasks": tasks, "reports": reps,
                    "workers": try telemetry.pipeWorkerSummaries(db: db, pipeID: selectedPipe).map { $0.toJSONObject() }
                ]
            }
            return ["pipes": summaries, "detail": detail as Any]
        }
    }

    // MARK: - Native Desktop Snapshot Reader & Discovery

    public func readSnapshot(_ db: SQLiteConnection, selection: BoardSelection, now: Date = Date()) throws -> ProjectSnapshot {
        try db.transaction(write: false) {
            let columns = try db.tableColumns("pipe_tasks")
            let named = try columns.contains("member_id") && db.tableExists("pipe_members")
            let summaries = try selection.project.map { try readPipes(db, in: $0, named: named, now: now) } ?? []
            let projectOrchs = try selection.project.map { try readOrchestrators(db, in: $0, pipeID: nil, columns: columns) } ?? []
            let activity = try readProjectActivities(db, columns: columns)
            let attention = try readAttentionItems(db, columns: columns)
            let detail: PipeDetail? = try selection.pipe.flatMap { id in
                guard let summary = summaries.first(where: { $0.pipe.id == id }) else { return nil }
                return try readPipeDetail(db, id: id, pipeName: summary.pipe.name, project: summary.pipe.project, selection: selection, columns: columns, named: named, now: now)
            }
            let projectTasks: ProjectTaskDetail? = try (selection.project != nil && detail == nil)
                ? readProjectTaskDetail(db, project: selection.project!, selection: selection, columns: columns, named: named)
                : nil
            let projectMembers: [PipeMember] = try (selection.project != nil && detail == nil)
                ? readMembers(db, project: selection.project!, pipeID: nil, named: named, now: now)
                : []
            return ProjectSnapshot(
                pipes: summaries.map(\.pipe),
                detail: detail,
                projectTasks: projectTasks,
                projectOrchestrators: projectOrchs,
                projectMembers: projectMembers,
                activity: activity,
                attention: attention
            )
        }
    }

    public func taskBody(_ db: SQLiteConnection, id: Int, in pipeID: String? = nil) throws -> String {
        let sql = pipeID == nil ? "SELECT body FROM pipe_tasks WHERE id=?" : "SELECT body FROM pipe_tasks WHERE id=? AND pipe_id=?"
        let params: [SQLValue] = pipeID.map { [.integer(id), .text($0)] } ?? [.integer(id)]
        guard let body = try db.scalarText(sql, params) else {
            throw BoardError(message: "The selected task is no longer available.")
        }
        return body
    }

    public func latestReport(_ db: SQLiteConnection, id: Int, in pipeID: String? = nil) throws -> String {
        let sql = pipeID == nil
            ? "SELECT r.body FROM pipe_reports r WHERE r.task_id=? ORDER BY r.id DESC LIMIT 1"
            : "SELECT r.body FROM pipe_reports r JOIN pipe_tasks t ON t.id=r.task_id WHERE r.task_id=? AND t.pipe_id=? ORDER BY r.id DESC LIMIT 1"
        let params: [SQLValue] = pipeID.map { [.integer(id), .text($0)] } ?? [.integer(id)]
        guard let body = try db.scalarText(sql, params) else {
            throw BoardError(message: "This task has no reports yet.")
        }
        return body
    }

    private func readProjectActivities(_ db: SQLiteConnection, columns: Set<String>) throws -> [String: ProjectActivity] {
        var pipeCounts: [String: Int] = [:]
        for (proj, count) in try db.query("SELECT project, COUNT(*) FROM pipes GROUP BY project", map: { ($0.string(0), $0.int(1)) }) {
            pipeCounts[proj] = count
        }

        let projectExpr = columns.contains("project") ? "COALESCE(t.project, p.project)" : "p.project"
        struct TaskAgg {
            var waitingReview = 0, blocked = 0, running = 0, queued = 0, drafts = 0, unassigned = 0, done = 0
        }
        var taskCounts: [String: TaskAgg] = [:]
        let rows = try db.query(
            """
            SELECT \(projectExpr) AS proj,
                   COUNT(CASE WHEN t.status='waiting_review' THEN 1 END),
                   COUNT(CASE WHEN t.status='blocked' THEN 1 END),
                   COUNT(CASE WHEN t.status='running' THEN 1 END),
                   COUNT(CASE WHEN t.status='queued' THEN 1 END),
                   COUNT(CASE WHEN t.status='draft' THEN 1 END),
                   COUNT(CASE WHEN t.pipe_id IS NULL THEN 1 END),
                   COUNT(CASE WHEN t.status='done' THEN 1 END)
            FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id
            WHERE \(projectExpr) IS NOT NULL
            GROUP BY proj
            """
        ) { row -> (String, TaskAgg) in
            (
                row.string(0),
                TaskAgg(
                    waitingReview: row.int(1), blocked: row.int(2), running: row.int(3),
                    queued: row.int(4), drafts: row.int(5), unassigned: row.int(6), done: row.int(7)
                )
            )
        }
        for (proj, agg) in rows { taskCounts[proj] = agg }

        let allProjects = Set(pipeCounts.keys).union(taskCounts.keys)
        var result: [String: ProjectActivity] = [:]
        for proj in allProjects {
            let t = taskCounts[proj] ?? TaskAgg()
            result[proj] = ProjectActivity(
                pipes: pipeCounts[proj] ?? 0,
                waitingReview: t.waitingReview, blocked: t.blocked, running: t.running,
                queued: t.queued, drafts: t.drafts, unassigned: t.unassigned, done: t.done
            )
        }
        return result
    }

    private func readAttentionItems(_ db: SQLiteConnection, columns: Set<String>) throws -> [AttentionItem] {
        let projectExpr = columns.contains("project") ? "COALESCE(t.project, p.project)" : "p.project"
        return try db.query(
            """
            SELECT t.id, \(projectExpr), t.pipe_id, COALESCE(p.name, 'Project Inbox'), t.title, t.status
            FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id
            WHERE t.status IN ('blocked','waiting_review') AND \(projectExpr) IS NOT NULL
            ORDER BY CASE t.status WHEN 'blocked' THEN 0 ELSE 1 END, t.id DESC
            LIMIT 25
            """
        ) {
            AttentionItem(
                id: $0.int(0), project: $0.string(1), pipeId: $0.text(2),
                pipeName: $0.string(3), title: $0.string(4), status: $0.string(5)
            )
        }
    }

    private func readPipes(_ db: SQLiteConnection, in project: String, named: Bool, now: Date) throws -> [(pipe: ProjectPipe, expiry: Date?)] {
        struct MemberAggregate {
            var active = 0
            var waiting = 0
            var latestAttached: String?
            var latestWaiting: Date?
        }
        var byPipe: [String: MemberAggregate] = [:]
        if named {
            let memberRows = try db.query(
                """
                SELECT m.pipe_id, m.attached_at, m.waiting_until
                FROM pipe_members m JOIN pipes p ON p.id=m.pipe_id
                WHERE p.project=? AND m.detached_at IS NULL
                """,
                [.text(project)]
            ) { ($0.string(0), $0.text(1), $0.text(2)) }
            for (pipeID, attached, waitingUntil) in memberRows {
                var agg = byPipe[pipeID] ?? MemberAggregate()
                agg.active += 1
                if let attached, agg.latestAttached.map({ attached > $0 }) ?? true {
                    agg.latestAttached = attached
                }
                if let expiry = AIBoardTime.parseISO8601(waitingUntil), expiry > now {
                    agg.waiting += 1
                    if agg.latestWaiting.map({ expiry > $0 }) ?? true {
                        agg.latestWaiting = expiry
                    }
                }
                byPipe[pipeID] = agg
            }
        }
        return try db.query(
            """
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
            """,
            [.text(project)]
        ) { row in
            let id = row.string(0)
            let agg = byPipe[id]
            let legacyExpiry = AIBoardTime.parseISO8601(row.text(10)).flatMap { $0 > now ? $0 : nil }
            let expiry = [legacyExpiry, agg?.latestWaiting].compactMap { $0 }.max()
            let attachedAt = agg?.latestAttached ?? row.text(9)
            let activeAgents = (agg?.active ?? 0) > 0 ? (agg?.active ?? 0) : (attachedAt != nil ? 1 : 0)
            let waitingAgents = (agg?.active ?? 0) > 0 ? (agg?.waiting ?? 0) : (legacyExpiry != nil ? 1 : 0)
            return (
                ProjectPipe(
                    id: id, name: row.string(1), project: project, drafts: row.int(2), queued: row.int(3),
                    running: row.int(4), waitingReview: row.int(5), review: row.int(6),
                    blocked: row.int(7), done: row.int(8), attachedAt: attachedAt,
                    waiting: expiry != nil, activeAgents: activeAgents, waitingAgents: waitingAgents
                ),
                expiry
            )
        }
    }

    private func readTaskContent(_ db: SQLiteConnection, taskID: Int, reportLimit: Int) throws -> TaskContent {
        let body = try taskBody(db, id: taskID, in: nil)
        let reps = try db.query(
            "SELECT id, task_id, body, kind, attempt, at FROM pipe_reports WHERE task_id=? ORDER BY id DESC LIMIT ?",
            [.integer(taskID), .integer(reportLimit + 1)]
        ) { row -> PipeReport in
            let rawAt = row.string(5)
            guard let at = AIBoardTime.parseISO8601(rawAt) else {
                throw BoardError(message: "A report has an invalid timestamp.")
            }
            return PipeReport(id: row.int(0), taskId: row.int(1), body: row.string(2),
                              kind: row.string(3), attempt: row.int(4), at: at, atRaw: rawAt)
        }
        return TaskContent(
            id: taskID, body: body,
            reports: Array(reps.prefix(reportLimit).reversed()),
            hasEarlierReports: reps.count > reportLimit
        )
    }

    private func readProjectTaskDetail(
        _ db: SQLiteConnection,
        project: String,
        selection: BoardSelection,
        columns: Set<String>,
        named: Bool
    ) throws -> ProjectTaskDetail {
        let projectExpr = columns.contains("project") ? "COALESCE(t.project, p.project)" : "p.project"
        let counts = try db.query(
            """
            SELECT COUNT(CASE WHEN t.pipe_id IS NULL THEN 1 END),
                   COUNT(CASE WHEN t.status IN ('waiting_review','review') THEN 1 END),
                   COUNT(CASE WHEN t.status='queued' THEN 1 END),
                   COUNT(CASE WHEN t.status IN ('running','blocked') THEN 1 END),
                   COUNT(CASE WHEN t.status='draft' THEN 1 END),
                   COUNT(CASE WHEN t.status='done' THEN 1 END),
                   COUNT(*)
            FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id
            WHERE \(projectExpr)=?
            """,
            [.text(project)],
            map: { ($0.int(0), $0.int(1), $0.int(2), $0.int(3), $0.int(4), $0.int(5), $0.int(6)) }
        ).first ?? (0, 0, 0, 0, 0, 0, 0)

        let label = "m.vendor || ' (' || m.session_name || ') | ' || m.session_id"
        let createdAt = columns.contains("created_at") ? "t.created_at" : "NULL"
        let createdBy = columns.contains("created_by") ? "t.created_by" : "NULL"
        let memberCol = named ? "t.member_id" : "NULL"
        let memberJoin = named ? "LEFT JOIN pipe_members m ON m.id=t.member_id" : ""

        var clauses = ["\(projectExpr)=?"]
        var params: [SQLValue] = [.text(project)]
        if let filterSQL = selection.filter.sqlClause { clauses.append(filterSQL) }
        let trimmedSearch = selection.search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSearch.isEmpty {
            let escaped = trimmedSearch
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let pattern = "%\(escaped)%"
            clauses.append("(t.title LIKE ? ESCAPE '\\' OR t.body LIKE ? ESCAPE '\\' OR COALESCE(p.name, '') LIKE ? ESCAPE '\\' OR CAST(t.id AS TEXT) = ?)")
            params += [.text(pattern), .text(pattern), .text(pattern), .text(trimmedSearch.trimmingCharacters(in: CharacterSet(charactersIn: "#")))]
        }
        params.append(.integer(selection.taskLimit + 1))

        let order = """
            CASE WHEN t.pipe_id IS NULL THEN 0 ELSE 1 END,
            CASE t.status
                WHEN 'blocked' THEN 0 WHEN 'waiting_review' THEN 1 WHEN 'review' THEN 2
                WHEN 'running' THEN 3 WHEN 'queued' THEN 4 WHEN 'draft' THEN 5 ELSE 6
            END, t.id DESC
            """
        let tasks = try db.query(
            """
            SELECT t.id, t.title, t.status, t.attempt, \(createdAt), \(createdBy), \(memberCol),
                   \(named ? label : "NULL"),
                   (SELECT COUNT(*) FROM pipe_reports r WHERE r.task_id=t.id),
                   t.pipe_id, p.name
            FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id \(memberJoin)
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY \(order) LIMIT ?
            """,
            params
        ) { row in
            PipeTask(
                id: row.int(0), title: row.string(1), status: row.string(2), attempt: row.int(3),
                createdAt: AIBoardTime.parseISO8601(row.text(4)), createdBy: row.text(5),
                agentId: row.text(6), agent: row.text(7), reportCount: row.int(8),
                pipeId: row.text(9), pipeName: row.text(10), project: project
            )
        }
        let visible = Array(tasks.prefix(selection.taskLimit))
        let expanded: TaskContent? = try visible.first { $0.id == selection.expandedTask }.map { task in
            try readTaskContent(db, taskID: task.id, reportLimit: selection.reportLimit)
        }
        return ProjectTaskDetail(
            project: project, filter: selection.filter, search: selection.search,
            tasks: visible, hasMoreTasks: tasks.count > visible.count,
            unassignedCount: counts.0, reviewCount: counts.1, queuedCount: counts.2,
            activeCount: counts.3, draftsCount: counts.4, doneCount: counts.5,
            totalCount: counts.6, expanded: expanded
        )
    }

    private func readPipeDetail(
        _ db: SQLiteConnection,
        id: String,
        pipeName: String,
        project: String,
        selection: BoardSelection,
        columns: Set<String>,
        named: Bool,
        now: Date
    ) throws -> PipeDetail {
        let worker = try db.scalarText("SELECT worker FROM pipes WHERE id=?", [.text(id)]) ?? ""
        let label = "m.vendor || ' (' || m.session_name || ') | ' || m.session_id"
        let createdAt = columns.contains("created_at") ? "t.created_at" : "NULL"
        let createdBy = columns.contains("created_by") ? "t.created_by" : "NULL"
        let memberCol = named ? "t.member_id" : "NULL"
        let join = named ? "LEFT JOIN pipe_members m ON m.id=t.member_id" : ""

        var clauses = ["t.pipe_id=?"]
        var params: [SQLValue] = [.text(id)]
        if let filterSQL = selection.filter.sqlClause { clauses.append(filterSQL) }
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
                WHEN 'blocked' THEN 0 WHEN 'waiting_review' THEN 1 WHEN 'review' THEN 2
                WHEN 'running' THEN 3 WHEN 'queued' THEN 4 WHEN 'draft' THEN 5 ELSE 6
            END, t.id DESC
            """
        let tasks = try db.query(
            """
            SELECT t.id, t.title, t.status, t.attempt, \(createdAt), \(createdBy), \(memberCol),
                   \(named ? label : "NULL"),
                   (SELECT COUNT(*) FROM pipe_reports r WHERE r.task_id=t.id)
            FROM pipe_tasks t \(join) WHERE \(clauses.joined(separator: " AND "))
            ORDER BY \(order) LIMIT ?
            """,
            params
        ) { row in
            PipeTask(
                id: row.int(0), title: row.string(1), status: row.string(2), attempt: row.int(3),
                createdAt: AIBoardTime.parseISO8601(row.text(4)), createdBy: row.text(5),
                agentId: row.text(6), agent: row.text(7), reportCount: row.int(8),
                pipeId: id, pipeName: pipeName, project: project
            )
        }
        let visible = Array(tasks.prefix(selection.taskLimit))

        let members = try readMembers(db, project: project, pipeID: id, named: named, now: now)
        let pipeOrchs = try selection.project.map { try readOrchestrators(db, in: $0, pipeID: id, columns: columns) } ?? []
        let expanded: TaskContent? = try visible.first { $0.id == selection.expandedTask }.map { task in
            try readTaskContent(db, taskID: task.id, reportLimit: selection.reportLimit)
        }
        return PipeDetail(
            id: id, worker: worker, filter: selection.filter, search: selection.search,
            tasks: visible, hasMoreTasks: tasks.count > visible.count,
            orchestrators: pipeOrchs, members: members, expanded: expanded
        )
    }

    private func readMembers(
        _ db: SQLiteConnection,
        project: String,
        pipeID: String?,
        named: Bool,
        now: Date
    ) throws -> [PipeMember] {
        guard named else { return [] }
        let label = "m.vendor || ' (' || m.session_name || ') | ' || m.session_id"
        var memberTasks: [String: [MemberTask]] = [:]
        var memberThoughts: [String: [WorkerThought]] = [:]

        let assignedSQL: String
        let assignedParams: [SQLValue]
        if let pipeID {
            assignedSQL = """
                SELECT member_id, id, title, status FROM pipe_tasks
                WHERE pipe_id=? AND member_id IS NOT NULL AND status != 'done'
                ORDER BY CASE status WHEN 'running' THEN 0 WHEN 'blocked' THEN 1 WHEN 'waiting_review' THEN 2 WHEN 'review' THEN 3 ELSE 4 END, id DESC
                """
            assignedParams = [.text(pipeID)]
        } else {
            assignedSQL = """
                SELECT t.member_id, t.id, t.title, t.status
                FROM pipe_tasks t JOIN pipes p ON p.id=t.pipe_id
                WHERE p.project=? AND t.member_id IS NOT NULL AND t.status != 'done'
                ORDER BY CASE t.status WHEN 'running' THEN 0 WHEN 'blocked' THEN 1 WHEN 'waiting_review' THEN 2 WHEN 'review' THEN 3 ELSE 4 END, t.id DESC
                """
            assignedParams = [.text(project)]
        }
        let assigned = try db.query(assignedSQL, assignedParams) {
            ($0.string(0), MemberTask(id: $0.int(1), title: $0.string(2), status: $0.string(3)))
        }
        for (mID, task) in assigned { memberTasks[mID, default: []].append(task) }

        let mCols = try db.tableColumns("pipe_members")
        let hasLiveColumns = mCols.contains("live_state") && mCols.contains("active_tool") && mCols.contains("last_activity_at")
        if try db.tableExists("worker_thoughts") {
            let thoughtWhere = pipeID != nil ? "m.pipe_id=? AND m.detached_at IS NULL" : "p.project=? AND m.detached_at IS NULL"
            let thoughtParam: SQLValue = pipeID.map(SQLValue.text) ?? .text(project)
            let rows = try db.query(
                """
                SELECT w.member_id, w.id, w.task_id, w.kind, w.summary, w.created_at
                FROM worker_thoughts w
                JOIN pipe_members m ON m.id=w.member_id
                JOIN pipes p ON p.id=m.pipe_id
                WHERE \(thoughtWhere)
                ORDER BY w.id DESC LIMIT 200
                """,
                [thoughtParam]
            ) { row -> (String, WorkerThought) in
                let rawAt = row.string(5)
                return (
                    row.string(0),
                    WorkerThought(
                        id: row.int(1), taskId: row.optionalInt(2), kind: row.string(3),
                        summary: row.string(4), createdAt: AIBoardTime.parseISO8601(rawAt), createdAtRaw: rawAt
                    )
                )
            }
            for (mID, thought) in rows where (memberThoughts[mID]?.count ?? 0) < 25 {
                memberThoughts[mID, default: []].append(thought)
            }
        }

        let liveSelect = hasLiveColumns ? "m.live_state, m.active_tool, m.last_activity_at" : "NULL, NULL, NULL"
        let memberWhere = pipeID != nil ? "m.pipe_id=? AND m.detached_at IS NULL" : "p.project=? AND m.detached_at IS NULL"
        let memberParam: SQLValue = pipeID.map(SQLValue.text) ?? .text(project)
        return try db.query(
            """
            SELECT m.id, \(label), m.vendor, m.session_name, m.session_id, m.waiting_until,
                   (SELECT t.id FROM pipe_tasks t WHERE t.member_id=m.id AND t.status='running' LIMIT 1),
                   (SELECT t.title FROM pipe_tasks t WHERE t.member_id=m.id AND t.status='running' LIMIT 1),
                   \(liveSelect), m.pipe_id, p.name
            FROM pipe_members m JOIN pipes p ON p.id=m.pipe_id
            WHERE \(memberWhere)
            ORDER BY p.name COLLATE NOCASE, m.attached_at, m.id
            """,
            [memberParam]
        ) { row in
            let memberID = row.string(0)
            let waiting = AIBoardTime.parseISO8601(row.text(5)).map { $0 > now } ?? false
            let taskID = row.optionalInt(6)
            return PipeMember(
                id: memberID, label: row.string(1), vendor: row.string(2),
                sessionName: row.string(3), sessionId: row.string(4),
                pipeId: row.text(11), pipeName: row.text(12),
                busy: taskID != nil, waiting: waiting,
                currentTaskId: taskID, currentTaskTitle: row.text(7),
                tasks: memberTasks[memberID] ?? [],
                liveState: WorkerLiveState(raw: row.text(8)),
                activeTool: row.text(9),
                lastActivityAt: AIBoardTime.parseISO8601(row.text(10)),
                thoughts: memberThoughts[memberID] ?? []
            )
        }
    }

    private func readOrchestrators(_ db: SQLiteConnection, in project: String, pipeID: String?, columns: Set<String>) throws -> [PipeOrchestrator] {
        guard try db.tableExists("agent_bindings") else { return [] }
        var authored: [String: Int] = [:]
        if columns.contains("created_by") {
            if let pipeID {
                let rows = try db.query(
                    "SELECT created_by, COUNT(*) FROM pipe_tasks WHERE pipe_id=? AND created_by IS NOT NULL GROUP BY created_by",
                    [.text(pipeID)]
                ) { ($0.string(0), $0.int(1)) }
                authored = Dictionary(uniqueKeysWithValues: rows)
            } else {
                let projectExpr = columns.contains("project") ? "COALESCE(t.project, p.project)" : "p.project"
                let rows = try db.query(
                    """
                    SELECT t.created_by, COUNT(*)
                    FROM pipe_tasks t LEFT JOIN pipes p ON p.id=t.pipe_id
                    WHERE \(projectExpr)=? AND t.created_by IS NOT NULL
                    GROUP BY t.created_by
                    """,
                    [.text(project)]
                ) { ($0.string(0), $0.int(1)) }
                authored = Dictionary(uniqueKeysWithValues: rows)
            }
        }
        let pipeNames = Dictionary(
            uniqueKeysWithValues: try db.query("SELECT id, name FROM pipes WHERE project=?", [.text(project)]) { ($0.string(0), $0.string(1)) }
        )
        let rows = try db.query("SELECT session, scope FROM agent_bindings ORDER BY rowid DESC") { ($0.string(0), $0.string(1)) }
        var results: [PipeOrchestrator] = []
        for (session, raw) in rows {
            guard let data = raw.data(using: .utf8),
                  let scope = try? JSONDecoder().decode(AgentBindingScope.self, from: data),
                  !scope.isWorker, scope.detachedAt == nil, scope.project == project else { continue }
            if let pipeID, let scopePipe = scope.pipe, scopePipe != pipeID { continue }
            let author = scope.author ?? "Unknown vendor (Unnamed session) | \(session)"
            results.append(PipeOrchestrator(
                id: session,
                vendor: scope.vendor ?? "Orchestrator",
                sessionName: scope.sessionName ?? session,
                sessionId: scope.sessionID ?? session,
                scopePipeId: scope.pipe,
                scopePipeName: scope.pipe.flatMap { pipeNames[$0] },
                author: author,
                authoredTasks: authored[author] ?? 0
            ))
        }
        return results
    }

    // MARK: - Probing, Discovery, CLI Linking & Legacy Import

    public static func probeDatabase(at path: String) -> DatabaseProbe? {
        guard let conn = try? SQLiteConnection.openQueryOnly(path: path, applicationID: applicationID, busyTimeoutMs: 500) else {
            return nil
        }
        let pipes = (try? conn.scalarInt("SELECT COUNT(*) FROM pipes")) ?? 0
        let tasks = (try? conn.scalarInt("SELECT COUNT(*) FROM pipe_tasks")) ?? 0
        let attention = (try? conn.scalarInt("SELECT COUNT(*) FROM pipe_tasks WHERE status IN ('blocked','waiting_review')")) ?? 0
        return DatabaseProbe(pipes: pipes, tasks: tasks, attention: attention)
    }

    public static func discoverDatabases(
        paths: AIBoardPaths = AIBoardPaths(),
        projects: [Project],
        currentDB: String,
        savedCustom: [String]
    ) -> [DiscoveredDatabase] {
        let fm = FileManager.default
        var results: [DiscoveredDatabase] = []
        var seen = Set<String>()

        func appendCandidate(path rawPath: String, label: String, source: String, allowMissing: Bool) {
            let normalized = AIBoardPaths.standardize(rawPath).path
            guard seen.insert(normalized).inserted else { return }
            let exists = fm.fileExists(atPath: normalized)
            if !exists {
                if allowMissing {
                    results.append(DiscoveredDatabase(path: normalized, label: label, source: source,
                                                      exists: false, pipes: 0, tasks: 0, attention: 0))
                }
                return
            }
            if let probe = probeDatabase(at: normalized) {
                results.append(DiscoveredDatabase(path: normalized, label: label, source: source,
                                                  exists: true, pipes: probe.pipes, tasks: probe.tasks, attention: probe.attention))
            } else if allowMissing {
                results.append(DiscoveredDatabase(path: normalized, label: label, source: source,
                                                  exists: true, pipes: 0, tasks: 0, attention: 0))
            }
        }

        appendCandidate(path: paths.tasksDB.path, label: paths.tasksDB.lastPathComponent, source: "AI Board", allowMissing: true)
        appendCandidate(path: AIBoardPaths.legacyToolbeltHome.appending(path: "tasks.db").path, label: "tasks.db", source: "Legacy Toolbelt", allowMissing: false)
        appendCandidate(path: AIBoardPaths.legacyToolbeltHome.appending(path: "pipes.db").path, label: "pipes.db", source: "Legacy Toolbelt", allowMissing: false)
        appendCandidate(path: AIBoardPaths.legacyXDGHome.appending(path: "tasks.db").path, label: "tasks.db", source: "Legacy XDG", allowMissing: false)

        for project in projects where project.available {
            guard let projectPath = project.path else { continue }
            for rel in [".ai-board/tasks.db", "tasks.db"] {
                appendCandidate(path: projectPath + "/" + rel, label: "\(project.name)/\(rel)", source: "Project", allowMissing: false)
            }
        }
        for custom in savedCustom {
            let url = AIBoardPaths.standardize(custom)
            appendCandidate(path: url.path, label: url.lastPathComponent, source: "Custom", allowMissing: false)
        }
        let currentURL = AIBoardPaths.standardize(currentDB)
        appendCandidate(path: currentURL.path, label: currentURL.lastPathComponent, source: "Active", allowMissing: true)
        return results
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

    /// Safely copies legacy databases (`tasks.db` and `board.db`) from `~/.toolbelt/ai-board/`
    /// into `~/.ai-board/` via SQLite Online Backup API + integrity verification (never deletes source).
    public func importLegacyDatabases(
        from legacyDir: URL = AIBoardPaths.legacyToolbeltHome,
        overwrite: Bool = false
    ) throws -> [String: Any] {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.home, withIntermediateDirectories: true)
        _ = chmod(paths.home.path, 0o700)

        var imported: [String] = []
        var skipped: [String] = []

        for (fileName, targetURL) in [("tasks.db", paths.tasksDB), ("board.db", paths.tacticalDB)] {
            let sourceURL = legacyDir.appending(path: fileName)
            guard fm.fileExists(atPath: sourceURL.path) else { continue }
            if fm.fileExists(atPath: targetURL.path) && !overwrite {
                skipped.append(fileName)
                continue
            }
            try SQLiteConnection.safeBackup(from: sourceURL.path, to: targetURL.path)
            imported.append(fileName)
        }
        if !imported.isEmpty {
            AIBoardIPC.postBoardChanged()
        }
        return [
            "source": legacyDir.path,
            "destination": paths.home.path,
            "imported": imported,
            "skipped": skipped
        ]
    }
}
