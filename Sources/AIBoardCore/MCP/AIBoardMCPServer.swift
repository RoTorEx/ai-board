import Foundation

/// Zero-dependency Model Context Protocol (MCP) stdio server (JSON-RPC 2.0, newline-delimited JSON)
/// built directly on `AIBoardCore` (modeled on `VoxrayMCPServer.swift`).
public final class AIBoardMCPServer: @unchecked Sendable {
    public static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    public static let defaultProtocolVersion = "2024-11-05"
    public static let maxRequestBytes = 4 * 1024 * 1024

    public let paths: AIBoardPaths
    public let pipeStore: PipeStore
    public let tacticalStore: TacticalStore
    public let telemetry: WorkerTelemetryService
    public let hopBinary: URL

    public init(paths: AIBoardPaths = AIBoardPaths(), hopBinary: URL = AIBoardPaths.defaultHopBinary) {
        self.paths = paths
        self.pipeStore = PipeStore(paths: paths)
        self.tacticalStore = TacticalStore(paths: paths)
        self.telemetry = WorkerTelemetryService(paths: paths)
        self.hopBinary = hopBinary
    }

    /// Runs the blocking newline-delimited JSON-RPC 2.0 stdio loop until stdin reaches EOF.
    /// Diagnostics go exclusively to stderr; stdout emits strictly valid single-line JSON-RPC frames.
    public func serveStdio() {
        while let line = readLine(strippingNewline: true) {
            if line.utf8.count > Self.maxRequestBytes {
                var frame = makeErrorResponse(id: NSNull(), code: -32600, message: "Request exceeds maximum allowed size")
                frame.append(0x0A)
                FileHandle.standardOutput.write(frame)
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let requestData = trimmed.data(using: .utf8) else { continue }
            if let responseData = handleRequestData(requestData) {
                var frame = responseData
                frame.append(0x0A)
                FileHandle.standardOutput.write(frame)
            }
        }
    }

    /// Deterministic in-process handler for unit tests and `serveStdio()`.
    /// Returns `nil` for notifications (which must emit zero stdout bytes).
    public func handleRequestData(_ data: Data) -> Data? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return makeErrorResponse(id: NSNull(), code: -32700, message: "Parse error: invalid JSON")
        }
        let id = obj["id"]
        guard (obj["jsonrpc"] as? String) == "2.0", let method = obj["method"] as? String else {
            return makeErrorResponse(id: id ?? NSNull(), code: -32600, message: "Invalid Request")
        }

        if id == nil || method.hasPrefix("notifications/") {
            return nil
        }
        let requestID = id!

