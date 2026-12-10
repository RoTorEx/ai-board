import Foundation

/// Event-driven live worker visibility service (`agent pulse` & `agent peek`).
/// Fast-path fail-open hook ingestion + on-read incremental journal tail refresh.
public final class WorkerTelemetryService: @unchecked Sendable {
    public let paths: AIBoardPaths

    public init(paths: AIBoardPaths = AIBoardPaths()) {
        self.paths = paths
    }

    @discardableResult
    public func attachJournalPath(
        db: SQLiteConnection,
        memberID: String,
        sessionID: String,
        vendor: String? = nil,
        explicitJournal: String? = nil,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let resolved = JournalParser.validRegularFile(explicitJournal)?.path
            ?? JournalParser.resolveJournalPath(sessionID: sessionID, vendor: vendor, home: home)
        guard let resolved else { return nil }
        do {
            try PipeStore.ensureTelemetrySchema(db)
            try db.transaction(write: true) {
                try db.run("UPDATE pipe_members SET journal_path=? WHERE id=?", [.text(resolved), .text(memberID)])
            }
            return resolved
        } catch {
            return nil
        }
    }

    /// Ultra-fast fail-open hook ingestion. Never creates a missing DB and performs zero writes for non-board sessions.
    public func pulse(
        sessionID rawSessionID: String,
        event: PulseEventKind,
        tool: String? = nil,
        status: String? = nil,
        journal: String? = nil,
        callID: String? = nil,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String: Any] {
        let sessionID = rawSessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sessionID.isEmpty else { return ["matched": false] }
        guard let db = SQLiteConnection.openExistingFast(path: paths.tasksDB.path, busyTimeoutMs: 500) else {
            return ["matched": false]
        }

        do {
            guard let memberID = try? db.scalarText(
                "SELECT id FROM pipe_members WHERE session_id=? AND detached_at IS NULL LIMIT 1",
                [.text(sessionID)]
            ) else {
                return ["matched": false]
            }

            try db.execute("PRAGMA foreign_keys=ON")
            try PipeStore.ensureTelemetrySchema(db)

            guard let member = try db.query(
                """
                SELECT id, pipe_id, vendor, session_name, session_id, journal_path, live_state,
                       active_tool, last_activity_at, COALESCE(last_journal_offset, 0)
                FROM pipe_members WHERE id=? AND detached_at IS NULL
                """,
                [.text(memberID)],
                map: {
                    (
                        id: $0.string(0), pipeID: $0.string(1), vendor: $0.string(2),
                        sessionName: $0.string(3), sessionID: $0.string(4),
                        journalPath: $0.text(5), liveState: WorkerLiveState(raw: $0.text(6)),
                        activeTool: $0.text(7), lastActivityAt: $0.text(8), lastOffset: $0.int(9)
                    )
                }
            ).first else {
                return ["matched": false]
            }

            let taskID = try db.scalarInt(
                "SELECT id FROM pipe_tasks WHERE member_id=? AND status='running' LIMIT 1",
                [.text(member.id)]
            )
            let explicitURL = JournalParser.validRegularFile(journal)
            // Keep hot-path pulse strictly O(1) without recursive home-directory scans.
            // Journal discovery runs on bind and on-demand peek (or when --journal is passed).
            let journalPath = explicitURL?.path ?? member.journalPath

            let startOffset = (explicitURL != nil && explicitURL?.path != member.journalPath) ? 0 : member.lastOffset

            // Read journal delta strictly OUTSIDE any write transaction.
            let (parsed, newOffset, _, _) = readJournal(path: journalPath, vendor: member.vendor, offset: startOffset)
            let now = AIBoardTime.utcStamp()
            var pendingEvents = parsed?.events ?? []

            let newState: WorkerLiveState
            let newActiveTool: String?

            switch event {
            case .preTool:
                let clipped = DomainValidation.clipText(tool ?? "tool", maxChars: TelemetryLimits.maxActiveToolChars)
                let finalTool = clipped.isEmpty ? "tool" : clipped
                newState = .runningTool
                newActiveTool = finalTool
                let anchor = try pulseAnchor(db: db, memberID: member.id, kind: "tool_start", summary: finalTool,
                                             currentState: member.liveState, expectedState: .runningTool, callID: callID)
                if !pendingEvents.contains(where: { $0.kind == "tool_start" && $0.summary == finalTool }) {
                    pendingEvents.append(ParsedJournalEvent(
                        kind: "tool_start",
                        summary: DomainValidation.clipText(finalTool, maxChars: TelemetryLimits.maxThoughtSummaryChars),
                        sourceHash: AIBoardHash.sha256Hex(["pulse", "tool_start", anchor, finalTool]),
                        createdAt: now
                    ))
                }

            case .postTool:
                let baseTool = DomainValidation.clipText(tool ?? member.activeTool ?? "tool", maxChars: TelemetryLimits.maxActiveToolChars)
                let cleanBase = baseTool.isEmpty ? "tool" : baseTool
                let statusLabel = (status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "error") ? "error" : "ok"
                let summary = DomainValidation.clipText("\(cleanBase) (\(statusLabel))", maxChars: TelemetryLimits.maxThoughtSummaryChars)
                newState = .thinking
                newActiveTool = nil
                let anchor = try pulseAnchor(db: db, memberID: member.id, kind: "tool_done", summary: summary,
                                             currentState: member.liveState, expectedState: .thinking, callID: callID)
                let generic = "tool (\(statusLabel))"
                if let idx = pendingEvents.firstIndex(where: { $0.kind == "tool_done" && ($0.summary == summary || $0.summary == generic) }) {
                    let prev = pendingEvents[idx]
                    pendingEvents[idx] = ParsedJournalEvent(kind: "tool_done", summary: summary, sourceHash: prev.sourceHash, createdAt: prev.createdAt)
                } else {
                    pendingEvents.append(ParsedJournalEvent(
                        kind: "tool_done",
                        summary: summary,
                        sourceHash: AIBoardHash.sha256Hex(["pulse", "tool_done", anchor, summary]),
                        createdAt: now
                    ))
                }

            case .stop:
                newState = .idle
                newActiveTool = nil
            }

            let inserted: Int = try db.transaction(write: true) {
                let count = try insertThoughts(db: db, memberID: member.id, taskID: taskID, events: pendingEvents, defaultTimestamp: now)
                try db.run(
                    """
                    UPDATE pipe_members
                    SET journal_path=?, live_state=?, active_tool=?, last_activity_at=?, last_journal_offset=?
                    WHERE id=?
                    """,
                    [
                        journalPath.map(SQLValue.text) ?? .null,
                        .text(newState.rawValue),
                        newActiveTool.map(SQLValue.text) ?? .null,
                        .text(now),
                        .integer(newOffset),
                        .text(member.id)
                    ]
                )
                return count
            }

            AIBoardIPC.postBoardChanged()
            return [
                "matched": true,
                "member_id": member.id,
                "live_state": newState.rawValue,
                "active_tool": newActiveTool as Any,
                "inserted": inserted
            ]
        } catch {
            return ["matched": false, "skipped": true]
        }
    }

