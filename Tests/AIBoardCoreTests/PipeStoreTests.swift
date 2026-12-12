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

    func testHopDomainCatalogUsesUnqualifiedListAndSkipsArchives() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let hop = tmp.appending(path: "hop")
        let script = """
        #!/bin/sh
        [ "$*" = "list --json" ] || exit 2
        cat <<'EOF'
        [
          {"domain":"personal","name":"demo","path":"/a","available":true,"jump_root":false},
          {"domain":"work","name":"demo","path":"/b","available":true,"jump_root":false},
          {"domain":"work-archive","name":"old","path":"/c","available":true,"jump_root":false},
          {"domain":"personal-archive","name":"old","path":"/d","available":true,"jump_root":false},
          {"domain":"personal","name":"root","path":"/e","available":true,"jump_root":true},
          {"domain":"work","name":"offline","path":"/f","available":false,"jump_root":false}
        ]
        EOF
        """
        try script.write(to: hop, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hop.path)
        let catalog = PipeStore.projectsFromHop(hopBinary: hop)
        XCTAssertNil(catalog.hopError)
        XCTAssertEqual(catalog.projects.map(\.hopKey), ["personal/demo", "work/demo"])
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
        let hop = try makeFakeHop(in: tmp, projects: [("personal", "demo-repo", projDir)])

        let paths = AIBoardPaths(home: tmp.appending(path: "home"))
        let store = PipeStore(paths: paths)
        let projRow = try store.ensureProject(hopKey: "personal/demo-repo", name: "demo-repo", scope: "personal")
        XCTAssertTrue(UUIDv7.isUUID(projRow.id))
        // Idempotent ensureProject returns the exact same UUIDv7.
        XCTAssertEqual(try store.ensureProject(hopKey: "personal/demo-repo").id, projRow.id)

        let streamID = try XCTUnwrap(store.createStream(project: projRow.id, name: "Core", hopBinary: hop)["id"] as? String)
        XCTAssertTrue(UUIDv7.isUUID(streamID))

        // Universal target binding: passing Project UUID binds a project orchestrator; passing Stream UUID binds a worker (or stream orchestrator).
        let projOrch = try store.bindAgent(
            target: projRow.id,
            vendor: "Claude", sessionName: "PM", sessionID: "orch-proj", hopBinary: hop
        )
        XCTAssertEqual(projOrch["role"] as? String, "orchestrator")
        XCTAssertEqual(projOrch["scope"] as? String, "project")
        XCTAssertEqual(projOrch["project_id"] as? String, projRow.id)
        let orchHandle = try XCTUnwrap(projOrch["session"] as? String)
        XCTAssertTrue(UUIDv7.isUUID(orchHandle))

        let worker = try store.bindAgent(
            target: streamID, role: "worker", checkout: projDir,
            vendor: "Codex", sessionName: "W1", sessionID: "w1-sid", hopBinary: hop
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
        let projBDir = tmp.appending(path: "beta")
        try FileManager.default.createDirectory(at: projADir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projBDir, withIntermediateDirectories: true)
        let hop = try makeFakeHop(in: tmp, projects: [
            ("personal", "alpha", projADir),
            ("personal", "beta", projBDir)
        ])
        let paths = AIBoardPaths(home: tmp.appending(path: "home"))
        let store = PipeStore(paths: paths)

        // 1. Project Alpha gets #1 and #2; Project Beta independently starts at #1!
        let a1 = try store.createTask(project: "personal/alpha", streamID: nil, title: "Alpha inbox idea", body: "## Goal\nBuild routing", request: "req-1", draft: false, author: "User", hopBinary: hop)
        let a2 = try store.createTask(project: "personal/alpha", streamID: nil, title: "Alpha second task", body: "Second brief", hopBinary: hop)
        let b1 = try store.createTask(project: "personal/beta", streamID: nil, title: "Beta first task", body: "Beta brief", hopBinary: hop)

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
        let streamA = try XCTUnwrap(store.createStream(project: alphaProjID, name: "Backend", hopBinary: hop)["id"] as? String)
        let streamB = try XCTUnwrap(store.createStream(project: alphaProjID, name: "UI", hopBinary: hop)["id"] as? String)
        let otherProjectStream = try XCTUnwrap(store.createStream(project: "personal/beta", name: "Other", hopBinary: hop)["id"] as? String)

        // Cross-project move must be rejected.
        XCTAssertThrowsError(try store.moveTask(taskRef: taskID, toStreamSelector: otherProjectStream))

        // 3. Distribute task from Project Inbox -> Stream A (preserves UUID + #seq + status).
        let movedA = try store.moveTask(taskRef: taskID, toStreamSelector: streamA, expectedProjectID: alphaProjID)
        XCTAssertEqual(movedA["stream_id"] as? String, streamA)
        XCTAssertEqual(movedA["status"] as? String, "queued")

        // Bind a worker to Stream A, claim the task; moving while running must fail.
        let worker = try store.bindAgent(target: streamA, role: "worker", checkout: projADir, vendor: "Codex", sessionName: "W1", sessionID: "sid-w1", hopBinary: hop)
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