        if let rawParams = obj["params"], !(rawParams is [String: Any]) && !(rawParams is NSNull) {
            return makeErrorResponse(id: requestID, code: -32602, message: "Invalid params: expected JSON object")
        }
        let params = (obj["params"] as? [String: Any]) ?? [:]

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String
            let negotiated = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil } ?? Self.defaultProtocolVersion
            return makeSuccessResponse(id: requestID, result: [
                "protocolVersion": negotiated,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "ai-board", "version": AIBoardMetadata.version]
            ])

        case "ping":
            return makeSuccessResponse(id: requestID, result: [:])

        case "tools/list":
            return makeSuccessResponse(id: requestID, result: ["tools": Self.makeToolDefinitions()])

        case "tools/call":
            guard let toolName = params["name"] as? String, !toolName.isEmpty else {
                return makeErrorResponse(id: requestID, code: -32602, message: "Invalid params: 'name' must be a non-empty string")
            }
            guard let schema = Self.toolSchemasByName[toolName] else {
                return makeErrorResponse(id: requestID, code: -32602, message: "Unknown tool: \(toolName)")
            }
            let arguments: [String: Any]
            if let rawArgs = params["arguments"], !(rawArgs is NSNull) {
                guard let dict = rawArgs as? [String: Any] else {
                    return makeErrorResponse(id: requestID, code: -32602, message: "Invalid params: 'arguments' must be a JSON object")
                }
                arguments = dict
            } else {
                arguments = [:]
            }
            let unknown = Set(arguments.keys).subtracting(schema).sorted()
            if !unknown.isEmpty {
                return makeErrorResponse(id: requestID, code: -32602, message: "Invalid params: unknown parameter(s) \(unknown.joined(separator: ", "))")
            }
            do {
                let payload = try callTool(name: toolName, arguments: arguments)
                let text = encodeCompactJSON(payload)
                return makeSuccessResponse(id: requestID, result: [
                    "content": [["type": "text", "text": text]],
                    "isError": false
                ])
            } catch {
                return makeSuccessResponse(id: requestID, result: [
                    "content": [["type": "text", "text": error.localizedDescription]],
                    "isError": true
                ])
            }

        default:
            return makeErrorResponse(id: requestID, code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: - Tool Dispatch

    private func callTool(name: String, arguments: [String: Any]) throws -> Any {
        switch name {
        case "board_bind":
            let pipeID = try optString(arguments, "pipe")
            let workerInv = try optString(arguments, "worker")
            let project = try optString(arguments, "project")
            let count = [pipeID, workerInv, project].compactMap { $0 }.count
            guard count == 1 else {
                throw BoardError(message: "provide exactly one of 'pipe', 'worker', or 'project'")
            }
            let checkout = try optString(arguments, "checkout").map { AIBoardPaths.standardize($0) }
            return try pipeStore.bindAgent(
                pipeSelector: pipeID,
                workerInvitation: workerInv,
                projectSelector: project,
                role: try optString(arguments, "role"),
                checkout: checkout,
                vendor: try optString(arguments, "vendor"),
                sessionName: try optString(arguments, "session_name"),
                sessionID: try optString(arguments, "session_id"),
                journalPath: try optString(arguments, "journal"),
                hopBinary: hopBinary
            )

        case "board_pipe_status":
            let session = try optString(arguments, "session")
            let project = try optString(arguments, "project")
            let pipeSel = try optString(arguments, "pipe")
            let after = try optInt(arguments, "after", default: 0)
            let limit = try optInt(arguments, "limit", default: 25)
            let includeTasks = try optBool(arguments, "include_tasks", default: pipeSel != nil)

            let db = try pipeStore.connect(initialize: false)
            if let session {
                let scope = try pipeStore.readBinding(db, handle: session)
                let base = try pipeStore.agentStatus(db, scope: scope)
                if pipeSel != nil || (includeTasks && !scope.isWorker && scope.pipe != nil) {
                    let pipeID = try pipeStore.resolvePipe(db, scope: scope, selector: pipeSel)
                    let page = try pipeStore.taskPage(db, pipeID: pipeID, after: after, limit: limit, includeDrafts: !scope.isWorker)
                    var out: [String: Any] = [
                        "status": base,
                        "pipe_id": pipeID,
                        "workers": try telemetry.pipeWorkerSummaries(db: db, pipeID: pipeID).map { $0.toJSONObject() }
                    ]
                    out["tasks"] = page["tasks"]
                    out["cursor"] = page["cursor"]
                    return out
                }
                return ["status": base]
            }
            let view = try pipeStore.overviewJSON(project: project, selectedPipe: pipeSel)
            var out: [String: Any] = ["pipes": view["pipes"] ?? []]
            if let pipeSel, includeTasks {
                let page = try pipeStore.taskPage(db, pipeID: pipeSel, after: after, limit: limit, includeDrafts: true)
                out["pipe_id"] = pipeSel
                out["workers"] = try telemetry.pipeWorkerSummaries(db: db, pipeID: pipeSel).map { $0.toJSONObject() }
                out["tasks"] = page["tasks"]
                out["cursor"] = page["cursor"]
            }
            return out

        case "board_take":
            let session = try reqString(arguments, "session")
            let wait = try optDouble(arguments, "wait", default: 0)
            let checkout = try optString(arguments, "checkout")
            let db = try pipeStore.connect(initialize: false)
            let scope = try pipeStore.readBinding(db, handle: session)
            let targetDir = checkout.map { AIBoardPaths.standardize($0) } ?? scope.checkout.map { URL(fileURLWithPath: $0) }
            let worker = try pipeStore.validateWorkerBinding(db, scope: scope, currentDirectory: targetDir)
            do {
                if let task = try pipeStore.claim(worker: worker, wait: wait) {
                    return ["receipt": task.receipt, "title": task.title, "body": task.body]
                }
                return ["state": "idle"]
            } catch let err as BoardError where err.isRunningTaskConflict {
                throw BoardError(message: "this worker already has a running task; call board_resume with session \(session)")
            }

        case "board_resume":
            let session = try reqString(arguments, "session")
            let checkout = try optString(arguments, "checkout")
            let db = try pipeStore.connect(initialize: false)
            let scope = try pipeStore.readBinding(db, handle: session)
            let targetDir = checkout.map { AIBoardPaths.standardize($0) } ?? scope.checkout.map { URL(fileURLWithPath: $0) }
            let worker = try pipeStore.validateWorkerBinding(db, scope: scope, currentDirectory: targetDir)
            if let task = try pipeStore.currentTask(worker: worker) {
                return ["receipt": task.receipt, "title": task.title, "body": task.body]
            }
            return ["state": "idle"]

        case "board_report":
            let session = try reqString(arguments, "session")
            let receipt = try TaskReceipt.parse(try reqString(arguments, "receipt"))
            let kindRaw = try reqString(arguments, "kind")
            guard let kind = ReportKind(rawValue: kindRaw) else {
                throw BoardError(message: "kind must be progress, blocked, or done")
            }
            let body = try reqString(arguments, "body")
            let forReview = try optBool(arguments, "for_review", default: false)
            let checkout = try optString(arguments, "checkout")
            let db = try pipeStore.connect(initialize: false)
            let scope = try pipeStore.readBinding(db, handle: session)
            let targetDir = checkout.map { AIBoardPaths.standardize($0) } ?? scope.checkout.map { URL(fileURLWithPath: $0) }
            let worker = try pipeStore.validateWorkerBinding(db, scope: scope, currentDirectory: targetDir)
            return try pipeStore.report(worker: worker, taskID: receipt.taskID, attempt: receipt.attempt, kind: kind, body: body, forReview: forReview)

        case "board_assign":
            let session = try optString(arguments, "session")
            let pipeSel = try reqString(arguments, "pipe")
            let title = try reqString(arguments, "title")
            let draft = try optBool(arguments, "draft", default: false)
            let body = (arguments["body"] as? String) ?? ""
            if arguments["body"] != nil && !(arguments["body"] is String) {
                throw BoardError(message: "parameter 'body' must be a string")
            }
            let requestKey = try optString(arguments, "request")
            let db = try pipeStore.connect(initialize: false)
            let scope = try session.map { try pipeStore.readBinding(db, handle: $0) }
            if scope?.isWorker == true {
                throw BoardError(message: "board_assign requires an orchestrator binding")
            }
            let pipeID = try scope.map { try pipeStore.resolvePipe(db, scope: $0, selector: pipeSel) } ?? pipeSel
            let author = scope?.author ?? session.map { SessionIdentity(vendor: "Unknown vendor", sessionName: "Unnamed session", sessionID: $0).label } ?? "MCP"
            return try pipeStore.enqueue(pipeID: pipeID, title: title, body: body, request: requestKey, draft: draft, author: author)

        case "board_task_update":
            let action = try reqString(arguments, "action")
            let pipeSel = try reqString(arguments, "pipe")
            let taskID = try optInt(arguments, "task", default: 0)
            guard taskID >= 1 else { throw BoardError(message: "parameter 'task' must be a positive integer") }
            let session = try optString(arguments, "session")
            let db = try pipeStore.connect(initialize: false)
            let scope = try session.map { try pipeStore.readBinding(db, handle: $0) }
            if scope?.isWorker == true {
                throw BoardError(message: "board_task_update requires an orchestrator binding")
            }
            let pipeID = try scope.map { try pipeStore.resolvePipe(db, scope: $0, selector: pipeSel) } ?? pipeSel
            switch action {
            case "edit":
                let title = try reqString(arguments, "title")
                let body = (arguments["body"] as? String) ?? ""
                return try pipeStore.editTask(pipeID: pipeID, taskID: taskID, title: title, body: body)
            case "set_readiness":
                guard arguments["ready"] != nil && !(arguments["ready"] is NSNull) else {
                    throw BoardError(message: "parameter 'ready' (boolean) is required for set_readiness")
                }
                let ready = try optBool(arguments, "ready", default: false)
                return try pipeStore.setReadiness(pipeID: pipeID, taskID: taskID, ready: ready)
            case "request_changes":
                let feedback = try reqString(arguments, "body")
                return try pipeStore.requestChanges(pipeID: pipeID, taskID: taskID, feedback: feedback, memberID: try optString(arguments, "agent"))
            case "set_status":
                let rawStatus = try reqString(arguments, "status")
                guard let status = TaskStatus(rawValue: rawStatus) else {
                    throw BoardError(message: "invalid status '\(rawStatus)'")
                }
                return try pipeStore.setStatus(pipeID: pipeID, taskID: taskID, status: status.databaseValue, memberID: try optString(arguments, "agent"))
            case "delete":
                return try pipeStore.deleteTask(pipeID: pipeID, taskID: taskID)
            default:
                throw BoardError(message: "unsupported action '\(action)'")
            }

        case "board_reports":
            let session = try optString(arguments, "session")
            let pipeSel = try optString(arguments, "pipe")
            let after = try optInt(arguments, "after", default: 0)
            let limit = try optInt(arguments, "limit", default: 25)
            let wait = try optDouble(arguments, "wait", default: 0)
            let db = try pipeStore.connect(initialize: false)
            let scope = try session.map { try pipeStore.readBinding(db, handle: $0) }
            let pipeID = try scope.map { try pipeStore.resolvePipe(db, scope: $0, selector: pipeSel) } ?? pipeSel
            guard let pipeID else { throw BoardError(message: "provide a pipe ID") }
            let res = try pipeStore.reports(pipeID: pipeID, after: after, limit: limit, wait: wait)
            let workers = try telemetry.pipeWorkerSummaries(db: db, pipeID: pipeID).map { $0.toJSONObject() }
            let reps = res.reports.map {
                ["id": $0.id, "task_id": $0.taskId, "title": $0.title, "attempt": $0.attempt, "kind": $0.kind, "body": $0.body, "at": $0.atRaw] as [String: Any]
            }
            return ["reports": reps, "cursor": res.cursor, "workers": workers]

        case "board_worker_status":
            let session = try optString(arguments, "session")
            let target = try optString(arguments, "target")
            let pipeSel = try optString(arguments, "pipe")
            let db = try pipeStore.connect(initialize: false)
            let scope = try session.map { try pipeStore.readBinding(db, handle: $0) }
            if let target {
                let snap = try telemetry.peek(db: db, target: target, after: 0, limit: 1, scope: scope)
                return snap.toJSONObject(includeThoughts: false)
            }
            let pipeID = try scope.map { try pipeStore.resolvePipe(db, scope: $0, selector: pipeSel) } ?? pipeSel
            guard let pipeID else { throw BoardError(message: "provide 'target' or 'pipe'") }
            let summaries = try telemetry.pipeWorkerSummaries(db: db, pipeID: pipeID)
            var refreshed: [[String: Any]] = []
            for s in summaries {
                let snap = try telemetry.peek(db: db, target: s.memberID, after: 0, limit: 1, scope: scope)
                refreshed.append(snap.toJSONObject(includeThoughts: false))
            }
            return ["pipe_id": pipeID, "workers": refreshed]

        case "board_worker_thoughts":
            let target = try reqString(arguments, "target")
            let session = try optString(arguments, "session")
            let after = try optInt(arguments, "after", default: 0)
            let limit = try optInt(arguments, "limit", default: 10)
            let db = try pipeStore.connect(initialize: false)
            let scope = try session.map { try pipeStore.readBinding(db, handle: $0) }
            let snap = try telemetry.peek(db: db, target: target, after: after, limit: limit, scope: scope)
            return snap.toJSONObject(includeThoughts: true)

        case "board_tactical_overview":
            let itemID = try optString(arguments, "id")
            let project = try optString(arguments, "project")
            let zoom = try optString(arguments, "zoom") ?? (itemID != nil ? "item" : (project != nil ? "features" : "focus"))
            let showAll = try optBool(arguments, "all", default: false)
            guard ["focus", "features", "business", "item"].contains(zoom) else {
                throw BoardError(message: "zoom must be focus, features, business, or item")
            }
            if (zoom == "item") != (itemID != nil) { throw BoardError(message: "zoom='item' requires 'id'") }
            if project != nil && zoom != "features" && zoom != "business" {
                throw BoardError(message: "'project' requires zoom='features' or 'business'")
            }
            if showAll && zoom != "focus" { throw BoardError(message: "'all' is only valid for zoom='focus'") }
            let rendered = try tacticalStore.render(zoom: zoom, project: project, itemID: itemID, showAll: showAll)
            var out: [String: Any] = ["zoom": zoom, "project": project as Any, "id": itemID as Any, "text": rendered]
            if zoom == "item", let itemID {
                let db = try tacticalStore.connect()
                out["item"] = try tacticalStore.getItem(db, id: itemID).toJSONObject()
            }
            return out

        case "board_tactical_upsert":
            let action = try reqString(arguments, "action")
            let actor = try optString(arguments, "actor") ?? ProcessInfo.processInfo.environment["AI_BOARD_ACTOR"] ?? "mcp"
            if action == "archive" {
                var ids = try optStringArray(arguments, "ids") ?? []
                if ids.isEmpty, let single = try optString(arguments, "id") { ids = [single] }
                let archived = try tacticalStore.archive(
                    ids: ids, project: try optString(arguments, "project"),
                    before: try optString(arguments, "before"), actor: actor
                )
                return ["action": "archive", "archived": archived]
            }
            guard action == "add" || action == "set" || action == "done" else {
                throw BoardError(message: "unsupported tactical action '\(action)'")
            }
            var req = TacticalUpsertRequest()
            req.id = (action == "set" || action == "done") ? try reqString(arguments, "id") : try optString(arguments, "id")
            req.project = try optString(arguments, "project")
            if let rawLevel = try optString(arguments, "level") {
                guard let lvl = TacticalLevel(rawValue: rawLevel) else { throw BoardError(message: "invalid level '\(rawLevel)'") }
                req.level = lvl
            }
            req.parentID = try optString(arguments, "parent_id")
            req.title = try optString(arguments, "title")
            if action == "done" {
                req.status = (try optBool(arguments, "verified", default: false)) ? .verified : .done
            } else if let rawStatus = try optString(arguments, "status") {
                guard let st = TacticalStatus(rawValue: rawStatus) else { throw BoardError(message: "invalid status '\(rawStatus)'") }
                req.status = st
            }
            if arguments["priority"] != nil && !(arguments["priority"] is NSNull) {
                let p = try optInt(arguments, "priority", default: 0)
                guard (1...5).contains(p) else {
                    throw BoardError(message: "priority must be an integer between 1 and 5")
                }
                req.priority = p
            }
            req.owner = try optString(arguments, "owner")
            req.ref = try optString(arguments, "ref")
            req.briefPath = try optString(arguments, "brief_path")
            req.sessionID = try optString(arguments, "session_id")
            req.target = try optString(arguments, "target")
            req.evidence = try optStringArray(arguments, "evidence") ?? []
            req.next = try optStringArray(arguments, "next") ?? []
            req.clearEvidence = try optBool(arguments, "clear_evidence", default: false)
            req.clearNext = try optBool(arguments, "clear_next", default: false)
            req.milestones = try optString(arguments, "milestones")
            req.actor = actor
            let saved = try tacticalStore.save(req, creating: action == "add", actionOverride: action == "done" ? req.status?.rawValue : nil)
            return ["action": action, "id": saved.id, "item": saved.toJSONObject()]

        default:
            throw BoardError(message: "Unknown tool: \(name)")
        }
    }

    // MARK: - Argument Extractors

    private func reqString(_ args: [String: Any], _ key: String) throws -> String {
        guard let v = args[key] as? String, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BoardError(message: "parameter '\(key)' must be a non-empty string")
        }
        return v
    }

    private func optString(_ args: [String: Any], _ key: String) throws -> String? {
        guard let raw = args[key], !(raw is NSNull) else { return nil }
        guard let v = raw as? String else { throw BoardError(message: "parameter '\(key)' must be a string") }
        return v
    }

    private func optInt(_ args: [String: Any], _ key: String, default fallback: Int) throws -> Int {
        guard let raw = args[key], !(raw is NSNull) else { return fallback }
        if let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            throw BoardError(message: "parameter '\(key)' must be an integer")
        }
        guard let v = raw as? Int else { throw BoardError(message: "parameter '\(key)' must be an integer") }
        return v
    }

    private func optDouble(_ args: [String: Any], _ key: String, default fallback: Double) throws -> Double {
        guard let raw = args[key], !(raw is NSNull) else { return fallback }
        if let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            throw BoardError(message: "parameter '\(key)' must be a number")
        }
        if let v = raw as? Double { return v }
        if let v = raw as? Int { return Double(v) }
        throw BoardError(message: "parameter '\(key)' must be a number")
    }

    private func optBool(_ args: [String: Any], _ key: String, default fallback: Bool) throws -> Bool {
        guard let raw = args[key], !(raw is NSNull) else { return fallback }
        guard let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else {
            throw BoardError(message: "parameter '\(key)' must be a boolean")
        }
        return num.boolValue
    }

    private func optStringArray(_ args: [String: Any], _ key: String) throws -> [String]? {
        guard let raw = args[key], !(raw is NSNull) else { return nil }
        guard let arr = raw as? [String] else { throw BoardError(message: "parameter '\(key)' must be an array of strings") }
        return arr
    }

    // MARK: - JSON-RPC Framing

    private func makeSuccessResponse(id: Any, result: Any) -> Data {
        let obj: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    private func makeErrorResponse(id: Any, code: Int, message: String) -> Data {
        let obj: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
        return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    private func encodeCompactJSON(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return String(describing: object)
        }
        return text
    }

    // MARK: - Tool Schema Catalog (12 Typed Tools)

    private static let toolSchemasByName: [String: Set<String>] = {
        var map: [String: Set<String>] = [:]
        for def in makeToolDefinitions() {
            if let name = def["name"] as? String,
               let schema = def["inputSchema"] as? [String: Any],
               let props = schema["properties"] as? [String: Any] {
                map[name] = Set(props.keys)
            }
        }
        return map
    }()

    public static func makeToolDefinitions() -> [[String: Any]] {
        [
            tool(
                name: "board_bind",
                description: "Bind a worker or orchestrator session to an AI Board pipe or Hop project, returning an A-... session handle.",
                properties: [
                    "pipe": ["type": "string", "description": "Pipe ID (P-...) to bind as worker or orchestrator."],
                    "worker": ["type": "string", "description": "Legacy worker invitation (W-...)."],
                    "project": ["type": "string", "description": "Hop project key or unambiguous name."],
                    "role": ["type": "string", "enum": ["worker", "orchestrator"]],
                    "checkout": ["type": "string", "description": "Worker checkout directory path."],
                    "vendor": ["type": "string"], "session_name": ["type": "string"],
                    "session_id": ["type": "string"], "journal": ["type": "string"]
                ],
                required: [],
                readOnly: false, destructive: false, idempotent: false
            ),
            tool(
                name: "board_pipe_status",
                description: "Inspect pipe counts, active workers with live status, and optionally task summaries for a pipe or project.",
                properties: [
                    "session": ["type": "string"], "project": ["type": "string"], "pipe": ["type": "string"],
                    "include_tasks": ["type": "boolean"],
                    "after": ["type": "integer", "minimum": 0],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 100]
                ],
                required: [],
                readOnly: true, destructive: false, idempotent: true
            ),
            tool(
                name: "board_take",
                description: "Claim the next queued task for a bound worker session and return its TASK.ATTEMPT receipt and Markdown brief.",
                properties: [
                    "session": ["type": "string"],
                    "wait": ["type": "number", "minimum": 0, "maximum": 300],
                    "checkout": ["type": "string"]
                ],
                required: ["session"],
                readOnly: false, destructive: false, idempotent: false
            ),
            tool(
                name: "board_resume",
                description: "Recover the currently running task and receipt for a bound worker session.",
                properties: ["session": ["type": "string"], "checkout": ["type": "string"]],
                required: ["session"],
                readOnly: true, destructive: false, idempotent: true
            ),
            tool(
                name: "board_report",
                description: "Submit a progress, blocked, or done report for a claimed TASK.ATTEMPT receipt (optionally requesting review).",
                properties: [
                    "session": ["type": "string"],
                    "receipt": ["type": "string"],
                    "kind": ["type": "string", "enum": ["progress", "blocked", "done"]],
                    "body": ["type": "string"],
                    "for_review": ["type": "boolean"],
                    "checkout": ["type": "string"]
                ],
                required: ["session", "receipt", "kind", "body"],
                readOnly: false, destructive: false, idempotent: true
            ),
            tool(
                name: "board_assign",
                description: "Create a ready task or draft in a pipe with a Markdown brief (replay-safe when request is provided).",
                properties: [
                    "session": ["type": "string"], "pipe": ["type": "string"], "title": ["type": "string"],
                    "body": ["type": "string"], "draft": ["type": "boolean"], "request": ["type": "string"]
                ],
                required: ["pipe", "title"],
                readOnly: false, destructive: false, idempotent: true
            ),
            tool(
                name: "board_task_update",
                description: "Update an existing pipe task: edit title/body, set readiness, request changes, change status, or delete.",
                properties: [
                    "action": ["type": "string", "enum": ["edit", "set_readiness", "request_changes", "set_status", "delete"]],
                    "pipe": ["type": "string"], "task": ["type": "integer", "minimum": 1],
                    "session": ["type": "string"], "title": ["type": "string"], "body": ["type": "string"],
                    "ready": ["type": "boolean"],
                    "status": ["type": "string", "enum": TaskStatus.allCases.map(\.rawValue)],
                    "agent": ["type": "string"]
                ],
                required: ["action", "pipe", "task"],
                readOnly: false, destructive: true, idempotent: false
            ),
            tool(
                name: "board_reports",
                description: "Read incremental worker reports after a cursor for one pipe, along with live worker summaries.",
                properties: [
                    "session": ["type": "string"], "pipe": ["type": "string"],
                    "after": ["type": "integer", "minimum": 0],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 100],
                    "wait": ["type": "number", "minimum": 0, "maximum": 300]
                ],
                required: [],
                readOnly: true, destructive: false, idempotent: true
            ),
            tool(
                name: "board_worker_status",
                description: "Check live worker liveness verdict (BUSY/IDLE/UNKNOWN), active tool, and last activity without raw tool stdout.",
                properties: ["target": ["type": "string"], "pipe": ["type": "string"], "session": ["type": "string"]],
                required: [],
                readOnly: true, destructive: false, idempotent: true
            ),
            tool(
                name: "board_worker_thoughts",
                description: "Read incremental sanitized worker thoughts and tool milestones after a cursor (strictly no raw tool stdout).",
                properties: [
                    "target": ["type": "string"], "session": ["type": "string"],
                    "after": ["type": "integer", "minimum": 0],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 100]
                ],
                required: ["target"],
                readOnly: true, destructive: false, idempotent: true
            ),
            tool(
                name: "board_tactical_overview",
                description: "Read the tactical board (board.db): focus attention view, project features, business portfolio, or one item's details.",
                properties: [
                    "zoom": ["type": "string", "enum": ["focus", "features", "business", "item"]],
                    "project": ["type": "string"], "id": ["type": "string"], "all": ["type": "boolean"]
                ],
                required: [],
                readOnly: true, destructive: false, idempotent: true
            ),
            tool(
                name: "board_tactical_upsert",
                description: "Mutate the tactical board (board.db): add an item, update fields, mark done/verified, or archive items.",
                properties: [
                    "action": ["type": "string", "enum": ["add", "set", "done", "archive"]],
                    "id": ["type": "string"], "ids": ["type": "array", "items": ["type": "string"]],
                    "title": ["type": "string"], "project": ["type": "string"],
                    "level": ["type": "string", "enum": TacticalLevel.allCases.map(\.rawValue)],
                    "parent_id": ["type": "string"],
                    "status": ["type": "string", "enum": TacticalStatus.allCases.map(\.rawValue)],
                    "priority": ["type": "integer", "minimum": 1, "maximum": 5],
                    "owner": ["type": "string"], "ref": ["type": "string"], "brief_path": ["type": "string"],
                    "session_id": ["type": "string"], "target": ["type": "string"],
                    "evidence": ["type": "array", "items": ["type": "string"]],
                    "next": ["type": "array", "items": ["type": "string"]],
                    "clear_evidence": ["type": "boolean"], "clear_next": ["type": "boolean"],
                    "milestones": ["type": "string"], "verified": ["type": "boolean"],
                    "before": ["type": "string"], "actor": ["type": "string"]
                ],
                required: ["action"],
                readOnly: false, destructive: false, idempotent: false
            )
        ]
    }

    private static func tool(
        name: String,
        description: String,
        properties: [String: Any],
        required: [String],
        readOnly: Bool,
        destructive: Bool,
        idempotent: Bool
    ) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": [
                "type": "object",
                "properties": properties,
                "required": required,
                "additionalProperties": false
            ],
            "annotations": [
                "readOnlyHint": readOnly,
                "destructiveHint": destructive,
                "idempotentHint": idempotent,
                "openWorldHint": false
            ]
        ]
    }
}