    public func peek(
        db: SQLiteConnection,
        target: String,
        after: Int = 0,
        limit: Int = 10,
        scope: AgentBindingScope? = nil,
        now: Date = Date(),
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> WorkerTelemetrySnapshot {
        try DomainValidation.validatePage(after: after, limit: limit)
        try PipeStore.ensureTelemetrySchema(db)
        let member = try resolveTargetMember(db: db, target: target, scope: scope)
        let taskID = try db.scalarInt(
            "SELECT id FROM pipe_tasks WHERE member_id=? AND status='running' LIMIT 1",
            [.text(member.id)]
        )

        let journalPath = member.journalPath
            ?? JournalParser.resolveJournalPath(sessionID: member.sessionID, vendor: member.vendor, home: home)

        let (parsed, newOffset, mtime, readAny) = readJournal(path: journalPath, vendor: member.vendor, offset: member.lastOffset)

        var liveState = member.liveState
        var activeTool = member.activeTool
        var lastActivityAt = member.lastActivityAt
        var pendingTools: [String] = []

        if let parsed {
            pendingTools = parsed.pendingTools
            let nowStamp = AIBoardTime.utcStamp(now)
            if readAny && (parsed.liveState != nil || liveState == .unknown) {
                if let pState = parsed.liveState {
                    liveState = pState
                    activeTool = parsed.activeTool
                }
                lastActivityAt = parsed.lastTimestamp ?? mtime.map { AIBoardTime.utcStamp($0) } ?? nowStamp
            }
            try? db.transaction(write: true) {
                if !parsed.events.isEmpty {
                    _ = try insertThoughts(db: db, memberID: member.id, taskID: taskID, events: parsed.events, defaultTimestamp: nowStamp)
                }
                try db.run(
                    """
                    UPDATE pipe_members
                    SET journal_path=?, live_state=?, active_tool=?, last_activity_at=?, last_journal_offset=?
                    WHERE id=?
                    """,
                    [
                        journalPath.map(SQLValue.text) ?? .null,
                        .text(liveState.rawValue),
                        activeTool.map(SQLValue.text) ?? .null,
                        lastActivityAt.map(SQLValue.text) ?? .null,
                        .integer(newOffset),
                        .text(member.id)
                    ]
                )
            }
        } else if let journalPath, member.journalPath == nil {
            _ = try? db.transaction(write: true) {
                try db.run("UPDATE pipe_members SET journal_path=? WHERE id=?", [.text(journalPath), .text(member.id)])
            }
        }

        if lastActivityAt == nil, let mtime {
            lastActivityAt = AIBoardTime.utcStamp(mtime)
        }

        let thoughts = try db.query(
            """
            SELECT id, task_id, kind, summary, created_at FROM worker_thoughts
            WHERE member_id=? AND id>? ORDER BY id ASC LIMIT ?
            """,
            [.text(member.id), .integer(after), .integer(limit)]
        ) { row in
            let rawAt = row.string(4)
            return WorkerThought(
                id: row.int(0), taskId: row.optionalInt(1), kind: row.string(2),
                summary: row.string(3), createdAt: AIBoardTime.parseISO8601(rawAt), createdAtRaw: rawAt
            )
        }

        let latestCursor = thoughts.last?.id ?? after
        let seconds = secondsSince(lastActivityAt, now: now)
        let verdict = computeVerdict(liveState: liveState, pendingTools: pendingTools, secondsSinceUpdate: seconds)

        return WorkerTelemetrySnapshot(
            memberID: member.id,
            pipeID: member.pipeID,
            sessionID: member.sessionID,
            vendor: member.vendor,
            sessionName: member.sessionName,
            taskID: taskID,
            verdict: verdict,
            liveState: liveState,
            activeTool: activeTool,
            lastActivityAt: lastActivityAt,
            secondsSinceUpdate: seconds,
            latestCursor: latestCursor,
            thoughts: thoughts
        )
    }

    public func pipeWorkerSummaries(db: SQLiteConnection, pipeID: String, now: Date = Date()) throws -> [WorkerSummary] {
        guard try db.tableExists("pipe_members") else { return [] }
        let cols = try db.tableColumns("pipe_members")
        let hasLive = cols.contains("live_state") && cols.contains("active_tool") && cols.contains("last_activity_at")
        let selectLive = hasLive ? "m.live_state, m.active_tool, m.last_activity_at" : "NULL, NULL, NULL"
        return try db.query(
            """
            SELECT m.id, m.vendor, m.session_name, m.session_id, \(selectLive),
                   (SELECT t.id FROM pipe_tasks t WHERE t.member_id=m.id AND t.status='running' LIMIT 1)
            FROM pipe_members m WHERE m.pipe_id=? AND m.detached_at IS NULL ORDER BY m.attached_at, m.id
            """,
            [.text(pipeID)]
        ) { row in
            let state = WorkerLiveState(raw: row.text(4))
            let lastAt = row.text(6)
            let secs = secondsSince(lastAt, now: now)
            return WorkerSummary(
                memberID: row.string(0), vendor: row.string(1), sessionName: row.string(2),
                sessionID: row.string(3), taskID: row.optionalInt(7), liveState: state,
                activeTool: row.text(5), lastActivityAt: lastAt,
                verdict: computeVerdict(liveState: state, pendingTools: [], secondsSinceUpdate: secs)
            )
        }
    }

    public func memberLiveFields(db: SQLiteConnection, memberID: String?) -> (liveState: WorkerLiveState, activeTool: String?, lastActivityAt: String?) {
        guard let memberID,
              let cols = try? db.tableColumns("pipe_members"),
              cols.contains("live_state"), cols.contains("active_tool"), cols.contains("last_activity_at"),
              let row = try? db.query(
                  "SELECT live_state, active_tool, last_activity_at FROM pipe_members WHERE id=?",
                  [.text(memberID)],
                  map: { (WorkerLiveState(raw: $0.text(0)), $0.text(1), $0.text(2)) }
              ).first else {
            return (.unknown, nil, nil)
        }
        return row
    }

    // MARK: - Helpers

    private struct MemberLookupRow {
        let id: String
        let pipeID: String
        let pipeProject: String
        let vendor: String
        let sessionName: String
        let sessionID: String
        let journalPath: String?
        let liveState: WorkerLiveState
        let activeTool: String?
        let lastActivityAt: String?
        let lastOffset: Int
    }

    private func resolveTargetMember(db: SQLiteConnection, target rawTarget: String, scope: AgentBindingScope?) throws -> MemberLookupRow {
        let target = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            throw BoardError(message: "provide a member ID, session ID, or task ID to peek")
        }
        guard try db.tableExists("pipe_members") else {
            throw BoardError(message: "no named workers exist in this database")
        }

        let selectPrefix = """
            SELECT m.id, m.pipe_id, p.project, m.vendor, m.session_name, m.session_id,
                   m.journal_path, m.live_state, m.active_tool, m.last_activity_at, COALESCE(m.last_journal_offset, 0)
            FROM pipe_members m JOIN pipes p ON p.id=m.pipe_id
            """

        func mapRow(_ r: SQLiteRow) -> MemberLookupRow {
            MemberLookupRow(
                id: r.string(0), pipeID: r.string(1), pipeProject: r.string(2),
                vendor: r.string(3), sessionName: r.string(4), sessionID: r.string(5),
                journalPath: r.text(6), liveState: WorkerLiveState(raw: r.text(7)),
                activeTool: r.text(8), lastActivityAt: r.text(9), lastOffset: r.int(10)
            )
        }

        var member: MemberLookupRow?

        if target.hasPrefix("M-") {
            member = try db.query("\(selectPrefix) WHERE m.id=?", [.text(target)], map: mapRow).first
        } else if DomainValidation.isSessionHandle(target) {
            if try db.tableExists("agent_bindings"),
               let raw = try db.scalarText("SELECT scope FROM agent_bindings WHERE session=?", [.text(target)]),
               let data = raw.data(using: .utf8),
               let bound = try? JSONDecoder().decode(AgentBindingScope.self, from: data),
               let workerID = bound.worker, workerID.hasPrefix("M-") {
                member = try db.query("\(selectPrefix) WHERE m.id=?", [.text(workerID)], map: mapRow).first
            }
        } else if let taskID = Int(target), target.allSatisfy(\.isNumber) {
            guard let taskInfo = try db.query(
                "SELECT t.member_id, t.pipe_id, p.project FROM pipe_tasks t JOIN pipes p ON p.id=t.pipe_id WHERE t.id=?",
                [.integer(taskID)],
                map: { ($0.text(0), $0.string(1), $0.string(2)) }
            ).first else {
                throw BoardError(message: "unknown task #\(taskID)")
            }
            if let scope {
                if taskInfo.2 != scope.project || (scope.pipe != nil && taskInfo.1 != scope.pipe) {
                    throw BoardError(message: "that task is outside this agent binding")
                }
            }
            guard let mID = taskInfo.0 else {
                throw BoardError(message: "task #\(taskID) is not assigned to a named worker")
            }
            member = try db.query("\(selectPrefix) WHERE m.id=?", [.text(mID)], map: mapRow).first
        } else {
            var clauses = ["m.session_id=? AND m.detached_at IS NULL"]
            var params: [SQLValue] = [.text(target)]
            if let scope {
                clauses.append("p.project=?")
                params.append(.text(scope.project))
                if let p = scope.pipe {
                    clauses.append("m.pipe_id=?")
                    params.append(.text(p))
                }
            }
            member = try db.query(
                "\(selectPrefix) WHERE \(clauses.joined(separator: " AND ")) ORDER BY m.attached_at DESC LIMIT 1",
                params,
                map: mapRow
            ).first
        }

        guard let member else {
            throw BoardError(message: "unknown worker target '\(target)'")
        }
        if let scope {
            if member.pipeProject != scope.project || (scope.pipe != nil && member.pipeID != scope.pipe) {
                throw BoardError(message: "that worker is outside this agent binding")
            }
        }
        return member
    }

