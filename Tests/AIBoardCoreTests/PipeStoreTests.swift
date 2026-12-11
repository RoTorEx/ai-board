@testable import AIBoardCore
import Foundation
import XCTest

final class PipeStoreTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "aiboard-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeFakeHop(in dir: URL, projects: [(scope: String, name: String, path: URL)]) throws -> URL {
        let hop = dir.appending(path: "hop")
        let entries = projects.map {
            """
            {"scope":"\($0.scope)","name":"\($0.name)","path":"\($0.path.path)","available":true,"jump_root":false}
            """
        }.joined(separator: ",")
        let script = "#!/bin/sh\ncat <<'EOF'\n[\(entries)]\nEOF\n"
        try script.write(to: hop, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hop.path)
        return hop
    }

    func testPipeTaskLifecycleBindingsAndNativeSnapshot() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let projDir = tmp.appending(path: "demo-repo")
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
        let hop = try makeFakeHop(in: tmp, projects: [("personal", "demo-repo", projDir)])

        let paths = AIBoardPaths(home: tmp.appending(path: "home"))
        let store = PipeStore(paths: paths)
        let pipeID = try XCTUnwrap(store.createPipe(project: "personal/demo-repo", name: "Core")["id"] as? String)

        let orch = try store.bindAgent(
            pipeSelector: pipeID, role: "orchestrator",
            vendor: "Claude", sessionName: "Lead", sessionID: "orch-1", hopBinary: hop
        )
        let worker = try store.bindAgent(
            pipeSelector: pipeID, role: "worker", checkout: projDir,
            vendor: "Codex", sessionName: "W1", sessionID: "w1-sid", hopBinary: hop
        )
        let orchHandle = try XCTUnwrap(orch["session"] as? String)
        let memberID = try XCTUnwrap(worker["member_id"] as? String)

        let created1 = try store.enqueue(pipeID: pipeID, title: "Draft task", body: "", request: "k1", draft: true, author: "Claude (Lead) | orch-1")
        let created2 = try store.enqueue(pipeID: pipeID, title: "Draft task", body: "", request: "k1", draft: true, author: "Claude (Lead) | orch-1")
        let taskID = try XCTUnwrap(created1["id"] as? Int)
        XCTAssertEqual(taskID, created2["id"] as? Int)

        _ = try store.editTask(pipeID: pipeID, taskID: taskID, title: "Build native Swift core", body: "## Goal\nReplace Python.")
        _ = try store.setReadiness(pipeID: pipeID, taskID: taskID, ready: true)

        let claimed = try XCTUnwrap(store.claim(worker: memberID, wait: 0))
        XCTAssertEqual(claimed.id, taskID)
        XCTAssertEqual(claimed.attempt, 1)

        _ = try store.report(worker: memberID, taskID: taskID, attempt: 1, kind: .progress, body: "Built SQLiteConnection")
        _ = try store.report(worker: memberID, taskID: taskID, attempt: 1, kind: .done, body: "All tests pass", forReview: false)
        _ = try store.report(worker: memberID, taskID: taskID, attempt: 1, kind: .done, body: "All tests pass", forReview: true)

        let reader = try SQLiteConnection.openQueryOnly(path: paths.tasksDB.path, applicationID: PipeStore.applicationID)
        let snap = try store.readSnapshot(reader, selection: BoardSelection(
            project: "personal/demo-repo", pipe: pipeID, filter: .all, taskLimit: 20, expandedTask: taskID, reportLimit: 10
        ))
        XCTAssertEqual(snap.pipes.count, 1)
        XCTAssertEqual(snap.pipes[0].waitingReview, 1)
        XCTAssertEqual(snap.attention.first?.id, taskID)
        XCTAssertEqual(snap.detail?.orchestrators.first?.id, orchHandle)
        XCTAssertEqual(snap.detail?.members.first?.id, memberID)
        XCTAssertEqual(snap.detail?.expanded?.reports.count, 2)

        _ = try store.requestChanges(pipeID: pipeID, taskID: taskID, feedback: "Add WAL stress test", memberID: memberID)
        let resumed = try XCTUnwrap(store.currentTask(worker: memberID))
        XCTAssertEqual(resumed.attempt, 2)
        XCTAssertTrue(resumed.body.contains("Add WAL stress test"))

        _ = try store.retry(pipeID: pipeID, taskID: taskID, attempt: 2)
        _ = try store.setStatus(pipeID: pipeID, taskID: taskID, status: "done")
        let cleared = try store.clearDone(pipeID: pipeID)
        XCTAssertEqual(cleared["deleted"] as? Int, 1)
    }

    func testLegacyDatabaseImportAndSafeBackup() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let legacyDir = tmp.appending(path: "legacy-toolbelt")
        let newHome = tmp.appending(path: "new-home")

        let legacyPaths = AIBoardPaths(home: legacyDir)
        let legacyPipeStore = PipeStore(paths: legacyPaths)
        let pipeID = try XCTUnwrap(legacyPipeStore.createPipe(project: "personal/demo", name: "Main")["id"] as? String)
        _ = try legacyPipeStore.enqueue(pipeID: pipeID, title: "Keep me", body: "Important brief")

        let legacyTactical = TacticalStore(paths: legacyPaths)
        var req = TacticalUpsertRequest()
        req.title = "Keep tactical"
        req.project = "demo"
        _ = try legacyTactical.save(req, creating: true)

        let newStore = PipeStore(paths: AIBoardPaths(home: newHome))
        let res = try newStore.importLegacyDatabases(from: legacyDir)
        let imported = try XCTUnwrap(res["imported"] as? [String])
        XCTAssertEqual(Set(imported), ["tasks.db", "board.db"])

        let probe = try XCTUnwrap(PipeStore.probeDatabase(at: newHome.appending(path: "tasks.db").path))
        XCTAssertEqual(probe.pipes, 1)
        XCTAssertEqual(probe.tasks, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyDir.appending(path: "tasks.db").path))
    }

    func testProjectLevelTasksAndStreamDistribution() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = AIBoardPaths(home: tmp)
        let store = PipeStore(paths: paths)

        // 1. Create a project-level task BEFORE any stream exists.
        let created = try store.createTask(
            project: "personal/alpha",
            pipeID: nil,
            title: "Project inbox idea",
            body: "## Goal\nBuild stream routing",
            request: "req-inbox-1",
            draft: false,
            author: "User"
        )
        let taskID = try XCTUnwrap(created["id"] as? Int)
        XCTAssertEqual(created["project"] as? String, "personal/alpha")
        XCTAssertTrue(created["pipe_id"] is NSNull)

        // Idempotent request replay at project level returns same task ID.
        let replay = try store.createTask(
            project: "personal/alpha", pipeID: nil,
            title: "Project inbox idea", body: "## Goal\nBuild stream routing",
            request: "req-inbox-1", draft: false, author: "User"
        )
        XCTAssertEqual(replay["id"] as? Int, taskID)

        // Snapshot shows project active with 1 unassigned Inbox task even with 0 streams.
        let reader = try SQLiteConnection.openQueryOnly(path: paths.tasksDB.path, applicationID: PipeStore.applicationID)
        let inboxSnap = try store.readSnapshot(reader, selection: BoardSelection(
            project: "personal/alpha", pipe: nil, filter: .unassigned, taskLimit: 20, expandedTask: taskID, reportLimit: 10
        ))
        XCTAssertEqual(inboxSnap.activity["personal/alpha"]?.unassigned, 1)
        XCTAssertEqual(inboxSnap.activity["personal/alpha"]?.hasActivity, true)
        XCTAssertEqual(inboxSnap.projectTasks?.unassignedCount, 1)
        XCTAssertEqual(inboxSnap.projectTasks?.tasks.first?.id, taskID)
        XCTAssertEqual(inboxSnap.projectTasks?.expanded?.body, "## Goal\nBuild stream routing")

        // Cannot start an unassigned Inbox task directly.
        XCTAssertThrowsError(try store.setStatus(pipeID: nil, taskID: taskID, status: "running"))

        // 2. Create two streams in the same project and one in another project.
        let streamA = try XCTUnwrap(store.createPipe(project: "personal/alpha", name: "Backend")["id"] as? String)
        let streamB = try XCTUnwrap(store.createPipe(project: "personal/alpha", name: "UI")["id"] as? String)
        let otherProjectStream = try XCTUnwrap(store.createPipe(project: "personal/beta", name: "Other")["id"] as? String)

        // Cross-project move must be rejected.
        XCTAssertThrowsError(try store.moveTask(taskID: taskID, toPipeID: otherProjectStream))

        // 3. Distribute task from Project Inbox -> Stream A (preserves status = queued).
        let movedA = try store.moveTask(taskID: taskID, toPipeID: streamA, expectedProject: "personal/alpha")
        XCTAssertEqual(movedA["pipe_id"] as? String, streamA)
        XCTAssertEqual(movedA["status"] as? String, "queued")

        // Worker attached to Stream A can now claim it; moving while running must fail.
        let db = try store.connect(initialize: false)
        let invA = try store.invite(pipeID: streamA)
        let memberA = try store.attachMember(db, invitation: invA, identity: SessionIdentity(vendor: "Codex", sessionName: "W1", sessionID: "sid-w1"))
        let claimed = try XCTUnwrap(store.claim(worker: memberA))
        XCTAssertEqual(claimed.id, taskID)
        XCTAssertThrowsError(try store.moveTask(taskID: taskID, toPipeID: streamB))

        // Project-level snapshot surfaces workers across streams with their nested tasks!
        let projTeamSnap = try store.readSnapshot(reader, selection: BoardSelection(
            project: "personal/alpha", pipe: nil, filter: .all, taskLimit: 20, expandedTask: nil, reportLimit: 10
        ))
        XCTAssertEqual(projTeamSnap.projectMembers.count, 1)
        XCTAssertEqual(projTeamSnap.projectMembers.first?.pipeName, "Backend")
        XCTAssertEqual(projTeamSnap.projectMembers.first?.tasks.first?.id, taskID)

        // Report blocked, then move to Stream B -> preserves task #ID and report history!
        _ = try store.report(worker: memberA, taskID: taskID, attempt: 1, kind: .blocked, body: "Needs UI copy")
        let movedB = try store.moveTask(taskID: taskID, toPipeID: streamB)
        XCTAssertEqual(movedB["pipe_id"] as? String, streamB)
        XCTAssertEqual(movedB["status"] as? String, "blocked")

        let streamBSnap = try store.readSnapshot(reader, selection: BoardSelection(
            project: "personal/alpha", pipe: streamB, filter: .all, taskLimit: 20, expandedTask: taskID, reportLimit: 10
        ))
        XCTAssertEqual(streamBSnap.detail?.tasks.first?.id, taskID)
        XCTAssertEqual(streamBSnap.detail?.tasks.first?.pipeName, "UI")
        XCTAssertEqual(streamBSnap.detail?.expanded?.reports.count, 1)

        // Return task back to Project Inbox (pipe_id = NULL).
        let backToInbox = try store.moveTask(taskID: taskID, toPipeID: nil)
        XCTAssertTrue(backToInbox["pipe_id"] is NSNull)
        let afterSnap = try store.readSnapshot(reader, selection: BoardSelection(
            project: "personal/alpha", pipe: nil, filter: .unassigned, taskLimit: 20, expandedTask: nil, reportLimit: 10
        ))
        XCTAssertEqual(afterSnap.projectTasks?.unassignedCount, 1)
    }
}
