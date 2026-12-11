import Foundation

/// Event-driven worker liveness & incremental thought-feed service built on `board.db` (`members`, `tasks`, `worker_thoughts`).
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
        vendor: String,
        explicitJournal: String? = nil,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let resolved = JournalParser.validRegularFile(explicitJournal)?.path
            ?? JournalParser.resolveJournalPath(sessionID: sessionID, vendor: vendor, home: home)
        guard let resolved else { return nil }
        do {
            try db.transaction(write: true) {
                try db.run("UPDATE members SET journal_path=? WHERE id=?", [.text(resolved), .text(memberID)])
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
        guard let db = SQLiteConnection.openExistingFast(path: paths.boardDB.path, busyTimeoutMs: 500) else {
            return ["matched": false]
        }

        do {
            guard let member = try db.query(
                """
                SELECT id, stream_id, vendor, session_name, session_id, journal_path, live_state,
                       active_tool, last_activity_at, COALESCE(last_journal_offset, 0)
                FROM members WHERE session_id=? AND detached_at IS NULL LIMIT 1
                """,
                [.text(sessionID)],
                map: {
                    (
                        id: $0.string(0), streamID: $0.string(1), vendor: $0.string(2),
                        sessionName: $0.string(3), sessionID: $0.string(4),
                        journalPath: $0.text(5), liveState: WorkerLiveState(raw: $0.text(6)),
                        activeTool: $0.text(7), lastActivityAt: $0.text(8), lastOffset: $0.int(9)
                    )
                }
            ).first else {
                return ["matched": false]
            }

            try db.execute("PRAGMA foreign_keys=ON")
            let taskID = try db.scalarText(
                "SELECT id FROM tasks WHERE member_id=? AND status='running' LIMIT 1",
                [.text(member.id)]
            )
            let explicitURL = JournalParser.validRegularFile(journal)
            // Keep hot-path pulse strictly O(1) without recursive home-directory scans.
            let journalPath = explicitURL?.path ?? member.journalPath
            let startOffset = (explicitURL != nil && explicitURL?.path != member.journalPath) ? 0 : member.lastOffset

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
                let clipped = DomainValidation.clipText(tool ?? member.activeTool ?? "tool", maxChars: TelemetryLimits.maxActiveToolChars)
                let finalTool = clipped.isEmpty ? "tool" : clipped
                let cleanStatus = DomainValidation.clipText(status ?? "ok", maxChars: 24)
                let summary = DomainValidation.clipText("\(finalTool) (\(cleanStatus.isEmpty ? "ok" : cleanStatus))",
                                                        maxChars: TelemetryLimits.maxThoughtSummaryChars)
                newState = .thinking
                newActiveTool = nil
                let anchor = try pulseAnchor(db: db, memberID: member.id, kind: "tool_done", summary: summary,
                                             currentState: member.liveState, expectedState: .thinking, callID: callID)
                let pulseEvent = ParsedJournalEvent(
                    kind: "tool_done",
                    summary: summary,
                    sourceHash: AIBoardHash.sha256Hex(["pulse", "tool_done", anchor, summary]),
                    createdAt: now
                )
                if let idx = pendingEvents.firstIndex(where: { $0.kind == "tool_done" }) {
                    pendingEvents[idx] = pulseEvent
                } else {
                    pendingEvents.append(pulseEvent)
                }

            case .stop:
                newState = .idle
                newActiveTool = nil
            }

            let inserted: Int = try db.transaction(write: true) {
                let count = try insertThoughts(db: db, memberID: member.id, taskID: taskID, events: pendingEvents)
                try db.run(
                    """
                    UPDATE members
                    SET journal_path=COALESCE(?, journal_path),
                        live_state=?, active_tool=?, last_activity_at=?, last_journal_offset=?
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
                "active_tool": newActiveTool ?? NSNull(),
                "inserted": inserted
            ]
        } catch {
            return ["matched": false]
        }
    }

    public func peek(
        db: SQLiteConnection,
        target: String,
        after: Int = 0,
        limit: Int = 10,
        scope: AgentBindingScope? = nil,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = Date()
    ) throws -> WorkerTelemetrySnapshot {
        try DomainValidation.validatePage(after: after, limit: limit)
        let member = try resolveMember(db: db, target: target, scope: scope)
        let runningRow = try db.query(
            "SELECT id, seq FROM tasks WHERE member_id=? AND status='running' LIMIT 1",
            [.text(member.id)],
            map: { ($0.string(0), $0.int(1)) }
        ).first

        let journalPath = member.journalPath
            ?? JournalParser.resolveJournalPath(sessionID: member.sessionID, vendor: member.vendor, home: home)
        let (parsed, newOffset, mtime, sizeChanged) = readJournal(path: journalPath, vendor: member.vendor, offset: member.lastOffset)

        var liveState = member.liveState
        var activeTool = member.activeTool
        var lastActivityAt = member.lastActivityAt
        let pendingTools = parsed?.pendingTools ?? []

        if let parsed, sizeChanged {
            let ts = parsed.lastTimestamp ?? mtime.map { AIBoardTime.utcStamp($0) } ?? AIBoardTime.utcStamp(now)
            if !parsed.pendingTools.isEmpty {
                liveState = .runningTool
                activeTool = DomainValidation.clipText(parsed.pendingTools.last, maxChars: TelemetryLimits.maxActiveToolChars)
            } else if parsed.turnComplete {
                liveState = .idle
                activeTool = nil
            } else if parsed.events.contains(where: { $0.kind == "thinking" || $0.kind == "tool_done" }) {
                liveState = .thinking
                activeTool = nil
            } else if parsed.events.contains(where: { $0.kind == "assistant_note" }) {
                liveState = .idle
                activeTool = nil
            }
            if lastActivityAt == nil || ts >= (lastActivityAt ?? "") {
                lastActivityAt = ts
            }

            try db.transaction(write: true) {
                _ = try insertThoughts(db: db, memberID: member.id, taskID: runningRow?.0, events: parsed.events)
                try db.run(
                    """
                    UPDATE members
                    SET journal_path=COALESCE(?, journal_path),
                        live_state=?, active_tool=?, last_activity_at=?, last_journal_offset=?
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
                try db.run("UPDATE members SET journal_path=? WHERE id=?", [.text(journalPath), .text(member.id)])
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
                id: row.int(0), taskId: row.text(1), kind: row.string(2),
                summary: row.string(3), createdAt: AIBoardTime.parseISO8601(rawAt), createdAtRaw: rawAt
            )
        }

        let latestCursor = thoughts.last?.id ?? after
        let seconds = secondsSince(lastActivityAt, now: now)
        let verdict = computeVerdict(liveState: liveState, pendingTools: pendingTools, secondsSinceUpdate: seconds)

        return WorkerTelemetrySnapshot(
            memberID: member.id,
            streamID: member.streamID,
            sessionID: member.sessionID,
            vendor: member.vendor,
            sessionName: member.sessionName,
            taskID: runningRow?.0,
            taskSeq: runningRow?.1,
            verdict: verdict,
            liveState: liveState,
            activeTool: activeTool,
            lastActivityAt: lastActivityAt,
            secondsSinceUpdate: seconds,
            latestCursor: latestCursor,
            thoughts: thoughts
        )
    }

    public func streamWorkerSummaries(db: SQLiteConnection, streamID: String, now: Date = Date()) throws -> [WorkerSummary] {
        try db.query(
            """
            SELECT m.id, m.vendor, m.session_name, m.session_id, m.live_state, m.active_tool, m.last_activity_at,
                   (SELECT t.id FROM tasks t WHERE t.member_id=m.id AND t.status='running' LIMIT 1),
                   (SELECT t.seq FROM tasks t WHERE t.member_id=m.id AND t.status='running' LIMIT 1)
            FROM members m WHERE m.stream_id=? AND m.detached_at IS NULL ORDER BY m.attached_at, m.id
            """,
            [.text(streamID)]
        ) { row in
            let state = WorkerLiveState(raw: row.text(4))
            let lastAt = row.text(6)
            let secs = secondsSince(lastAt, now: now)
            return WorkerSummary(
                memberID: row.string(0), vendor: row.string(1), sessionName: row.string(2),
                sessionID: row.string(3), taskID: row.text(7), taskSeq: row.optionalInt(8), liveState: state,
                activeTool: row.text(5), lastActivityAt: lastAt,
                verdict: computeVerdict(liveState: state, pendingTools: [], secondsSinceUpdate: secs)
            )
        }
    }

    public func memberLiveFields(db: SQLiteConnection, memberID: String?) -> (liveState: WorkerLiveState, activeTool: String?, lastActivityAt: String?) {
        guard let memberID,
              let row = try? db.query(
                  "SELECT live_state, active_tool, last_activity_at FROM members WHERE id=?",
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
        let streamID: String
        let projectID: String
        let vendor: String
        let sessionName: String
        let sessionID: String
        let journalPath: String?
        let liveState: WorkerLiveState
        let activeTool: String?
        let lastActivityAt: String?
        let lastOffset: Int
    }

    private func resolveMember(db: SQLiteConnection, target rawTarget: String, scope: AgentBindingScope?) throws -> MemberLookupRow {
        let target = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { throw BoardError(message: "provide a member UUID, session UUID, external session ID, or task ID/#number") }

        let selectPrefix = """
            SELECT m.id, m.stream_id, s.project_id, m.vendor, m.session_name, m.session_id,
                   m.journal_path, m.live_state, m.active_tool, m.last_activity_at, COALESCE(m.last_journal_offset, 0)
            FROM members m JOIN streams s ON s.id=m.stream_id
            """
        let mapRow: (SQLiteRow) -> MemberLookupRow = {
            MemberLookupRow(
                id: $0.string(0), streamID: $0.string(1), projectID: $0.string(2),
                vendor: $0.string(3), sessionName: $0.string(4), sessionID: $0.string(5),
                journalPath: $0.text(6), liveState: WorkerLiveState(raw: $0.text(7)),
                activeTool: $0.text(8), lastActivityAt: $0.text(9), lastOffset: $0.int(10)
            )
        }

        var member: MemberLookupRow?

        // 1. Direct member UUID lookup
        if UUIDv7.isUUID(target) {
            member = try db.query("\(selectPrefix) WHERE m.id=?", [.text(target.lowercased())], map: mapRow).first
        }
        // 2. Agent binding session UUID lookup
        if member == nil && UUIDv7.isUUID(target),
           let raw = try db.scalarText("SELECT scope FROM agent_bindings WHERE session=?", [.text(target.lowercased())]),
           let data = raw.data(using: .utf8),
           let bound = try? JSONDecoder().decode(AgentBindingScope.self, from: data),
           let mID = bound.memberID {
            member = try db.query("\(selectPrefix) WHERE m.id=?", [.text(mID)], map: mapRow).first
        }
        // 3. Task UUID or per-project #seq lookup
        if member == nil {
            let trimmedNum = target.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            if UUIDv7.isUUID(target) || (Int(trimmedNum).map({ $0 > 0 }) ?? false) {
                let taskInfo: (memberID: String?, streamID: String?, projectID: String)?
                if UUIDv7.isUUID(target) {
                    taskInfo = try db.query(
                        "SELECT member_id, stream_id, project_id FROM tasks WHERE id=?",
                        [.text(target.lowercased())],
                        map: { ($0.text(0), $0.text(1), $0.string(2)) }
                    ).first
                } else if let seq = Int(trimmedNum), let scope {
                    taskInfo = try db.query(
                        "SELECT member_id, stream_id, project_id FROM tasks WHERE project_id=? AND seq=?",
                        [.text(scope.projectID), .integer(seq)],
                        map: { ($0.text(0), $0.text(1), $0.string(2)) }
                    ).first
                } else {
                    taskInfo = nil
                }
                if let taskInfo {
                    if let scope, taskInfo.projectID != scope.projectID || (scope.streamID != nil && taskInfo.streamID != scope.streamID) {
                        throw BoardError(message: "that task is outside this agent binding")
                    }
                    guard let mID = taskInfo.memberID else {
                        throw BoardError(message: "task '\(target)' is not assigned to a worker")
                    }
                    member = try db.query("\(selectPrefix) WHERE m.id=?", [.text(mID)], map: mapRow).first
                }
            }
        }
        // 4. External client session_id lookup
        if member == nil {
            var clauses = ["m.session_id=? AND m.detached_at IS NULL"]
            var params: [SQLValue] = [.text(target)]
            if let scope {
                clauses.append("s.project_id=?")
                params.append(.text(scope.projectID))
                if let s = scope.streamID {
                    clauses.append("m.stream_id=?")
                    params.append(.text(s))
                }
            }
            member = try db.query(
                "\(selectPrefix) WHERE \(clauses.joined(separator: " AND ")) ORDER BY m.attached_at DESC LIMIT 1",
                params,
                map: mapRow
            ).first
        }

        guard let member else {
            throw BoardError(message: "unknown worker '\(target)'")
        }
        if let scope {
            if member.projectID != scope.projectID || (scope.streamID != nil && member.streamID != scope.streamID) {
                throw BoardError(message: "that worker is outside this agent binding")
            }
        }
        return member
    }

    private func readJournal(path: String?, vendor: String, offset: Int) -> (parsed: JournalParseResult?, newOffset: Int, mtime: Date?, changed: Bool) {
        guard let path, let url = JournalParser.validRegularFile(path) else {
            return (nil, offset, nil, false)
        }
        let delta = JournalParser.readDelta(path: url, offset: offset)
        guard delta.readAnything else {
            return (nil, delta.newOffset, delta.mtime, false)
        }
        let client = JournalParser.detectClient(path: url, vendor: vendor)
        let result = JournalParser.parseLines(delta.lines, client: client)
        return (result, delta.newOffset, delta.mtime, delta.newOffset != offset || !result.events.isEmpty)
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
        if let callID, !callID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "call:\(callID.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        let last = try db.query(
            "SELECT id, kind, summary FROM worker_thoughts WHERE member_id=? ORDER BY id DESC LIMIT 1",
            [.text(memberID)],
            map: { ($0.int(0), $0.string(1), $0.string(2)) }
        ).first
        if let last, currentState == expectedState, last.1 == kind, last.2 == summary {
            return "repeat:\(last.0)"
        }
        return "step:\(last?.0 ?? 0)"
    }

    private func insertThoughts(db: SQLiteConnection, memberID: String, taskID: String?, events: [ParsedJournalEvent]) throws -> Int {
        guard !events.isEmpty else { return 0 }
        var inserted = 0
        for ev in events {
            let summary = DomainValidation.clipText(ev.summary, maxChars: TelemetryLimits.maxThoughtSummaryChars)
            guard !summary.isEmpty else { continue }
            let changed = try db.run(
                """
                INSERT OR IGNORE INTO worker_thoughts(member_id, task_id, kind, summary, created_at, source_hash)
                VALUES (?,?,?,?,?,?)
                """,
                [
                    .text(memberID), taskID.map(SQLValue.text) ?? .null,
                    .text(ev.kind), .text(summary), .text(ev.createdAt ?? AIBoardTime.utcStamp()), .text(ev.sourceHash)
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

    private func secondsSince(_ rawStamp: String?, now: Date) -> Int? {
        guard let date = AIBoardTime.parseISO8601(rawStamp) else { return nil }
        return max(0, Int(now.timeIntervalSince(date)))
    }

    private func computeVerdict(liveState: WorkerLiveState, pendingTools: [String], secondsSinceUpdate: Int?) -> WorkerVerdict {
        if !pendingTools.isEmpty || liveState == .runningTool { return .busy }
        if liveState == .thinking {
            if let s = secondsSinceUpdate, s > 180 { return .unknown }
            return .busy
        }
        if liveState == .idle { return .idle }
        return .unknown
    }
}