    private func readJournal(path: String?, vendor: String?, offset: Int) -> (JournalParseResult?, Int, Date?, Bool) {
        guard let url = JournalParser.validRegularFile(path) else {
            return (nil, offset, nil, false)
        }
        let delta = JournalParser.readDelta(path: url, offset: offset)
        guard delta.readAnything else {
            return (nil, delta.newOffset, delta.mtime, false)
        }
        let client = JournalParser.detectClient(path: url, vendor: vendor)
        return (JournalParser.parseLines(delta.lines, client: client), delta.newOffset, delta.mtime, true)
    }

    private func pulseAnchor(
        db: SQLiteConnection,
        memberID: String,
        kind: String,
        summary: String,
        currentState: WorkerLiveState,
        expectedState: WorkerLiveState,
        callID: String?
    ) throws -> String {
        if let callID, !callID.isEmpty { return "call:\(callID)" }
        let latest = try db.query(
            "SELECT id, kind, summary FROM worker_thoughts WHERE member_id=? ORDER BY id DESC LIMIT 1",
            [.text(memberID)]
        ) { ($0.int(0), $0.string(1), $0.string(2)) }.first
        if let latest, latest.1 == kind && latest.2 == summary && currentState == expectedState {
            return "dup:\(latest.0)"
        }
        return "seq:\((latest?.0 ?? 0) + 1)"
    }

