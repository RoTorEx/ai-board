@testable import AIBoardCore
import Foundation
import XCTest

final class AIBoardMCPServerTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "aiboard-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func send(_ server: AIBoardMCPServer, _ object: [String: Any]) throws -> [String: Any]? {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let out = server.handleRequestData(data) else { return nil }
        return try JSONSerialization.jsonObject(with: out) as? [String: Any]
    }

    private func callTool(_ server: AIBoardMCPServer, name: String, arguments: [String: Any]) throws -> [String: Any] {
        let resp = try XCTUnwrap(send(server, [
            "jsonrpc": "2.0", "id": 10, "method": "tools/call",
            "params": ["name": name, "arguments": arguments]
        ]))
        let result = try XCTUnwrap(resp["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, false, "Tool \(name) returned error: \(result)")
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func testProtocolHandshakeNotificationsErrorsAndCompactSchemaBudget() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let server = AIBoardMCPServer(paths: AIBoardPaths(home: tmp))

        let initResp = try XCTUnwrap(send(server, [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": "2024-11-05"]
        ]))
        let initRes = try XCTUnwrap(initResp["result"] as? [String: Any])
        XCTAssertEqual(initRes["protocolVersion"] as? String, "2024-11-05")
        let serverInfo = try XCTUnwrap(initRes["serverInfo"] as? [String: Any])
        XCTAssertEqual(serverInfo["name"] as? String, "ai-board")

        XCTAssertNil(try send(server, ["jsonrpc": "2.0", "method": "notifications/initialized"]))
        XCTAssertNil(try send(server, ["jsonrpc": "2.0", "method": "notifications/cancelled"]))

        let ping = try XCTUnwrap(send(server, ["jsonrpc": "2.0", "id": 2, "method": "ping"]))
        XCTAssertNotNil(ping["result"] as? [String: Any])

        let listResp = try XCTUnwrap(send(server, ["jsonrpc": "2.0", "id": 3, "method": "tools/list"]))
        let listRes = try XCTUnwrap(listResp["result"] as? [String: Any])
        let tools = try XCTUnwrap(listRes["tools"] as? [[String: Any]])
        let names = tools.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["board_session", "board_tasks", "board_worker", "board_tactical"])

        // Enforce compact schema budget: <= 3,600 compact bytes (guarantees <= 4,000 bytes even with pretty spacing / <= 1,000 tokens).
        let toolsData = try JSONSerialization.data(withJSONObject: tools, options: [.sortedKeys])
        XCTAssertLessThanOrEqual(toolsData.count, 3600, "MCP tools schema exceeded 3,600 compact byte budget: \(toolsData.count) bytes")

        for t in tools {
            let schema = try XCTUnwrap(t["inputSchema"] as? [String: Any])
            XCTAssertEqual(schema["type"] as? String, "object")
            XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
            XCTAssertEqual(schema["required"] as? [String], ["action"])
            let ann = try XCTUnwrap(t["annotations"] as? [String: Any])
            XCTAssertEqual(ann["openWorldHint"] as? Bool, false)
            XCTAssertNotNil(ann["readOnlyHint"])
            XCTAssertNotNil(ann["destructiveHint"])
            XCTAssertNotNil(ann["idempotentHint"])
        }

        let badJSON = server.handleRequestData(Data("not json".utf8))
        let badObj = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(badJSON)) as? [String: Any])
        XCTAssertEqual((badObj["error"] as? [String: Any])?["code"] as? Int, -32700)

        let unknownMethod = try XCTUnwrap(send(server, ["jsonrpc": "2.0", "id": 4, "method": "no/such"]))
        XCTAssertEqual((unknownMethod["error"] as? [String: Any])?["code"] as? Int, -32601)

        let unknownTool = try XCTUnwrap(send(server, [
            "jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": ["name": "does_not_exist", "arguments": [:]]
        ]))
        XCTAssertEqual((unknownTool["error"] as? [String: Any])?["code"] as? Int, -32602)

        let unknownParam = try XCTUnwrap(send(server, [
            "jsonrpc": "2.0", "id": 6, "method": "tools/call",
            "params": ["name": "board_session", "arguments": ["action": "take", "session": UUIDv7.generate(), "bogus": 1]]
        ]))
        XCTAssertEqual((unknownParam["error"] as? [String: Any])?["code"] as? Int, -32602)
    }

    func testAllFourCompactToolsEndToEnd() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let proj = tmp.appending(path: "repo")
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        let hop = tmp.appending(path: "hop")
        try """
        #!/bin/sh
        echo '[{"scope":"personal","name":"repo","path":"\(proj.path)","available":true,"jump_root":false}]'
        """.write(to: hop, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hop.path)

        let paths = AIBoardPaths(home: tmp.appending(path: "home"))
        let pipeStore = PipeStore(paths: paths)
        let projRow = try pipeStore.ensureProject(hopKey: "personal/repo", name: "repo", scope: "personal")
        let streamID = try XCTUnwrap(pipeStore.createStream(project: projRow.id, name: "Sprint", hopBinary: hop)["id"] as? String)
        let server = AIBoardMCPServer(paths: paths, hopBinary: hop)

        // Universal target binding with pure UUIDv7 (stream orchestrator + worker)
        let orch = try callTool(server, name: "board_session", arguments: [
            "action": "bind", "target": streamID, "role": "orchestrator", "vendor": "Claude", "session_name": "Lead"
        ])
        let worker = try callTool(server, name: "board_session", arguments: [
            "action": "bind", "target": streamID, "role": "worker", "checkout": proj.path,
            "vendor": "Codex", "session_name": "W1", "session_id": "mcp-w1"
        ])
        let orchSession = try XCTUnwrap(orch["session"] as? String)
        let workerSession = try XCTUnwrap(worker["session"] as? String)
        let memberID = try XCTUnwrap(worker["member_id"] as? String)
        XCTAssertTrue(UUIDv7.isUUID(orchSession))
        XCTAssertTrue(UUIDv7.isUUID(workerSession))
        XCTAssertTrue(UUIDv7.isUUID(memberID))

        let assigned = try callTool(server, name: "board_tasks", arguments: [
            "action": "assign", "session": orchSession, "pipe": "Sprint",
            "title": "MCP task", "body": "## Goal\nVerify", "draft": true, "request": "r1"
        ])
        let taskID = try XCTUnwrap(assigned["id"] as? String)
        XCTAssertTrue(UUIDv7.isUUID(taskID))
        XCTAssertEqual(assigned["seq"] as? Int, 1)

        // Edit using per-project #seq string, then mark ready using task UUIDv7!
        _ = try callTool(server, name: "board_tasks", arguments: [
            "action": "edit", "session": orchSession, "pipe": "Sprint",
            "task": "#1", "title": "MCP task v2", "body": "## Goal\nVerify compact MCP"
        ])
        _ = try callTool(server, name: "board_tasks", arguments: [
            "action": "set_readiness", "session": orchSession, "pipe": "Sprint", "task": taskID, "ready": true
        ])

        let claimed = try callTool(server, name: "board_session", arguments: ["action": "take", "session": workerSession])
        XCTAssertEqual(claimed["id"] as? String, taskID)
        XCTAssertEqual(claimed["seq"] as? Int, 1)
        XCTAssertEqual(claimed["receipt"] as? String, "\(taskID).1")
        let resumed = try callTool(server, name: "board_session", arguments: ["action": "resume", "session": workerSession])
        XCTAssertEqual(resumed["receipt"] as? String, "\(taskID).1")

        _ = WorkerTelemetryService(paths: paths).pulse(sessionID: "mcp-w1", event: .preTool, tool: "Bash(swift test)", callID: "t1")
        let wStatus = try callTool(server, name: "board_worker", arguments: ["action": "status", "session": orchSession, "target": memberID])
        XCTAssertEqual(wStatus["verdict"] as? String, "BUSY")
        let wThoughts = try callTool(server, name: "board_worker", arguments: ["action": "thoughts", "session": orchSession, "target": taskID])
        XCTAssertEqual((wThoughts["thoughts"] as? [[String: Any]])?.count, 1)

        _ = try callTool(server, name: "board_tasks", arguments: [
            "action": "report", "session": workerSession, "receipt": "\(taskID).1", "kind": "done", "body": "Done", "for_review": true
        ])
        let reps = try callTool(server, name: "board_tasks", arguments: ["action": "reports", "session": orchSession, "pipe": "Sprint"])
        XCTAssertEqual((reps["reports"] as? [[String: Any]])?.count, 1)

        let pStatus = try callTool(server, name: "board_session", arguments: ["action": "status", "session": orchSession, "pipe": "Sprint"])
        XCTAssertEqual((pStatus["tasks"] as? [[String: Any]])?.first?["status"] as? String, "waiting_review")

        // Also exercise request_changes, set_status, and delete on a second task
        let second = try callTool(server, name: "board_tasks", arguments: [
            "action": "assign", "session": orchSession, "pipe": "Sprint", "title": "Throwaway", "body": "Body"
        ])
        let secondID = try XCTUnwrap(second["id"] as? String)
        XCTAssertEqual(second["seq"] as? Int, 2)
        _ = try callTool(server, name: "board_tasks", arguments: [
            "action": "request_changes", "session": orchSession, "pipe": "Sprint", "task": secondID, "body": "Add test"
        ])
        _ = try callTool(server, name: "board_tasks", arguments: [
            "action": "set_status", "session": orchSession, "pipe": "Sprint", "task": secondID, "status": "done"
        ])
        _ = try callTool(server, name: "board_tasks", arguments: [
            "action": "delete", "session": orchSession, "pipe": "Sprint", "task": secondID
        ])

        // Project-level Inbox assign + move to stream via universal Project UUIDv7 target bind
        let projOrch = try callTool(server, name: "board_session", arguments: [
            "action": "bind", "target": projRow.id, "vendor": "Claude", "session_name": "PM"
        ])
        XCTAssertEqual(projOrch["scope"] as? String, "project")
        let projOrchSession = try XCTUnwrap(projOrch["session"] as? String)
        let inboxTask = try callTool(server, name: "board_tasks", arguments: [
            "action": "assign", "session": projOrchSession, "title": "Project-level brief", "body": "Route later"
        ])
        let inboxID = try XCTUnwrap(inboxTask["id"] as? String)
        XCTAssertTrue(inboxTask["stream_id"] is NSNull)
        let movedTask = try callTool(server, name: "board_tasks", arguments: [
            "action": "move", "session": projOrchSession, "task": inboxID, "pipe": "Sprint"
        ])
        XCTAssertEqual(movedTask["stream_id"] as? String, streamID)

        let createdStream = try callTool(server, name: "board_session", arguments: [
            "action": "create_stream", "session": projOrchSession, "pipe": "QA"
        ])
        XCTAssertEqual(createdStream["name"] as? String, "QA")
        XCTAssertTrue(UUIDv7.isUUID(try XCTUnwrap(createdStream["id"] as? String)))

        // Tactical board (tactical.db): add, set, overview, done, archive
        let tacAdd = try callTool(server, name: "board_tactical", arguments: [
            "action": "add", "title": "Ship compact MCP", "project": "ai-board", "status": "in_progress", "priority": 1
        ])
        let itemID = try XCTUnwrap(tacAdd["id"] as? String)
        XCTAssertEqual(itemID, "B-01")
        _ = try callTool(server, name: "board_tactical", arguments: [
            "action": "set", "id": itemID, "next": ["Register in all clients"]
        ])
        let tacOv = try callTool(server, name: "board_tactical", arguments: ["action": "overview", "project": "ai-board"])
        XCTAssertTrue((tacOv["text"] as? String ?? "").contains("Ship compact MCP"))
        _ = try callTool(server, name: "board_tactical", arguments: [
            "action": "done", "id": itemID, "verified": true, "evidence": ["Schema <= 4000 bytes"]
        ])
        let tacArch = try callTool(server, name: "board_tactical", arguments: ["action": "archive", "id": itemID])
        XCTAssertEqual((tacArch["archived"] as? [String])?.first, itemID)
    }
}
