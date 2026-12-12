@testable import AIBoardCore
import Foundation
import XCTest

final class PipeStoreTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "aiboard-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testTaskPrefixSuggestionsAndValidation() throws {
        XCTAssertEqual(TaskPrefix.suggested(for: "Atlas"), "A")
        XCTAssertEqual(TaskPrefix.suggested(for: "AI Board"), "AB")
        XCTAssertEqual(TaskPrefix.suggested(for: "AIBoard"), "AB")
        XCTAssertEqual(TaskPrefix.suggested(for: "open-source_tools"), "OST")
        XCTAssertEqual(TaskPrefix.suggested(for: "  Рабочий план 2026"), "РП")
        XCTAssertEqual(TaskPrefix.suggested(for: "123"), "T")
        XCTAssertEqual(try TaskPrefix.normalized(" dev2 "), "DEV2")
        for invalid in ["", "  ", "2A", "A-1", "A B", "#"] {
            XCTAssertThrowsError(try TaskPrefix.normalized(invalid))
        }
    }

    func testTaskKeysSurvivePrefixChangesReplayAndReopen() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = PipeStore(paths: AIBoardPaths(home: tmp))
        let project = try store.createProject(name: "Blue Sky", taskPrefix: " ops ")
        let first = try store.createTask(project: project.id, title: "First", body: "", request: "one", draft: true)
        XCTAssertEqual(first["task_key"] as? String, "OPS-1")
        try store.setTaskPrefix(" бс ", projectID: project.id)
        XCTAssertThrowsError(try store.setTaskPrefix("-", projectID: project.id))
        let reopened = PipeStore(paths: store.paths)
        XCTAssertEqual(try reopened.projects().first?.taskPrefix, "БС")
        let replay = try reopened.createTask(project: project.id, title: "First", body: "", request: "one", draft: true)
        XCTAssertEqual(replay["task_key"] as? String, "OPS-1")
        let stream = try XCTUnwrap(reopened.createStream(project: project.id, name: "One")["id"] as? String)
        let second = try reopened.createTask(project: nil, streamID: stream, title: "Second", body: "Test")
        XCTAssertEqual(second["task_key"] as? String, "БС-2")
        let db = try reopened.connect(initialize: false)
        XCTAssertThrowsError(try reopened.resolveTaskID(db, ref: "OPS-2", projectID: project.id))
        XCTAssertEqual(try reopened.resolveTaskID(db, ref: "бс-2", streamID: stream).id, second["id"] as? String)
        XCTAssertEqual(try reopened.resolveTaskID(db, ref: "#2", projectID: project.id).id, second["id"] as? String)
        func snapshot(_ search: String, pipe: String? = nil) throws -> ProjectSnapshot {
            try reopened.readSnapshot(db, selection: BoardSelection(
                project: project.id, pipe: pipe, filter: .all, search: search,
                taskLimit: 10, expandedTask: nil, reportLimit: 5
            ))
        }
        XCTAssertEqual(try snapshot("ops-1").projectTasks?.tasks.map(\.detailLine), ["OPS-1"])
        XCTAssertEqual(try snapshot("бс-2", pipe: stream).detail?.tasks.map(\.detailLine), ["БС-2"])
        XCTAssertEqual(try snapshot("OPS-2").projectTasks?.tasks.count, 0)
        let worker = try reopened.bindAgent(target: stream, checkout: tmp, vendor: "Codex", sessionName: "Tester")
        let member = try XCTUnwrap(worker["member_id"] as? String)
        XCTAssertThrowsError(try reopened.claim(memberID: member, taskRef: "OPS-2"))
        XCTAssertEqual(try reopened.claim(memberID: member, taskRef: "бс-2")?.taskKey, "БС-2")
        XCTAssertEqual(try TaskReceipt.parse("бс-2.1").taskRef, "БС-2")
    }

    func testLegacyBoardReadOnlyThenFirstPrefixedTask() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = PipeStore(paths: AIBoardPaths(home: tmp))
        let project = try store.ensureProject(key: "demo/blue-sky")
        let old = try store.createTask(project: project.id, title: "Old", body: "Keep")
        let db = try store.connect()
        try db.execute("ALTER TABLE tasks DROP COLUMN task_key")
        try db.execute("ALTER TABLE projects DROP COLUMN task_prefix")
        let reader = try SQLiteConnection.openQueryOnly(path: store.paths.boardDB.path, applicationID: PipeStore.applicationID)
        let selection = BoardSelection(project: project.id, pipe: nil, filter: .all, taskLimit: 10, expandedTask: nil, reportLimit: 5)
        let before = try store.readSnapshot(reader, selection: selection)
        XCTAssertEqual(before.projects.first?.taskPrefix, "BS")
        XCTAssertEqual(before.projectTasks?.tasks.first?.taskKey, "#1")
        XCTAssertFalse(try reader.tableColumns("tasks").contains("task_key"))
        let new = try store.createTask(project: project.id, title: "New", body: "Test")
        XCTAssertEqual(new["task_key"] as? String, "BS-2")
        let after = try store.readSnapshot(reader, selection: selection)
        XCTAssertEqual(after.projectTasks?.tasks.map(\.taskKey), ["BS-2", "#1"])
        XCTAssertEqual(after.projectTasks?.tasks.last?.id, old["id"] as? String)
        XCTAssertEqual(try reader.scalarText("PRAGMA integrity_check"), "ok")
    }

    func testExactClaimOnlyTakesRequestedQueuedNumberInBoundStream() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = PipeStore(paths: AIBoardPaths(home: tmp.appending(path: "home")))
        let project = try store.createProject(name: "Test")
        let stream = try XCTUnwrap(store.createStream(project: project.id, name: "One")["id"] as? String)
        let other = try XCTUnwrap(store.createStream(project: project.id, name: "Two")["id"] as? String)
        func worker(_ name: String) throws -> String {
            let w = try store.bindAgent(target: stream, checkout: tmp, vendor: "Codex", sessionName: name)
            return try XCTUnwrap(w["member_id"] as? String)
        }
        let one = try worker("First")
        let two = try worker("Second")
        for (i, target) in [stream, stream, other, stream].enumerated() {
            _ = try store.createTask(project: project.id, streamID: target, title: "Work", body: "Test", draft: i == 3)
        }
        for bad in ["", "#", "1.1", "01", "0", "-1", "3", "4", "#99"] {
            XCTAssertThrowsError(try store.claim(memberID: one, taskRef: bad))
        }
        XCTAssertThrowsError(try store.claim(memberID: one, wait: 1, taskRef: "1"))
        let task = try XCTUnwrap(store.claim(memberID: one, taskRef: "#2"))
        XCTAssertEqual(task.seq, 2)
        XCTAssertEqual(task.attempt, 1)
        XCTAssertThrowsError(try store.claim(memberID: one, taskRef: "1"))
        XCTAssertThrowsError(try store.claim(memberID: two, taskRef: "2"))
        XCTAssertEqual(try store.claim(memberID: two, taskRef: "1")?.seq, 1)
    }

    func testDatabaseProjectsSurviveReopenWithoutStreamsOrFolders() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = AIBoardPaths(home: tmp.appending(path: "home"))
        let store = PipeStore(paths: paths)
        XCTAssertTrue(try store.projects().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.boardDB.path))
        XCTAssertThrowsError(try store.createProject(name: "   "))
        XCTAssertThrowsError(try store.createProject(name: "two\nlines"))
        let project = try store.createProject(name: "  Идеи / 2026  ")
        XCTAssertEqual(project.name, "Идеи / 2026")
        XCTAssertTrue(UUIDv7.isUUID(project.id))
        XCTAssertThrowsError(try store.createProject(name: "ИДЕИ / 2026"))
        let reopened = PipeStore(paths: paths)
        XCTAssertEqual(try reopened.projects(), [project])
        let db = try reopened.connect(initialize: false)
        XCTAssertEqual(try reopened.findProject(db, selector: "идеи / 2026"), project)
        let selection = BoardSelection(project: project.id, pipe: nil, filter: .all, taskLimit: 20, expandedTask: nil, reportLimit: 10)
        let empty = try reopened.readSnapshot(db, selection: selection)
        XCTAssertEqual(empty.projects, [project])
        XCTAssertEqual(empty.activity[project.key]?.hasActivity, false)
        XCTAssertEqual(empty.projectTasks?.totalCount, 0)
        let task = try reopened.createTask(project: project.id, title: "First", body: "Test")
        XCTAssertEqual(task["seq"] as? Int, 1)
        let snap = try reopened.readSnapshot(db, selection: selection)
        XCTAssertEqual(snap.projectTasks?.unassignedCount, 1)
        XCTAssertEqual(snap.projectTasks?.tasks.first?.title, "First")
        XCTAssertTrue(snap.pipes.isEmpty)
    }

    func testLegacyKeysAndWorkerDirectoryAreIndependent() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = PipeStore(paths: AIBoardPaths(home: tmp.appending(path: "home")))
        let first = try store.ensureProject(key: "personal/demo")
        let second = try store.ensureProject(key: "work/demo")
        XCTAssertEqual(Set(try store.projects().map(\.id)), [first.id, second.id])
        let db = try store.connect()
        XCTAssertThrowsError(try store.findProject(db, selector: "demo"))
        XCTAssertThrowsError(try store.bindAgent(target: "missing", vendor: "Codex", sessionName: "Agent"))
        XCTAssertEqual(try store.projects().count, 2)
        let stream = try XCTUnwrap(store.createStream(project: first.id, name: "Test")["id"] as? String)
        XCTAssertThrowsError(try store.createTask(project: second.id, streamID: stream, title: "Wrong project", body: "Test"))
        XCTAssertThrowsError(try store.createTask(project: "unknown", streamID: stream, title: "Unknown project", body: "Test"))
        let dir = tmp.appending(path: "unrelated")
        XCTAssertThrowsError(try store.bindAgent(target: stream, checkout: dir, vendor: "Codex", sessionName: "Worker"))
        let child = dir.appending(path: "child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let worker = try store.bindAgent(target: stream, checkout: dir, vendor: "Codex", sessionName: "Worker")
        let session = try XCTUnwrap(worker["session"] as? String)
        let scope = try store.readBinding(db, session: session)
        XCTAssertEqual(scope.projectID, first.id)
        XCTAssertEqual(try store.validateWorkerBinding(db, scope: scope, currentDirectory: child), worker["member_id"] as? String)
        XCTAssertThrowsError(try store.validateWorkerBinding(db, scope: scope, currentDirectory: tmp))
        try FileManager.default.moveItem(at: dir, to: tmp.appending(path: "moved"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.validateWorkerBinding(db, scope: scope, currentDirectory: dir))
    }

    func testUUIDv7MonotonicOrderAndFormat() {
        var ids: [String] = []
        for _ in 0..<500 {
            let id = UUIDv7.generate()
            XCTAssertTrue(UUIDv7.isUUID(id), "Invalid UUIDv7: \(id)")
            XCTAssertEqual(id.count, 36)
            XCTAssertEqual(id, id.lowercased())
            let parts = id.split(separator: "-")
            XCTAssertEqual(parts.count, 5)
            XCTAssertTrue(parts[2].hasPrefix("7"), "Expected version 7 nibble in \(id)")
            let variant = parts[3].first!
            XCTAssertTrue(["8", "9", "a", "b"].contains(variant), "Expected RFC 9562 variant nibble in \(id)")
            ids.append(id)
        }
        XCTAssertEqual(Set(ids).count, 500)
        XCTAssertEqual(ids, ids.sorted(), "UUIDv7 values must be strictly time-ordered and monotonic")
    }

    func testStreamTaskLifecycleUniversalBindingsAndSnapshot() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let projDir = tmp.appending(path: "demo-repo")
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        let paths = AIBoardPaths(home: tmp.appending(path: "home"))
        let store = PipeStore(paths: paths)
        let projRow = try store.ensureProject(key: "personal/demo-repo", name: "demo-repo", scope: "personal")
        XCTAssertTrue(UUIDv7.isUUID(projRow.id))
        // Idempotent ensureProject returns the exact same UUIDv7.
        XCTAssertEqual(try store.ensureProject(key: "personal/demo-repo").id, projRow.id)

        let streamID = try XCTUnwrap(store.createStream(project: projRow.id, name: "Core")["id"] as? String)
        XCTAssertTrue(UUIDv7.isUUID(streamID))

        // Universal target binding: passing Project UUID binds a project orchestrator; passing Stream UUID binds a worker (or stream orchestrator).
        let projOrch = try store.bindAgent(
            target: projRow.id,
            vendor: "Claude", sessionName: "PM", sessionID: "orch-proj"
        )
        XCTAssertEqual(projOrch["role"] as? String, "orchestrator")
        XCTAssertEqual(projOrch["scope"] as? String, "project")
        XCTAssertEqual(projOrch["project_id"] as? String, projRow.id)
        let orchHandle = try XCTUnwrap(projOrch["session"] as? String)
        XCTAssertTrue(UUIDv7.isUUID(orchHandle))

        let worker = try store.bindAgent(
            target: streamID, role: "worker", checkout: projDir,
            vendor: "Codex", sessionName: "W1", sessionID: "w1-sid"
        )
        let memberID = try XCTUnwrap(worker["member_id"] as? String)
        XCTAssertTrue(UUIDv7.isUUID(memberID))

        let created1 = try store.createTask(project: projRow.id, streamID: streamID, title: "Draft task", body: "", request: "k1", draft: true, author: "Claude (PM) | orch-proj")
        let created2 = try store.createTask(project: projRow.id, streamID: streamID, title: "Draft task", body: "", request: "k1", draft: true, author: "Claude (PM) | orch-proj")
        let taskID = try XCTUnwrap(created1["id"] as? String)
        XCTAssertTrue(UUIDv7.isUUID(taskID))
        XCTAssertEqual(created1["seq"] as? Int, 1)
        XCTAssertEqual(taskID, created2["id"] as? String)

        // Edit via #seq and set readiness via UUIDv7.
        _ = try store.editTask(taskRef: "#1", title: "Build native Swift core", body: "## Goal\nReplace Python.", projectID: projRow.id)
        _ = try store.setReadiness(taskRef: taskID, ready: true)

        let claimed = try XCTUnwrap(store.claim(memberID: memberID, wait: 0))
        XCTAssertEqual(claimed.id, taskID)
        XCTAssertEqual(claimed.seq, 1)
        XCTAssertEqual(claimed.attempt, 1)
        XCTAssertEqual(claimed.receipt, "\(taskID).1")

        _ = try store.report(memberID: memberID, taskRef: taskID, attempt: 1, kind: .progress, body: "Built SQLiteConnection")
        _ = try store.report(memberID: memberID, taskRef: "#1", attempt: 1, kind: .done, body: "All tests pass", forReview: false)
        _ = try store.report(memberID: memberID, taskRef: taskID, attempt: 1, kind: .done, body: "All tests pass", forReview: true)

        let reader = try SQLiteConnection.openQueryOnly(path: paths.boardDB.path, applicationID: PipeStore.applicationID)
        let snap = try store.readSnapshot(reader, selection: BoardSelection(
            project: "personal/demo-repo", pipe: streamID, filter: .all, taskLimit: 20, expandedTask: taskID, reportLimit: 10
        ))
        XCTAssertEqual(snap.projectId, projRow.id)
        XCTAssertEqual(snap.pipes.count, 1)
        XCTAssertEqual(snap.pipes[0].waitingReview, 1)
        XCTAssertEqual(snap.attention.first?.id, taskID)
        XCTAssertEqual(snap.attention.first?.seq, 1)
        XCTAssertEqual(snap.detail?.orchestrators.first?.id, orchHandle)
        XCTAssertEqual(snap.detail?.members.first?.id, memberID)
        XCTAssertEqual(snap.detail?.expanded?.reports.count, 2)

        _ = try store.requestChanges(taskRef: taskID, feedback: "Add WAL stress test", memberID: memberID)
        let resumed = try XCTUnwrap(store.currentTask(memberID: memberID))
        XCTAssertEqual(resumed.attempt, 2)
        XCTAssertTrue(resumed.body.contains("Add WAL stress test"))

        _ = try store.retry(streamID: streamID, taskRef: taskID, attempt: 2)
        _ = try store.setStatus(taskRef: taskID, status: "done")
        let cleared = try store.clearDone(streamID: streamID)
        XCTAssertEqual(cleared["deleted"] as? Int, 1)

        let rw = try store.connect(initialize: false)
        XCTAssertTrue(try rw.query("PRAGMA foreign_key_check") { $0.string(0) }.isEmpty)
    }

    func testPerProjectSequentialNumberingAndStreamDistribution() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let projADir = tmp.appending(path: "alpha")
        try FileManager.default.createDirectory(at: projADir, withIntermediateDirectories: true)
        let paths = AIBoardPaths(home: tmp.appending(path: "home"))
        let store = PipeStore(paths: paths)

        // 1. Project Alpha gets #1 and #2; Project Beta independently starts at #1!
        let a1 = try store.createTask(project: "personal/alpha", streamID: nil, title: "Alpha inbox idea", body: "## Goal\nBuild routing", request: "req-1", draft: false, author: "User")
        let a2 = try store.createTask(project: "personal/alpha", streamID: nil, title: "Alpha second task", body: "Second brief")
        let b1 = try store.createTask(project: "personal/beta", streamID: nil, title: "Beta first task", body: "Beta brief")

        let taskID = try XCTUnwrap(a1["id"] as? String)
        let alphaProjID = try XCTUnwrap(a1["project_id"] as? String)
        XCTAssertEqual(a1["seq"] as? Int, 1)
        XCTAssertEqual(a2["seq"] as? Int, 2)
        XCTAssertEqual(b1["seq"] as? Int, 1)
        XCTAssertTrue(a1["stream_id"] is NSNull)

        // Idempotent request replay at project level returns same UUIDv7 and #seq.
        let replay = try store.createTask(project: alphaProjID, streamID: nil, title: "Alpha inbox idea", body: "## Goal\nBuild routing", request: "req-1", draft: false, author: "User")
        XCTAssertEqual(replay["id"] as? String, taskID)
        XCTAssertEqual(replay["seq"] as? Int, 1)

        // Snapshot shows project active with 2 unassigned Inbox tasks even with 0 streams.
        let reader = try SQLiteConnection.openQueryOnly(path: paths.boardDB.path, applicationID: PipeStore.applicationID)
        let inboxSnap = try store.readSnapshot(reader, selection: BoardSelection(
            project: "personal/alpha", pipe: nil, filter: .unassigned, taskLimit: 20, expandedTask: taskID, reportLimit: 10
        ))
        XCTAssertEqual(inboxSnap.activity["personal/alpha"]?.unassigned, 2)
        XCTAssertEqual(inboxSnap.activity["personal/alpha"]?.hasActivity, true)
        XCTAssertEqual(inboxSnap.projectTasks?.unassignedCount, 2)
        XCTAssertEqual(inboxSnap.projectTasks?.expanded?.body, "## Goal\nBuild routing")

        // Cannot start an unassigned Inbox task directly.
        XCTAssertThrowsError(try store.setStatus(taskRef: taskID, status: "running"))

        // 2. Create two streams in Alpha and one in Beta.
        let streamA = try XCTUnwrap(store.createStream(project: alphaProjID, name: "Backend")["id"] as? String)
        let streamB = try XCTUnwrap(store.createStream(project: alphaProjID, name: "UI")["id"] as? String)
        let otherProjectStream = try XCTUnwrap(store.createStream(project: "personal/beta", name: "Other")["id"] as? String)

        // Cross-project move must be rejected.
        XCTAssertThrowsError(try store.moveTask(taskRef: taskID, toStreamSelector: otherProjectStream))

        // 3. Distribute task from Project Inbox -> Stream A (preserves UUID + #seq + status).
        let movedA = try store.moveTask(taskRef: taskID, toStreamSelector: streamA, expectedProjectID: alphaProjID)
        XCTAssertEqual(movedA["stream_id"] as? String, streamA)
        XCTAssertEqual(movedA["status"] as? String, "queued")

        // Bind a worker to Stream A, claim the task; moving while running must fail.
        let worker = try store.bindAgent(target: streamA, role: "worker", checkout: projADir, vendor: "Codex", sessionName: "W1", sessionID: "sid-w1")
        let memberA = try XCTUnwrap(worker["member_id"] as? String)
        let claimed = try XCTUnwrap(store.claim(memberID: memberA))
        XCTAssertEqual(claimed.id, taskID)
        XCTAssertThrowsError(try store.moveTask(taskRef: taskID, toStreamSelector: streamB))

        // Project-level snapshot surfaces workers across streams with their nested tasks!
        let projTeamSnap = try store.readSnapshot(reader, selection: BoardSelection(
            project: "personal/alpha", pipe: nil, filter: .all, taskLimit: 20, expandedTask: nil, reportLimit: 10
        ))
        XCTAssertEqual(projTeamSnap.projectMembers.count, 1)
        XCTAssertEqual(projTeamSnap.projectMembers.first?.pipeName, "Backend")
        XCTAssertEqual(projTeamSnap.projectMembers.first?.tasks.first?.id, taskID)
        XCTAssertEqual(projTeamSnap.projectMembers.first?.tasks.first?.seq, 1)

        // Report blocked, then move to Stream B -> preserves UUID + #seq + report history!
        _ = try store.report(memberID: memberA, taskRef: taskID, attempt: 1, kind: .blocked, body: "Needs UI copy")
        let movedB = try store.moveTask(taskRef: taskID, toStreamSelector: streamB)
        XCTAssertEqual(movedB["stream_id"] as? String, streamB)
        XCTAssertEqual(movedB["status"] as? String, "blocked")

        let streamBSnap = try store.readSnapshot(reader, selection: BoardSelection(
            project: "personal/alpha", pipe: streamB, filter: .all, taskLimit: 20, expandedTask: taskID, reportLimit: 10
        ))
        XCTAssertEqual(streamBSnap.detail?.tasks.first?.id, taskID)
        XCTAssertEqual(streamBSnap.detail?.tasks.first?.seq, 1)
        XCTAssertEqual(streamBSnap.detail?.tasks.first?.pipeName, "UI")
        XCTAssertEqual(streamBSnap.detail?.expanded?.reports.count, 1)

        // Return task back to Project Inbox (stream_id = NULL).
        let backToInbox = try store.moveTask(taskRef: taskID, toStreamSelector: nil)
        XCTAssertTrue(backToInbox["stream_id"] is NSNull)
        let afterSnap = try store.readSnapshot(reader, selection: BoardSelection(
            project: "personal/alpha", pipe: nil, filter: .unassigned, taskLimit: 20, expandedTask: nil, reportLimit: 10
        ))
        XCTAssertEqual(afterSnap.projectTasks?.unassignedCount, 2)
    }

    func testLegacyTacticalDatabaseImportAndSafeBackup() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let legacyDir = tmp.appending(path: "legacy-toolbelt")
        let newHome = tmp.appending(path: "new-home")
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)

        // Simulate legacy tactical board.db (AIBD) in ~/.toolbelt/ai-board/board.db
        let legacyPaths = AIBoardPaths(home: legacyDir, tacticalDBOverride: legacyDir.appending(path: "board.db"))
        let legacyTactical = TacticalStore(paths: legacyPaths)
        var req = TacticalUpsertRequest()
        req.title = "Keep tactical"
        req.project = "kee"
        _ = try legacyTactical.save(req, creating: true)

        let newPaths = AIBoardPaths(home: newHome)
        let newStore = PipeStore(paths: newPaths)
        let res = try newStore.importLegacyDatabases(from: legacyDir)
        let imported = try XCTUnwrap(res["imported"] as? [String])
        XCTAssertEqual(imported, ["tactical.db"])

        let verifiedStore = TacticalStore(paths: newPaths)
        let rendered = try verifiedStore.render(zoom: "features", project: "kee")
        XCTAssertTrue(rendered.contains("Keep tactical"))
    }
}