    private func insertThoughts(
        db: SQLiteConnection,
        memberID: String,
        taskID: Int?,
        events: [ParsedJournalEvent],
        defaultTimestamp: String
    ) throws -> Int {
        var inserted = 0
        for ev in events {
            let changed = try db.run(
                """
                INSERT OR IGNORE INTO worker_thoughts(member_id, task_id, kind, summary, created_at, source_hash)
                VALUES (?,?,?,?,?,?)
                """,
                [
                    .text(memberID), taskID.map(SQLValue.integer) ?? .null,
                    .text(ev.kind), .text(ev.summary),
                    .text(ev.createdAt ?? defaultTimestamp), .text(ev.sourceHash)
                ]
            )
            inserted += changed
        }
        if inserted > 0 {
            try db.run(
                """
                DELETE FROM worker_thoughts
                WHERE member_id=? AND id NOT IN (
                    SELECT id FROM worker_thoughts WHERE member_id=? ORDER BY id DESC LIMIT ?
                )
                """,
                [.text(memberID), .text(memberID), .integer(TelemetryLimits.maxThoughtsPerMember)]
            )
        }
        return inserted
    }

    private func secondsSince(_ raw: String?, now: Date) -> Int? {
        guard let date = AIBoardTime.parseISO8601(raw) else { return nil }
        return max(0, Int(now.timeIntervalSince(date)))
    }

    private func computeVerdict(liveState: WorkerLiveState, pendingTools: [String], secondsSinceUpdate: Int?) -> WorkerVerdict {
        if !pendingTools.isEmpty { return .busy }
        if liveState == .runningTool || liveState == .thinking { return .busy }
        if liveState == .idle { return .idle }
        if let secondsSinceUpdate, secondsSinceUpdate <= 30 { return .busy }
        return .unknown
    }
}
