@testable import AIBoardCore
import Foundation
import XCTest

final class WorkerTelemetryTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "aiboard-telemetry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testV022MigrationPreservesRowsAndForeignKeys() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = AIBoardPaths(home: tmp)

        let v022Schema: [String] = [
            PipeStore.fullSchema[0],
            PipeStore.taskSchema(table: "pipe_tasks")
        ] + PipeStore.taskObjects + [
            PipeStore.fullSchema.first { $0.contains("CREATE TABLE pipe_reports") }!,
            """
            CREATE TABLE IF NOT EXISTS pipe_members (
                id TEXT PRIMARY KEY NOT NULL, pipe_id TEXT NOT NULL REFERENCES pipes(id),
                vendor TEXT NOT NULL COLLATE NOCASE, session_name TEXT NOT NULL, session_id TEXT NOT NULL,
                attached_at TEXT NOT NULL, detached_at TEXT, wait_id TEXT, waiting_until TEXT
            )
            """,
            "CREATE UNIQUE INDEX IF NOT EXISTS active_pipe_session ON pipe_members(pipe_id, vendor, session_id) WHERE detached_at IS NULL"
        ]

        let db = try SQLiteConnection.openReadWrite(
            path: paths.tasksDB.path, privateDirectory: tmp,
            applicationID: PipeStore.applicationID, schema: v022Schema
        )
        let store = PipeStore(paths: paths)
        let pipeID = try XCTUnwrap(store.createPipe(project: "personal/demo", name: "Backend")["id"] as? String)
        let member = try store.attachMember(db, invitation: try store.invite(pipeID: pipeID),
                                            identity: SessionIdentity(vendor: "Claude", sessionName: "W1", sessionID: "sess-v022"))
        let taskID = try XCTUnwrap(store.enqueue(pipeID: pipeID, title: "Migrate", body: "Brief")["id"] as? Int)
        _ = try store.claim(worker: member, wait: 0)
        _ = try store.report(worker: member, taskID: taskID, attempt: 1, kind: .progress, body: "Halfway")
        XCTAssertFalse(try PipeStore.hasTelemetrySchema(db))

        let telemetry = WorkerTelemetryService(paths: paths)
        let pulseRes = telemetry.pulse(sessionID: "sess-v022", event: .preTool, tool: "Bash(swift test)")
        XCTAssertEqual(pulseRes["matched"] as? Bool, true)
        XCTAssertEqual(pulseRes["live_state"] as? String, "running_tool")

        XCTAssertTrue(try PipeStore.hasTelemetrySchema(db))
        XCTAssertTrue(try db.query("PRAGMA foreign_key_check") { $0.string(0) }.isEmpty)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM pipe_tasks"), 1)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM worker_thoughts"), 1)
    }

    func testIncrementalPulseLifecycleDedupeCapClipAndCanaryStrip() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = AIBoardPaths(home: tmp)
        let store = PipeStore(paths: paths)
        let telemetry = WorkerTelemetryService(paths: paths)

        let pipeID = try XCTUnwrap(store.createPipe(project: "personal/demo", name: "Core")["id"] as? String)
        let db = try store.connect(initialize: false)
        let member = try store.attachMember(db, invitation: try store.invite(pipeID: pipeID),
                                            identity: SessionIdentity(vendor: "Claude", sessionName: "W1", sessionID: "claude-live-1"))
        let taskID = try XCTUnwrap(store.enqueue(pipeID: pipeID, title: "Telemetry", body: "Brief")["id"] as? Int)
        _ = try store.claim(worker: member, wait: 0)

        let journal = tmp.appending(path: "claude.jsonl")
        try """
        {"type":"assistant","timestamp":"2026-12-10T18:00:01Z","message":{"content":[{"type":"thinking","thinking":"Inspecting schema migration safety first."}]}}
        """.appending("\n").write(to: journal, atomically: true, encoding: .utf8)

        let longTool = "Bash(" + String(repeating: "x", count: 200) + ")"
        let r1 = telemetry.pulse(sessionID: "claude-live-1", event: .preTool, tool: longTool, journal: journal.path, callID: "c1")
        XCTAssertEqual(r1["matched"] as? Bool, true)
        XCTAssertLessThanOrEqual((r1["active_tool"] as? String ?? "").count, TelemetryLimits.maxActiveToolChars)

        let r1Dup = telemetry.pulse(sessionID: "claude-live-1", event: .preTool, tool: longTool, journal: journal.path, callID: "c1")
        XCTAssertEqual(r1Dup["inserted"] as? Int, 0)

        let p1 = try telemetry.peek(db: db, target: member, after: 0, limit: 10)
        XCTAssertEqual(p1.verdict, .busy)
        XCTAssertEqual(p1.liveState, .runningTool)
        XCTAssertEqual(p1.taskID, taskID)
        XCTAssertEqual(p1.thoughts.map(\.kind), ["thinking", "tool_start"])

        let canary = String(repeating: "HUGE_STDOUT_CANARY_99999 ", count: 200)
        let longNote = String(repeating: "Finished verifying everything cleanly. ", count: 30)
        let appendText = """
        {"type":"user","timestamp":"2026-12-10T18:00:05Z","message":{"content":[{"type":"tool_result","tool_use_id":"c1","content":"\(canary)","is_error":false}]}}
        {"type":"assistant","timestamp":"2026-12-10T18:00:10Z","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"\(longNote)"}]}}
        """ + "\n"
        let handle = try FileHandle(forWritingTo: journal)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(appendText.utf8))
        try handle.close()

        _ = telemetry.pulse(sessionID: "claude-live-1", event: .postTool, tool: "Bash(swift test)", status: "ok", callID: "c1")
        _ = telemetry.pulse(sessionID: "claude-live-1", event: .stop)

        let p2 = try telemetry.peek(db: db, target: String(taskID), after: p1.latestCursor, limit: 10)
        XCTAssertEqual(p2.verdict, .idle)
        XCTAssertEqual(p2.liveState, .idle)
        XCTAssertEqual(p2.thoughts.map(\.kind), ["tool_done", "assistant_note"])
        XCTAssertEqual(p2.thoughts[0].summary, "Bash(swift test) (ok)")
        XCTAssertLessThanOrEqual(p2.thoughts[1].summary.count, TelemetryLimits.maxThoughtSummaryChars)
        XCTAssertTrue(p2.thoughts.allSatisfy { !$0.summary.contains("HUGE_STDOUT_CANARY") })

        for idx in 0..<115 {
            _ = telemetry.pulse(sessionID: "claude-live-1", event: .preTool, tool: "Bash(step-\(idx))", callID: "cap-\(idx)")
        }
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM worker_thoughts WHERE member_id=?", [.text(member)]),
                       TelemetryLimits.maxThoughtsPerMember)
    }

    func testNonBoardFastPathLatencyAndZeroDBCreation() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let missingPaths = AIBoardPaths(home: tmp.appending(path: "missing"))
        let missingTelemetry = WorkerTelemetryService(paths: missingPaths)
        let r0 = missingTelemetry.pulse(sessionID: "non-board", event: .preTool, tool: "Read(a)")
        XCTAssertEqual(r0["matched"] as? Bool, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingPaths.tasksDB.path))

        let paths = AIBoardPaths(home: tmp)
        let store = PipeStore(paths: paths)
        _ = try store.createPipe(project: "personal/demo", name: "Core")
        let telemetry = WorkerTelemetryService(paths: paths)
        _ = telemetry.pulse(sessionID: "warmup", event: .preTool, tool: "Read(a)")

        let start = CFAbsoluteTimeGetCurrent()
        for idx in 0..<50 {
            let out = telemetry.pulse(sessionID: "unrelated-\(idx)", event: .preTool, tool: "Read(a)")
            XCTAssertEqual(out["matched"] as? Bool, false)
        }
        let avgMs = ((CFAbsoluteTimeGetCurrent() - start) / 50.0) * 1000.0
        XCTAssertLessThan(avgMs, 10.0, "Non-board fast path averaged \(avgMs)ms")
    }

    func testAllFiveClientJournalFormatsBusyAndIdle() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let canary = "HUGE_STDOUT_LEAK_TOKEN_XYZ"
        let now = AIBoardTime.parseISO8601("2026-12-10T18:05:00Z")!

        let fixtures: [(client: String, busy: String, idle: String)] = [
            (
                "claude",
                """
                {"type":"assistant","timestamp":"2026-12-10T18:04:50Z","message":{"content":[{"type":"thinking","thinking":"Claude step"},{"type":"tool_use","id":"tu-1","name":"Bash","input":{"command":"swift test"}}]}}
                """,
                """
                {"type":"user","timestamp":"2026-12-10T18:04:55Z","message":{"content":[{"type":"tool_result","tool_use_id":"tu-1","content":"\(canary)","is_error":false}]}}
                {"type":"assistant","timestamp":"2026-12-10T18:04:58Z","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Claude done"}]}}
                """
            ),
            (
                "codex",
                """
                {"type":"event_msg","timestamp":"2026-12-10T18:04:50Z","payload":{"type":"task_started"}}
                {"type":"response_item","timestamp":"2026-12-10T18:04:51Z","payload":{"type":"reasoning","summary":[{"text":"Codex step"}]}}
                {"type":"response_item","timestamp":"2026-12-10T18:04:52Z","payload":{"type":"function_call","call_id":"fc-1","name":"exec_command","arguments":"{\\"cmd\\":\\"make check\\"}"}}
                """,
                """
                {"type":"response_item","timestamp":"2026-12-10T18:04:55Z","payload":{"type":"function_call_output","call_id":"fc-1","output":"\(canary)"}}
                {"type":"response_item","timestamp":"2026-12-10T18:04:57Z","payload":{"type":"message","role":"assistant","content":[{"text":"Codex done"}]}}
                {"type":"event_msg","timestamp":"2026-12-10T18:04:58Z","payload":{"type":"task_complete"}}
                """
            ),
            (
                "kimi",
                """
                {"type":"turn.prompt","timestamp":"2026-12-10T18:04:50Z"}
                {"type":"context.append_loop_event","timestamp":"2026-12-10T18:04:51Z","event":{"type":"content.part","part":{"type":"think","think":"Kimi step"}}}
                {"type":"context.append_loop_event","timestamp":"2026-12-10T18:04:52Z","event":{"type":"tool.call","id":"kt-1","name":"Shell","arguments":{"command":"swift test"}}}
                """,
                """
                {"type":"context.append_loop_event","timestamp":"2026-12-10T18:04:55Z","event":{"type":"tool.result","toolCallId":"kt-1","output":"\(canary)"}}
                {"type":"context.append_loop_event","timestamp":"2026-12-10T18:04:57Z","event":{"type":"content.part","part":{"type":"text","text":"Kimi done"}}}
                {"type":"turn.ended","timestamp":"2026-12-10T18:04:58Z"}
                """
            ),
            (
                "qwen",
                """
                {"role":"assistant","timestamp":"2026-12-10T18:04:51Z","content":[{"type":"thinking","thinking":"Qwen step"},{"type":"tool_use","id":"qt-1","name":"run_shell_command","input":{"command":"swift test"}}]}
                """,
                """
                {"role":"user","timestamp":"2026-12-10T18:04:55Z","content":[{"type":"tool_result","tool_use_id":"qt-1","content":"\(canary)"}]}
                {"role":"assistant","timestamp":"2026-12-10T18:04:58Z","content":"Qwen done"}
                """
            ),
            (
                "antigravity",
                """
                {"type":"USER_INPUT","timestamp":"2026-12-10T18:04:50Z"}
                {"type":"PLANNER_RESPONSE","step_index":1,"timestamp":"2026-12-10T18:04:51Z","thinking":"Antigravity step","tool_calls":[{"name":"run_command","args":{"CommandLine":"swift test"}}]}
                """,
                """
                {"type":"GENERIC","timestamp":"2026-12-10T18:04:55Z","content":"\(canary)"}
                {"type":"PLANNER_RESPONSE","step_index":2,"timestamp":"2026-12-10T18:04:58Z","status":"DONE","content":"Antigravity done"}
                """
            )
        ]

        let paths = AIBoardPaths(home: tmp)
        let store = PipeStore(paths: paths)
        let telemetry = WorkerTelemetryService(paths: paths)
        let pipeID = try XCTUnwrap(store.createPipe(project: "personal/demo", name: "Clients")["id"] as? String)
        let db = try store.connect(initialize: false)
        let inv = try store.invite(pipeID: pipeID)

        for fx in fixtures {
            let file = tmp.appending(path: "\(fx.client).jsonl")
            try (fx.busy + "\n").write(to: file, atomically: true, encoding: .utf8)
            let m = try store.attachMember(db, invitation: inv,
                                           identity: SessionIdentity(vendor: fx.client.capitalized, sessionName: fx.client, sessionID: "sid-\(fx.client)"))
            telemetry.attachJournalPath(db: db, memberID: m, sessionID: "sid-\(fx.client)", vendor: fx.client, explicitJournal: file.path)

            let busyView = try telemetry.peek(db: db, target: m, after: 0, limit: 10, now: now)
            XCTAssertEqual(busyView.verdict, .busy, "\(fx.client) should be BUSY")
            XCTAssertEqual(busyView.liveState, .runningTool, "\(fx.client) state")
            XCTAssertTrue(busyView.thoughts.contains(where: { $0.kind == "thinking" }))

            let fh = try FileHandle(forWritingTo: file)
            try fh.seekToEnd()
            try fh.write(contentsOf: Data((fx.idle + "\n").utf8))
            try fh.close()

            let idleView = try telemetry.peek(db: db, target: m, after: busyView.latestCursor, limit: 10, now: now)
            XCTAssertEqual(idleView.verdict, .idle, "\(fx.client) should be IDLE")
            XCTAssertEqual(idleView.liveState, .idle, "\(fx.client) state")
            XCTAssertTrue(idleView.thoughts.contains(where: { $0.kind == "assistant_note" }))
            XCTAssertTrue(idleView.thoughts.allSatisfy { !$0.summary.contains(canary) })
        }
    }

    func testConcurrentWALPulsesAndPeeks() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = AIBoardPaths(home: tmp)
        let store = PipeStore(paths: paths)
        let pipeID = try XCTUnwrap(store.createPipe(project: "personal/demo", name: "WAL")["id"] as? String)
        let db = try store.connect(initialize: false)
        let inv = try store.invite(pipeID: pipeID)
        let memberID = try store.attachMember(db, invitation: inv, identity: SessionIdentity(vendor: "Codex", sessionName: "stress", sessionID: "sid-wal"))

        final class LockedErrors: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ message: String) {
                lock.lock()
                items.append(message)
                lock.unlock()
            }
            var snapshot: [String] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }
        let errors = LockedErrors()

        DispatchQueue.concurrentPerform(iterations: 24) { idx in
            do {
                let svc = WorkerTelemetryService(paths: paths)
                if idx % 3 == 0 {
                    let conn = try PipeStore(paths: paths).connect(initialize: false)
                    _ = try svc.peek(db: conn, target: memberID, after: 0, limit: 10)
                } else {
                    let kind: PulseEventKind = idx % 2 == 0 ? .preTool : .postTool
                    let res = svc.pulse(sessionID: "sid-wal", event: kind, tool: "Bash", status: "step-\(idx)", callID: "call-\(idx)")
                    if (res["matched"] as? Bool) != true {
                        errors.append("unmatched at \(idx)")
                    }
                }
            } catch {
                errors.append("\(idx): \(error)")
            }
        }

        XCTAssertTrue(errors.snapshot.isEmpty, "Concurrent WAL errors: \(errors.snapshot)")
        let finalSnap = try WorkerTelemetryService(paths: paths).peek(db: db, target: memberID, after: 0, limit: 50)
        XCTAssertFalse(finalSnap.thoughts.isEmpty)
    }
}
