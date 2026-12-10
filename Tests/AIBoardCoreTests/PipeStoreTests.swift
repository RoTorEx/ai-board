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
}
