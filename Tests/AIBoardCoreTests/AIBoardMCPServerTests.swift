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

    func testProtocolHandshakeNotificationsErrorsAndSchema() throws {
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
        XCTAssertEqual(tools.count, 12)
        for t in tools {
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
            "params": ["name": "board_take", "arguments": ["session": "A-0", "bogus": 1]]
        ]))
        XCTAssertEqual((unknownParam["error"] as? [String: Any])?["code"] as? Int, -32602)
    }

    func testAllTwelveToolsEndToEnd() throws {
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
        let pipeID = try XCTUnwrap(pipeStore.createPipe(project: "personal/repo", name: "Sprint")["id"] as? String)
        let server = AIBoardMCPServer(paths: paths, hopBinary: hop)

        let orch = try callTool(server, name: "board_bind", arguments: [
            "pipe": pipeID, "role": "orchestrator", "vendor": "Claude", "session_name": "Lead"
        ])
        let worker = try callTool(server, name: "board_bind", arguments: [
            "pipe": pipeID, "role": "worker", "checkout": proj.path,
            "vendor": "Codex", "session_name": "W1", "session_id": "mcp-w1"
        ])
        let orchSession = try XCTUnwrap(orch["session"] as? String)
        let workerSession = try XCTUnwrap(worker["session"] as? String)
        let memberID = try XCTUnwrap(worker["member_id"] as? String)

        let assigned = try callTool(server, name: "board_assign", arguments: [
            "session": orchSession, "pipe": "Sprint", "title": "MCP task", "body": "## Goal\nVerify", "draft": true, "request": "r1"
        ])
        let taskID = try XCTUnwrap(assigned["id"] as? Int)
        _ = try callTool(server, name: "board_task_update", arguments: [
            "session": orchSession, "action": "set_readiness", "pipe": "Sprint", "task": taskID, "ready": true
        ])

        let claimed = try callTool(server, name: "board_take", arguments: ["session": workerSession])
        XCTAssertEqual(claimed["receipt"] as? String, "\(taskID).1")
        let resumed = try callTool(server, name: "board_resume", arguments: ["session": workerSession])
        XCTAssertEqual(resumed["receipt"] as? String, "\(taskID).1")

        _ = WorkerTelemetryService(paths: paths).pulse(sessionID: "mcp-w1", event: .preTool, tool: "Bash(swift test)", callID: "t1")
        let wStatus = try callTool(server, name: "board_worker_status", arguments: ["session": orchSession, "target": memberID])
        XCTAssertEqual(wStatus["verdict"] as? String, "BUSY")
        let wThoughts = try callTool(server, name: "board_worker_thoughts", arguments: ["session": orchSession, "target": String(taskID)])
        XCTAssertEqual((wThoughts["thoughts"] as? [[String: Any]])?.count, 1)

        _ = try callTool(server, name: "board_report", arguments: [
            "session": workerSession, "receipt": "\(taskID).1", "kind": "done", "body": "Done", "for_review": true
        ])
        let reps = try callTool(server, name: "board_reports", arguments: ["session": orchSession, "pipe": "Sprint"])
        XCTAssertEqual((reps["reports"] as? [[String: Any]])?.count, 1)

        let pStatus = try callTool(server, name: "board_pipe_status", arguments: ["session": orchSession, "pipe": "Sprint"])
        XCTAssertEqual((pStatus["tasks"] as? [[String: Any]])?.first?["status"] as? String, "waiting_review")

        let tacAdd = try callTool(server, name: "board_tactical_upsert", arguments: [
            "action": "add", "title": "Ship Swift rewrite", "project": "ai-board", "status": "in_progress", "priority": 1
        ])
        let itemID = try XCTUnwrap(tacAdd["id"] as? String)
        XCTAssertEqual(itemID, "B-01")
        let tacOv = try callTool(server, name: "board_tactical_overview", arguments: ["project": "ai-board"])
        XCTAssertTrue((tacOv["text"] as? String ?? "").contains("Ship Swift rewrite"))
    }
}
