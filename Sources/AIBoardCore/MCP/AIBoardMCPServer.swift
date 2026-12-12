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

    public init(paths: AIBoardPaths = AIBoardPaths()) {
        self.paths = paths
        self.pipeStore = PipeStore(paths: paths)
        self.tacticalStore = TacticalStore(paths: paths)
        self.telemetry = WorkerTelemetryService(paths: paths)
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
        let action = try reqString(arguments, "action")
        switch name {
        case "board_session":
            return try handleSessionTool(action: action, arguments: arguments)
        case "board_tasks":
            return try handleTasksTool(action: action, arguments: arguments)
        case "board_worker":
            return try handleWorkerTool(action: action, arguments: arguments)
        case "board_tactical":
            return try handleTacticalTool(action: action, arguments: arguments)
        default:
            throw BoardError(message: "Unknown tool: \(name)")
        }
    }

    private func handleSessionTool(action: String, arguments: [String: Any]) throws -> Any {
        switch action {
        case "bind":
            let target = try optString(arguments, "target")
            let streamSel = try optString(arguments, "pipe")
            let projectSel = try optString(arguments, "project")
            let provided = [target, streamSel, projectSel].compactMap { $0 }
            guard provided.count == 1 else {
                throw BoardError(message: "provide exactly one of 'target', 'pipe', or 'project'")
            }
            let checkout = try optString(arguments, "checkout").map { AIBoardPaths.standardize($0) }
            return try pipeStore.bindAgent(
                target: target,
                streamSelector: streamSel,
                projectSelector: projectSel,
                role: try optString(arguments, "role"),
                checkout: checkout,
                vendor: try optString(arguments, "vendor"),
                sessionName: try optString(arguments, "session_name"),
                sessionID: try optString(arguments, "session_id"),
                journalPath: try optString(arguments, "journal")
            )

        case "status":
            let session = try optString(arguments, "session")
            let projectSel = try optString(arguments, "project")
            let streamSel = try optString(arguments, "pipe") ?? (try optString(arguments, "target"))
            let after = try optInt(arguments, "after", default: 0)
            let limit = try optInt(arguments, "limit", default: 25)
            let includeTasks = try optBool(arguments, "include_tasks", default: streamSel != nil)

            let db = try pipeStore.connect(initialize: false)
            if let session {
                let scope = try pipeStore.readBinding(db, session: session)
                let base = try pipeStore.agentStatus(db, scope: scope)
                if streamSel != nil || (includeTasks && !scope.isWorker && scope.streamID != nil) {
                    let streamID = try pipeStore.resolveStreamForScope(db, scope: scope, selector: streamSel)
                    let page = try pipeStore.taskPage(
                        db, projectID: scope.projectID, streamID: streamID,
                        after: after, limit: limit, includeDrafts: !scope.isWorker
                    )
                    var out: [String: Any] = [
                        "status": base,
                        "project_id": scope.projectID,
                        "stream_id": streamID,
                        "workers": try telemetry.streamWorkerSummaries(db: db, streamID: streamID).map { $0.toJSONObject() }
                    ]
                    out["tasks"] = page["tasks"]
                    out["cursor"] = page["cursor"]
                    return out
                }
                if includeTasks && !scope.isWorker {
                    let page = try pipeStore.taskPage(
                        db, projectID: scope.projectID, streamID: nil,
                        after: after, limit: limit, includeDrafts: true
                    )
                    var out: [String: Any] = ["status": base, "project_id": scope.projectID, "project": scope.project]
                    out["tasks"] = page["tasks"]
                    out["cursor"] = page["cursor"]
                    return out
                }
                return ["status": base]
            }
            let view = try pipeStore.overviewJSON(project: projectSel, selectedStream: streamSel)
            var out: [String: Any] = [
                "projects": view["projects"] ?? [],
                "streams": view["streams"] ?? []
            ]
            let projRow = try projectSel.flatMap { try pipeStore.findProject(db, selector: $0) }
            if let streamSel, let st = try pipeStore.findStream(db, selector: streamSel, projectID: projRow?.id), includeTasks {
                let page = try pipeStore.taskPage(db, projectID: st.projectID, streamID: st.id, after: after, limit: limit, includeDrafts: true)
                out["stream_id"] = st.id
                out["workers"] = try telemetry.streamWorkerSummaries(db: db, streamID: st.id).map { $0.toJSONObject() }
                out["tasks"] = page["tasks"]
                out["cursor"] = page["cursor"]
            } else if let projRow, includeTasks {
                let page = try pipeStore.taskPage(db, projectID: projRow.id, streamID: nil, after: after, limit: limit, includeDrafts: true)
                out["project_id"] = projRow.id
                out["project"] = projRow.key
                out["tasks"] = page["tasks"]
                out["cursor"] = page["cursor"]
            }
            return out

        case "take", "claim":
            guard action == "claim" || arguments["target"] == nil else {
                throw BoardError(message: "use claim for a specific task")
            }
            let ref = action == "claim" ? try reqString(arguments, "target") : nil
            let session = try reqString(arguments, "session")
            let wait = try optDouble(arguments, "wait", default: 0)
            let checkout = try optString(arguments, "checkout")
            let db = try pipeStore.connect(initialize: false)
            let scope = try pipeStore.readBinding(db, session: session)
            let targetDir = checkout.map { AIBoardPaths.standardize($0) } ?? scope.checkout.map { URL(fileURLWithPath: $0) }
            let memberID = try pipeStore.validateWorkerBinding(db, scope: scope, currentDirectory: targetDir)
            do {
                if let task = try pipeStore.claim(memberID: memberID, wait: wait, taskRef: ref) {
                    return [
                        "id": task.id,
                        "seq": task.seq, "task_key": task.taskKey,
                        "receipt": task.receipt,
                        "title": task.title,
                        "body": task.body
                    ]
                }
                return ["state": "idle"]
            } catch let err as BoardError where err.isRunningTaskConflict {
                throw BoardError(message: "this worker already has a running task; call board_session(action='resume') with session \(session)")
            }

        case "resume":
            let session = try reqString(arguments, "session")
            let checkout = try optString(arguments, "checkout")
            let db = try pipeStore.connect(initialize: false)
            let scope = try pipeStore.readBinding(db, session: session)
            let targetDir = checkout.map { AIBoardPaths.standardize($0) } ?? scope.checkout.map { URL(fileURLWithPath: $0) }
            let memberID = try pipeStore.validateWorkerBinding(db, scope: scope, currentDirectory: targetDir)
            if let task = try pipeStore.currentTask(memberID: memberID) {
                return [
                    "id": task.id,
                    "seq": task.seq, "task_key": task.taskKey,
                    "receipt": task.receipt,
                    "title": task.title,
                    "body": task.body
                ]
            }
            return ["state": "idle"]

        case "create_stream":
            let name = try reqString(arguments, "pipe")
            let session = try optString(arguments, "session")
            let projectArg = try optString(arguments, "project") ?? (try optString(arguments, "target"))
            let targetProject: String
            if let session {
                let db = try pipeStore.connect(initialize: false)
                let scope = try pipeStore.readBinding(db, session: session)
                if scope.isWorker || scope.streamID != nil {
                    throw BoardError(message: "create_stream requires a project-scoped orchestrator binding")
                }
                targetProject = scope.projectID
            } else if let projectArg {
                targetProject = projectArg
            } else {
                throw BoardError(message: "provide 'project' or a project orchestrator 'session'")
            }
            return try pipeStore.createStream(project: targetProject, name: name)

        default:
            throw BoardError(message: "unsupported board_session action '\(action)'")
        }
    }

    private func handleTasksTool(action: String, arguments: [String: Any]) throws -> Any {
        switch action {
        case "report":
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
            let scope = try pipeStore.readBinding(db, session: session)
            let targetDir = checkout.map { AIBoardPaths.standardize($0) } ?? scope.checkout.map { URL(fileURLWithPath: $0) }
            let memberID = try pipeStore.validateWorkerBinding(db, scope: scope, currentDirectory: targetDir)
            return try pipeStore.report(
                memberID: memberID, taskRef: receipt.taskRef, attempt: receipt.attempt,
                kind: kind, body: body, forReview: forReview
            )

        case "assign":
            let session = try optString(arguments, "session")
            let rawStream = try optString(arguments, "pipe")
            let streamSel = (rawStream?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) ? nil : rawStream
            let projectArg = try optString(arguments, "project")
            let title = try reqString(arguments, "title")
            let draft = try optBool(arguments, "draft", default: false)
            let body = (arguments["body"] as? String) ?? ""
            if arguments["body"] != nil && !(arguments["body"] is String) {
                throw BoardError(message: "parameter 'body' must be a string")
            }
            let requestKey = try optString(arguments, "request")
            let scope: AgentBindingScope?
            let resolvedStreamID: String?
            if let session {
                let db = try pipeStore.connect(initialize: false)
                let bound = try pipeStore.readBinding(db, session: session)
                if bound.isWorker { throw BoardError(message: "assign requires an orchestrator binding") }
                scope = bound
                if let streamSel {
                    resolvedStreamID = try pipeStore.resolveStreamForScope(db, scope: bound, selector: streamSel)
                } else if let boundStream = bound.streamID {
                    resolvedStreamID = boundStream
                } else {
                    resolvedStreamID = nil
                }
            } else {
                scope = nil
                resolvedStreamID = streamSel
            }
            let targetProject = scope?.projectID ?? projectArg
            if resolvedStreamID == nil && targetProject == nil {
                throw BoardError(message: "provide 'pipe', 'project', or an orchestrator 'session'")
            }
            let author = scope?.author ?? session.map { SessionIdentity(vendor: "Agent", sessionName: "Session", sessionID: $0).label } ?? "MCP"
            return try pipeStore.createTask(
                project: targetProject, streamID: resolvedStreamID,
                title: title, body: body, request: requestKey, draft: draft, author: author
            )

        case "move":
            let taskRef = try reqTaskRef(arguments, "task")
            let session = try optString(arguments, "session")
            let projectArg = try optString(arguments, "project")
            let rawStream = try optString(arguments, "pipe")
            let streamSel = (rawStream?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) ? nil : rawStream
            let db = try pipeStore.connect(initialize: false)
            let scope = try session.map { try pipeStore.readBinding(db, session: $0) }
            if let scope, scope.isWorker || scope.streamID != nil {
                throw BoardError(message: "move requires a project-scoped orchestrator binding")
            }
            let expectedProjectID: String?
            if let scope {
                expectedProjectID = scope.projectID
            } else if let projectArg {
                expectedProjectID = try pipeStore.findProject(db, selector: projectArg)?.id ?? projectArg
            } else {
                expectedProjectID = nil
            }
            let targetStreamID: String?
            if let streamSel {
                if let scope {
                    targetStreamID = try pipeStore.resolveStreamForScope(db, scope: scope, selector: streamSel)
                } else {
                    targetStreamID = try pipeStore.findStream(db, selector: streamSel, projectID: expectedProjectID)?.id ?? streamSel
                }
            } else {
                targetStreamID = nil
            }
            return try pipeStore.moveTask(taskRef: taskRef, toStreamSelector: targetStreamID, expectedProjectID: expectedProjectID)

        case "edit", "set_readiness", "request_changes", "set_status", "delete":
            let rawStream = try optString(arguments, "pipe")
            let streamSel = (rawStream?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) ? nil : rawStream
            let projectArg = try optString(arguments, "project")
            let taskRef = try reqTaskRef(arguments, "task")
            let session = try optString(arguments, "session")
            let db = try pipeStore.connect(initialize: false)
            let scope = try session.map { try pipeStore.readBinding(db, session: $0) }
            if scope?.isWorker == true {
                throw BoardError(message: "\(action) requires an orchestrator binding")
            }
            let projectID: String?
            let streamID: String?
            if let scope {
                projectID = scope.projectID
                if let streamSel {
                    streamID = try pipeStore.resolveStreamForScope(db, scope: scope, selector: streamSel)
                } else {
                    streamID = scope.streamID
                }
            } else {
                let resolvedProj = try projectArg.flatMap { try pipeStore.findProject(db, selector: $0) }
                projectID = resolvedProj?.id
                if let streamSel {
                    streamID = try pipeStore.findStream(db, selector: streamSel, projectID: projectID)?.id ?? streamSel
                } else {
                    streamID = nil
                }
            }
            switch action {
            case "edit":
                let title = try reqString(arguments, "title")
                let body = (arguments["body"] as? String) ?? ""
                return try pipeStore.editTask(taskRef: taskRef, title: title, body: body, projectID: projectID, streamID: streamID)
            case "set_readiness":
                guard arguments["ready"] != nil && !(arguments["ready"] is NSNull) else {
                    throw BoardError(message: "parameter 'ready' (boolean) is required for set_readiness")
                }
                let ready = try optBool(arguments, "ready", default: false)
                return try pipeStore.setReadiness(taskRef: taskRef, ready: ready, projectID: projectID, streamID: streamID)
            case "request_changes":
                let feedback = try reqString(arguments, "body")
                return try pipeStore.requestChanges(
                    taskRef: taskRef, feedback: feedback, memberID: try optString(arguments, "agent"),
                    projectID: projectID, streamID: streamID
                )
            case "set_status":
                let rawStatus = try reqString(arguments, "status")
                guard let status = TaskStatus(rawValue: rawStatus) else {
                    throw BoardError(message: "invalid status '\(rawStatus)'")
                }
                return try pipeStore.setStatus(
                    taskRef: taskRef, status: status.databaseValue, memberID: try optString(arguments, "agent"),
                    projectID: projectID, streamID: streamID
                )
            case "delete":
                return try pipeStore.deleteTask(taskRef: taskRef, projectID: projectID, streamID: streamID)
            default:
                throw BoardError(message: "unsupported action '\(action)'")
            }

        case "reports":
            let session = try optString(arguments, "session")
            let streamSel = try optString(arguments, "pipe")
            let after = try optInt(arguments, "after", default: 0)
            let limit = try optInt(arguments, "limit", default: 25)
            let wait = try optDouble(arguments, "wait", default: 0)
            let db = try pipeStore.connect(initialize: false)
            let scope = try session.map { try pipeStore.readBinding(db, session: $0) }
            let streamID = try scope.map { try pipeStore.resolveStreamForScope(db, scope: $0, selector: streamSel) } ?? streamSel
            guard let streamID else { throw BoardError(message: "provide a stream UUID") }
            let res = try pipeStore.reports(streamID: streamID, after: after, limit: limit, wait: wait)
            let workers = try telemetry.streamWorkerSummaries(db: db, streamID: streamID).map { $0.toJSONObject() }
            let reps = res.reports.map {
                [
                    "id": $0.id, "cursor": $0.cursor, "task_id": $0.taskId, "seq": $0.taskSeq,
                    "title": $0.title, "attempt": $0.attempt, "kind": $0.kind, "body": $0.body, "at": $0.atRaw
                ] as [String: Any]
            }
            return ["reports": reps, "cursor": res.cursor, "workers": workers]

        default:
            throw BoardError(message: "unsupported board_tasks action '\(action)'")
        }
    }

    private func handleWorkerTool(action: String, arguments: [String: Any]) throws -> Any {
        let session = try optString(arguments, "session")
        let db = try pipeStore.connect(initialize: false)
        let scope = try session.map { try pipeStore.readBinding(db, session: $0) }
        switch action {
        case "status":
            let target = try optString(arguments, "target")
            let streamSel = try optString(arguments, "pipe")
            if let target {
                let snap = try telemetry.peek(db: db, target: target, after: 0, limit: 1, scope: scope)
                return snap.toJSONObject(includeThoughts: false)
            }
            let streamID = try scope.map { try pipeStore.resolveStreamForScope(db, scope: $0, selector: streamSel) } ?? streamSel
            guard let streamID else { throw BoardError(message: "provide 'target' or 'pipe'") }
            let summaries = try telemetry.streamWorkerSummaries(db: db, streamID: streamID)
            var refreshed: [[String: Any]] = []
            for s in summaries {
                let snap = try telemetry.peek(db: db, target: s.memberID, after: 0, limit: 1, scope: scope)
                refreshed.append(snap.toJSONObject(includeThoughts: false))
            }
            return ["stream_id": streamID, "workers": refreshed]

        case "thoughts":
            let target = try reqString(arguments, "target")
            let after = try optInt(arguments, "after", default: 0)
            let limit = try optInt(arguments, "limit", default: 10)
            let snap = try telemetry.peek(db: db, target: target, after: after, limit: limit, scope: scope)
            return snap.toJSONObject(includeThoughts: true)

        default:
            throw BoardError(message: "unsupported board_worker action '\(action)'")
        }
    }

    private func handleTacticalTool(action: String, arguments: [String: Any]) throws -> Any {
        if action == "overview" {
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
            var out: [String: Any] = ["zoom": zoom, "project": project ?? NSNull(), "id": itemID ?? NSNull(), "text": rendered]
            if zoom == "item", let itemID {
                let db = try tacticalStore.connect()
                out["item"] = try tacticalStore.getItem(db, id: itemID).toJSONObject()
            }
            return out
        }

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
            throw BoardError(message: "unsupported board_tactical action '\(action)'")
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
    }

    // MARK: - Argument Extractors

    private func reqString(_ args: [String: Any], _ key: String) throws -> String {
        guard let v = args[key] as? String, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BoardError(message: "parameter '\(key)' must be a non-empty string")
        }
        return v
    }

    /// Accepts either a UUIDv7 string, `"#3"` / `"3"`, or a JSON integer `3`.
    private func reqTaskRef(_ args: [String: Any], _ key: String) throws -> String {
        guard let raw = args[key], !(raw is NSNull) else {
            throw BoardError(message: "parameter '\(key)' must be a task UUID or #number")
        }
        if let s = raw as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw BoardError(message: "parameter '\(key)' must be a task UUID or #number")
            }
            return trimmed
        }
        if let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(), let intVal = raw as? Int, intVal > 0 {
            return String(intVal)
        }
        throw BoardError(message: "parameter '\(key)' must be a task UUID or #number")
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

    // MARK: - Compact Tool Schema Catalog (4 Action-Dispatched Tools, <= 3,600 compact bytes)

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
        let s: [String: Any] = ["type": "string"]
        let b: [String: Any] = ["type": "boolean"]
        let i: [String: Any] = ["type": "integer"]
        let n: [String: Any] = ["type": "number"]
        let sa: [String: Any] = ["type": "array", "items": s]

        return [
            tool(
                name: "board_session",
                description: "Board sessions. claim target=#N.",
                properties: [
                    "action": ["type": "string", "enum": ["bind", "status", "take", "claim", "resume", "create_stream"]],
                    "session": s, "target": s, "pipe": s, "project": s,
                    "role": ["type": "string", "enum": ["worker", "orchestrator"]],
                    "vendor": s, "session_name": s, "session_id": s, "checkout": s, "journal": s,
                    "include_tasks": b, "after": i, "limit": i, "wait": n
                ],
                required: ["action"],
                readOnly: false, destructive: false, idempotent: false
            ),
            tool(
                name: "board_tasks",
                description: "Project/stream tasks & reports.",
                properties: [
                    "action": ["type": "string", "enum": ["assign", "move", "edit", "set_readiness", "request_changes", "set_status", "delete", "report", "reports"]],
                    "session": s, "project": s, "pipe": s, "task": s,
                    "title": s, "body": s, "request": s, "agent": s, "receipt": s, "checkout": s,
                    "draft": b, "ready": b, "for_review": b,
                    "status": ["type": "string", "enum": TaskStatus.allCases.map(\.rawValue)],
                    "kind": ["type": "string", "enum": ["progress", "blocked", "done"]],
                    "after": i, "limit": i, "wait": n
                ],
                required: ["action"],
                readOnly: false, destructive: true, idempotent: false
            ),
            tool(
                name: "board_worker",
                description: "Live worker status & thoughts (no raw stdout).",
                properties: [
                    "action": ["type": "string", "enum": ["status", "thoughts"]],
                    "target": s, "pipe": s, "session": s, "after": i, "limit": i
                ],
                required: ["action"],
                readOnly: true, destructive: false, idempotent: true
            ),
            tool(
                name: "board_tactical",
                description: "Tactical board (overview, add, set, done, archive).",
                properties: [
                    "action": ["type": "string", "enum": ["overview", "add", "set", "done", "archive"]],
                    "zoom": ["type": "string", "enum": ["focus", "features", "business", "item"]],
                    "id": s, "ids": sa, "title": s, "project": s,
                    "level": ["type": "string", "enum": TacticalLevel.allCases.map(\.rawValue)],
                    "parent_id": s,
                    "status": ["type": "string", "enum": TacticalStatus.allCases.map(\.rawValue)],
                    "priority": i, "owner": s, "ref": s, "brief_path": s, "session_id": s, "target": s,
                    "evidence": sa, "next": sa,
                    "all": b, "clear_evidence": b, "clear_next": b, "verified": b,
                    "milestones": s, "before": s, "actor": s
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
