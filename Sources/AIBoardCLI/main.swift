import AIBoardCore
import Darwin
import Foundation

/// Native Swift `ai-board` CLI executable sharing `AIBoardCore` directly with `AI Board.app`.
@main
struct AIBoardCLI {
    static func main() {
        umask(0o077)
        let raw = Array(CommandLine.arguments.dropFirst())
        do {
            try run(rawArgs: raw)
        } catch {
            let msg = "ai-board: \(error.localizedDescription)\n"
            FileHandle.standardError.write(Data(msg.utf8))
            exit(1)
        }
    }

    // MARK: - Top-level Parsing

    private static let knownCommands: Set<String> = [
        "version", "mcp", "import-legacy", "agent", "stream", "pipe",
        "list", "business", "show", "next", "log", "add", "set", "done", "archive", "render", "help"
    ]

    private static func run(rawArgs: [String]) throws {
        var dbOpt: String?
        var boardDBOpt: String?
        var tacticalDBOpt: String?
        var actorOpt: String?
        var verbose = false
        var rest: [String] = []

        var i = 0
        var seenDoubleDash = false
        while i < rawArgs.count {
            let arg = rawArgs[i]
            if seenDoubleDash {
                rest.append(arg)
                i += 1
                continue
            }
            if arg == "--" {
                seenDoubleDash = true
                rest.append(arg)
                i += 1
                continue
            }
            switch arg {
            case "-V", "--version":
                if rest.isEmpty {
                    print("ai-board \(AIBoardMetadata.version)")
                    return
                }
                rest.append(arg)
            case "-v", "--verbose":
                verbose = true
            case "--db":
                guard i + 1 < rawArgs.count else { throw BoardError(message: "--db requires a path") }
                dbOpt = rawArgs[i + 1]
                i += 1
            case "--board-db", "--tasks-db":
                guard i + 1 < rawArgs.count else { throw BoardError(message: "\(arg) requires a path") }
                boardDBOpt = rawArgs[i + 1]
                i += 1
            case "--tactical-db":
                guard i + 1 < rawArgs.count else { throw BoardError(message: "--tactical-db requires a path") }
                tacticalDBOpt = rawArgs[i + 1]
                i += 1
            case "--actor":
                guard i + 1 < rawArgs.count else { throw BoardError(message: "--actor requires a name") }
                actorOpt = rawArgs[i + 1]
                i += 1
            default:
                rest.append(arg)
            }
            i += 1
        }

        if rest.first == "-h" || rest.first == "--help" || rest.first == "help" {
            printUsage()
            return
        }

        let command: String
        let subArgs: [String]
        if let first = rest.first {
            if first == "version" {
                print("ai-board \(AIBoardMetadata.version)")
                return
            }
            if !first.hasPrefix("-") && !knownCommands.contains(first) {
                command = "list"
                subArgs = ["--project", first] + Array(rest.dropFirst())
            } else if knownCommands.contains(first) {
                command = first
                subArgs = Array(rest.dropFirst())
            } else {
                command = "list"
                subArgs = rest
            }
        } else {
            command = "list"
            subArgs = []
        }

        let paths = resolvePaths(command: command, dbOpt: dbOpt, boardDBOpt: boardDBOpt, tacticalDBOpt: tacticalDBOpt)
        if verbose {
            let line = "AI Board home: \(paths.home.path) (board: \(paths.boardDB.path), tactical: \(paths.tacticalDB.path))\n"
            FileHandle.standardError.write(Data(line.utf8))
        }
        let actor = actorOpt ?? ProcessInfo.processInfo.environment["AI_BOARD_ACTOR"] ?? "user"

        switch command {
        case "mcp":
            AIBoardMCPServer(paths: paths).serveStdio()
        case "import-legacy":
            try handleImportLegacy(subArgs, paths: paths)
        case "agent":
            try handleAgent(subArgs, paths: paths)
        case "stream", "pipe":
            try handleStream(subArgs, paths: paths)
        default:
            try handleTactical(command: command, args: subArgs, paths: paths, actor: actor)
        }
    }

    private static func resolvePaths(command: String, dbOpt: String?, boardDBOpt: String?, tacticalDBOpt: String?) -> AIBoardPaths {
        var bDB = boardDBOpt.map(AIBoardPaths.standardize)
        var tDB = tacticalDBOpt.map(AIBoardPaths.standardize)
        if let dbOpt {
            let url = AIBoardPaths.standardize(dbOpt)
            if command == "stream" || command == "pipe" || command == "agent" {
                if bDB == nil { bDB = url }
            } else if command == "mcp" {
                if url.lastPathComponent == "tactical.db" {
                    if tDB == nil { tDB = url }
                } else {
                    if bDB == nil { bDB = url }
                }
            } else {
                if tDB == nil { tDB = url }
            }
        }
        return AIBoardPaths(boardDBOverride: bDB, tacticalDBOverride: tDB)
    }

    // MARK: - import-legacy

    private static func handleImportLegacy(_ args: [String], paths: AIBoardPaths) throws {
        let parsed = try parseFlags(args, valueFlags: ["--from"], boolFlags: ["--overwrite"])
        let fromDir = parsed.values["--from"].map(AIBoardPaths.standardize) ?? AIBoardPaths.legacyToolbeltHome
        let overwrite = parsed.bools.contains("--overwrite")
        let result = try PipeStore(paths: paths).importLegacyDatabases(from: fromDir, overwrite: overwrite)
        emitJSON(result)
    }

    // MARK: - agent subcommands

    private static func handleAgent(_ args: [String], paths: AIBoardPaths) throws {
        guard let action = args.first else {
            throw BoardError(message: "missing agent subcommand (use: projects, bind, status, take, resume, report, tasks, task, assign, move, edit-task, set-readiness, set-status, request-changes, delete-task, detach-agent, retry, reports, pulse, peek)")
        }
        let rest = Array(args.dropFirst())
        let store = PipeStore(paths: paths)
        let telemetry = WorkerTelemetryService(paths: paths)

        // Fast-path BEFORE checking DB existence: never creates missing DBs.
        if action == "pulse" {
            let f = try parseFlags(rest, valueFlags: ["--session-id", "--event", "--tool", "--status", "--journal", "--call-id"])
            guard let sid = f.values["--session-id"], let evRaw = f.values["--event"],
                  let ev = PulseEventKind(rawValue: evRaw) else {
                throw BoardError(message: "agent pulse requires --session-id ID --event pre_tool|post_tool|stop")
            }
            let res = telemetry.pulse(
                sessionID: sid, event: ev, tool: f.values["--tool"],
                status: f.values["--status"], journal: f.values["--journal"], callID: f.values["--call-id"]
            )
            emitJSON(res)
            return
        }

        if action == "projects" {
            let cat = store.projects()
            let projs: [[String: Any]] = cat.projects.map {
                [
                    "id": $0.uuid ?? NSNull(),
                    "hop_key": $0.hopKey,
                    "name": $0.name,
                    "scope": $0.scope,
                    "path": $0.path ?? NSNull(),
                    "available": $0.available
                ]
            }
            emitJSON(["projects": projs, "hop_error": (cat.hopError as Any?) ?? NSNull()] as [String: Any])
            return
        }

        if action == "bind" {
            let f = try parseFlags(rest, valueFlags: [
                "--target", "--stream", "--pipe", "--project", "--role", "--checkout",
                "--vendor", "--session-name", "--session-id", "--journal"
            ])
            let target = f.values["--target"] ?? f.positionals.first
            let result = try store.bindAgent(
                target: target,
                streamSelector: f.values["--stream"] ?? f.values["--pipe"],
                projectSelector: f.values["--project"],
                role: f.values["--role"],
                checkout: f.values["--checkout"].map(AIBoardPaths.standardize),
                vendor: f.values["--vendor"],
                sessionName: f.values["--session-name"],
                sessionID: f.values["--session-id"],
                journalPath: f.values["--journal"]
            )
            emitJSON(result)
            return
        }

        guard FileManager.default.fileExists(atPath: paths.boardDB.path) else {
            throw BoardError(message: "open AI Board or create a project/stream in board.db first")
        }

        let db = try store.connect(initialize: false)

        if action == "peek" {
            let f = try parseFlags(rest, valueFlags: ["--after", "--limit"])
            let after = try intFlag(f.values["--after"], default: 0, name: "--after")
            let limit = try intFlag(f.values["--limit"], default: 10, name: "--limit")
            guard f.positionals.count == 1 || f.positionals.count == 2 else {
                throw BoardError(message: "use: agent peek [SESSION] TARGET [--after CURSOR] [--limit 10]")
            }
            let scope: AgentBindingScope? = f.positionals.count == 2
                ? try store.readBinding(db, session: f.positionals[0])
                : nil
            let target = f.positionals.last!
            let snap = try telemetry.peek(db: db, target: target, after: after, limit: limit, scope: scope)
            emitJSON(snap.toJSONObject(includeThoughts: true))
            return
        }

        switch action {
        case "status":
            guard let handle = rest.first else { throw BoardError(message: "agent status requires SESSION") }
            let scope = try store.readBinding(db, session: handle)
            if scope.isWorker { _ = try store.validateWorkerBinding(db, scope: scope) }
            emitJSON(try store.agentStatus(db, scope: scope))

        case "take":
            let f = try parseFlags(rest, valueFlags: ["--wait"])
            guard let handle = f.positionals.first else { throw BoardError(message: "agent take requires SESSION") }
            let wait = try doubleFlag(f.values["--wait"], default: 0, name: "--wait")
            let scope = try store.readBinding(db, session: handle)
            let memberID = try store.validateWorkerBinding(db, scope: scope)
            do {
                if let task = try store.claim(memberID: memberID, wait: wait) {
                    emitJSON([
                        "id": task.id, "seq": task.seq, "receipt": task.receipt,
                        "title": task.title, "body": task.body
                    ])
                } else {
                    emitJSON(["state": "idle"])
                }
            } catch let err as BoardError where err.isRunningTaskConflict {
                throw BoardError(message: "this worker already has a running task; use agent resume \(handle)")
            }

        case "resume":
            guard let handle = rest.first else { throw BoardError(message: "agent resume requires SESSION") }
            let scope = try store.readBinding(db, session: handle)
            let memberID = try store.validateWorkerBinding(db, scope: scope)
            if let task = try store.currentTask(memberID: memberID) {
                emitJSON([
                    "id": task.id, "seq": task.seq, "receipt": task.receipt,
                    "title": task.title, "body": task.body
                ])
            } else {
                emitJSON(["state": "idle"])
            }

        case "report":
            let f = try parseFlags(rest, valueFlags: ["--text", "--file"], boolFlags: ["--for-review"])
            guard f.positionals.count >= 3 else { throw BoardError(message: "use: agent report SESSION TASK_ID.ATTEMPT kind --text|--file") }
            let scope = try store.readBinding(db, session: f.positionals[0])
            let memberID = try store.validateWorkerBinding(db, scope: scope)
            let receipt = try TaskReceipt.parse(f.positionals[1])
            guard let kind = ReportKind(rawValue: f.positionals[2]) else {
                throw BoardError(message: "kind must be progress, blocked, or done")
            }
            let body = try readBody(values: f.values)
            emitJSON(try store.report(
                memberID: memberID, taskRef: receipt.taskRef, attempt: receipt.attempt,
                kind: kind, body: body, forReview: f.bools.contains("--for-review")
            ))

        case "tasks":
            let f = try parseFlags(rest, valueFlags: ["--after", "--limit"], boolFlags: ["--inbox", "--all"])
            guard let handle = f.positionals.first else { throw BoardError(message: "use: agent tasks SESSION [STREAM | --inbox | --all]") }
            let scope = try store.readBinding(db, session: handle)
            let after = try intFlag(f.values["--after"], default: 0, name: "--after")
            let limit = try intFlag(f.values["--limit"], default: 25, name: "--limit")
            let isInbox = f.bools.contains("--inbox")
            let isAll = f.bools.contains("--all") || (!scope.isWorker && scope.streamID == nil && f.positionals.count == 1 && !isInbox)
            if isInbox || isAll {
                if scope.isWorker || scope.streamID != nil {
                    throw BoardError(message: "project-wide task listing requires a project orchestrator binding")
                }
                emitJSON(try store.taskPage(db, projectID: scope.projectID, streamID: nil, unassignedOnly: isInbox, after: after, limit: limit, includeDrafts: true))
            } else {
                let streamID = try store.resolveStreamForScope(db, scope: scope, selector: f.positionals.count > 1 ? f.positionals[1] : nil)
                emitJSON(try store.taskPage(db, projectID: scope.projectID, streamID: streamID, after: after, limit: limit, includeDrafts: !scope.isWorker))
            }

        case "task":
            guard rest.count >= 2 else { throw BoardError(message: "use: agent task SESSION TASK_UUID_OR_SEQ") }
            let scope = try store.readBinding(db, session: rest[0])
            emitJSON(try store.taskDetail(db, scope: scope, taskRef: rest[1]))

        case "reports":
            let f = try parseFlags(rest, valueFlags: ["--after", "--limit", "--wait"])
            guard let handle = f.positionals.first else { throw BoardError(message: "use: agent reports SESSION [STREAM]") }
            let scope = try store.readBinding(db, session: handle)
            let streamID = try store.resolveStreamForScope(db, scope: scope, selector: f.positionals.count > 1 ? f.positionals[1] : nil)
            let after = try intFlag(f.values["--after"], default: 0, name: "--after")
            let limit = try intFlag(f.values["--limit"], default: 25, name: "--limit")
            let wait = try doubleFlag(f.values["--wait"], default: 0, name: "--wait")
            let res = try store.reports(streamID: streamID, after: after, limit: limit, wait: wait)
            let workers = try telemetry.streamWorkerSummaries(db: db, streamID: streamID).map { $0.toJSONObject() }
            let reps = res.reports.map {
                [
                    "id": $0.id, "cursor": $0.cursor, "task_id": $0.taskId, "seq": $0.taskSeq,
                    "title": $0.title, "attempt": $0.attempt, "kind": $0.kind, "body": $0.body, "at": $0.atRaw
                ] as [String: Any]
            }
            emitJSON(["reports": reps, "cursor": res.cursor, "workers": workers])

        case "assign":
            let f = try parseFlags(rest, valueFlags: ["--request", "--text", "--file"], boolFlags: ["--draft", "--inbox"])
            let toInbox = f.bools.contains("--inbox")
            guard f.positionals.count >= (toInbox ? 2 : 3) else {
                throw BoardError(message: "use: agent assign SESSION STREAM TITLE --text|--file (or --inbox SESSION TITLE)")
            }
            let scope = try store.readBinding(db, session: f.positionals[0])
            if scope.isWorker { throw BoardError(message: "assign requires an orchestrator binding") }
            let streamID: String?
            let title: String
            if toInbox {
                if scope.streamID != nil { throw BoardError(message: "--inbox requires a project-scoped orchestrator binding") }
                streamID = nil
                title = f.positionals[1]
            } else {
                streamID = try store.resolveStreamForScope(db, scope: scope, selector: f.positionals[1])
                title = f.positionals[2]
            }
            let body = try readBody(values: f.values)
            let author = scope.author ?? SessionIdentity(vendor: "Agent", sessionName: "Session", sessionID: f.positionals[0]).label
            emitJSON(try store.createTask(
                project: scope.projectID, streamID: streamID, title: title, body: body,
                request: f.values["--request"], draft: f.bools.contains("--draft"), author: author
            ))

        case "move":
            let f = try parseFlags(rest, valueFlags: ["--stream", "--pipe"], boolFlags: ["--inbox"])
            guard f.positionals.count >= 2 else {
                throw BoardError(message: "use: agent move SESSION TASK_REF (--stream STREAM | --inbox)")
            }
            let scope = try store.readBinding(db, session: f.positionals[0])
            if scope.isWorker || scope.streamID != nil {
                throw BoardError(message: "move requires a project-scoped orchestrator binding")
            }
            let targetStream: String?
            if f.bools.contains("--inbox") {
                targetStream = nil
            } else if let sel = f.values["--stream"] ?? f.values["--pipe"] ?? (f.positionals.count >= 3 ? f.positionals[2] : nil) {
                targetStream = try store.resolveStreamForScope(db, scope: scope, selector: sel)
            } else {
                throw BoardError(message: "specify --stream STREAM or --inbox")
            }
            emitJSON(try store.moveTask(taskRef: f.positionals[1], toStreamSelector: targetStream, expectedProjectID: scope.projectID))

        case "set-readiness":
            guard rest.count >= 3 else {
                throw BoardError(message: "use: agent set-readiness SESSION [STREAM] TASK ready|draft")
            }
            let scope = try store.readBinding(db, session: rest[0])
            if scope.isWorker { throw BoardError(message: "set-readiness requires an orchestrator binding") }
            let (streamID, taskRef, readyRaw): (String?, String, String)
            if rest.count >= 4 {
                streamID = try store.resolveStreamForScope(db, scope: scope, selector: rest[1])
                taskRef = rest[2]
                readyRaw = rest[3]
            } else {
                streamID = scope.streamID
                taskRef = rest[1]
                readyRaw = rest[2]
            }
            guard readyRaw == "ready" || readyRaw == "draft" else {
                throw BoardError(message: "readiness must be 'ready' or 'draft'")
            }
            emitJSON(try store.setReadiness(taskRef: taskRef, ready: readyRaw == "ready", projectID: scope.projectID, streamID: streamID))

        case "edit-draft", "edit-task":
            let f = try parseFlags(rest, valueFlags: ["--text", "--file"])
            guard f.positionals.count >= 3 else {
                throw BoardError(message: "use: agent \(action) SESSION [STREAM] TASK TITLE --text|--file")
            }
            let scope = try store.readBinding(db, session: f.positionals[0])
            if scope.isWorker { throw BoardError(message: "\(action) requires an orchestrator binding") }
            let (streamID, taskRef, title): (String?, String, String)
            if f.positionals.count >= 4 {
                streamID = try store.resolveStreamForScope(db, scope: scope, selector: f.positionals[1])
                taskRef = f.positionals[2]
                title = f.positionals[3]
            } else {
                streamID = scope.streamID
                taskRef = f.positionals[1]
                title = f.positionals[2]
            }
            let body = try readBody(values: f.values)
            emitJSON(try store.editTask(taskRef: taskRef, title: title, body: body, projectID: scope.projectID, streamID: streamID))

        case "set-status":
            let f = try parseFlags(rest, valueFlags: ["--agent"])
            guard f.positionals.count >= 3 else {
                throw BoardError(message: "use: agent set-status SESSION [STREAM] TASK STATUS [--agent MEMBER_UUID]")
            }
            let scope = try store.readBinding(db, session: f.positionals[0])
            if scope.isWorker { throw BoardError(message: "set-status requires an orchestrator binding") }
            let (streamID, taskRef, statusRaw): (String?, String, String)
            if f.positionals.count >= 4 {
                streamID = try store.resolveStreamForScope(db, scope: scope, selector: f.positionals[1])
                taskRef = f.positionals[2]
                statusRaw = f.positionals[3]
            } else {
                streamID = scope.streamID
                taskRef = f.positionals[1]
                statusRaw = f.positionals[2]
            }
            guard let st = TaskStatus(rawValue: statusRaw) else {
                throw BoardError(message: "invalid status '\(statusRaw)'")
            }
            emitJSON(try store.setStatus(taskRef: taskRef, status: st.databaseValue, memberID: f.values["--agent"], projectID: scope.projectID, streamID: streamID))

        case "request-changes":
            let f = try parseFlags(rest, valueFlags: ["--agent", "--text", "--file"])
            guard f.positionals.count >= 2 else {
                throw BoardError(message: "use: agent request-changes SESSION [STREAM] TASK --text|--file")
            }
            let scope = try store.readBinding(db, session: f.positionals[0])
            if scope.isWorker { throw BoardError(message: "request-changes requires an orchestrator binding") }
            let (streamID, taskRef): (String?, String)
            if f.positionals.count >= 3 {
                streamID = try store.resolveStreamForScope(db, scope: scope, selector: f.positionals[1])
                taskRef = f.positionals[2]
            } else {
                streamID = scope.streamID
                taskRef = f.positionals[1]
            }
            emitJSON(try store.requestChanges(taskRef: taskRef, feedback: try readBody(values: f.values), memberID: f.values["--agent"], projectID: scope.projectID, streamID: streamID))

        case "delete-task":
            guard rest.count >= 2 else { throw BoardError(message: "use: agent delete-task SESSION [STREAM] TASK") }
            let scope = try store.readBinding(db, session: rest[0])
            if scope.isWorker { throw BoardError(message: "delete-task requires an orchestrator binding") }
            let (streamID, taskRef): (String?, String)
            if rest.count >= 3 {
                streamID = try store.resolveStreamForScope(db, scope: scope, selector: rest[1])
                taskRef = rest[2]
            } else {
                streamID = scope.streamID
                taskRef = rest[1]
            }
            emitJSON(try store.deleteTask(taskRef: taskRef, projectID: scope.projectID, streamID: streamID))

        case "detach-agent":
            guard rest.count >= 3 else { throw BoardError(message: "use: agent detach-agent SESSION STREAM MEMBER_UUID") }
            let scope = try store.readBinding(db, session: rest[0])
            if scope.isWorker { throw BoardError(message: "detach-agent requires an orchestrator binding") }
            let streamID = try store.resolveStreamForScope(db, scope: scope, selector: rest[1])
            emitJSON(try store.detachMember(streamID: streamID, memberID: rest[2]))

        case "retry":
            guard rest.count >= 3 else { throw BoardError(message: "use: agent retry SESSION STREAM TASK.ATTEMPT") }
            let scope = try store.readBinding(db, session: rest[0])
            if scope.isWorker { throw BoardError(message: "retry requires an orchestrator binding") }
            let streamID = try store.resolveStreamForScope(db, scope: scope, selector: rest[1])
            let receipt = try TaskReceipt.parse(rest[2])
            emitJSON(try store.retry(streamID: streamID, taskRef: receipt.taskRef, attempt: receipt.attempt))

        default:
            throw BoardError(message: "unknown agent action '\(action)'")
        }
    }

    // MARK: - stream / pipe subcommands

    private static func handleStream(_ args: [String], paths: AIBoardPaths) throws {
        guard let action = args.first else {
            throw BoardError(message: "missing stream subcommand (use: projects, ensure-project, create, rename, delete, clear-done, list, create-task, enqueue, move-task, set-readiness, edit-task, set-status, request-changes, delete-task, detach-agent, detach-orchestrator, claim, current, report, reports, retry)")
        }
        let rest = Array(args.dropFirst())
        let store = PipeStore(paths: paths)

        switch action {
        case "projects":
            let f = try parseFlags(rest, valueFlags: ["--hop"])
            let hop = f.values["--hop"].map(AIBoardPaths.standardize) ?? AIBoardPaths.defaultHopBinary
            let cat = store.projects(hopBinary: hop)
            let projs: [[String: Any]] = cat.projects.map {
                [
                    "id": $0.uuid ?? NSNull(),
                    "hop_key": $0.hopKey,
                    "name": $0.name,
                    "scope": $0.scope,
                    "path": $0.path ?? NSNull(),
                    "available": $0.available
                ]
            }
            emitJSON(["projects": projs, "hop_error": (cat.hopError as Any?) ?? NSNull()] as [String: Any])

        case "ensure-project":
            let f = try parseFlags(rest, valueFlags: ["--name", "--scope"])
            guard let hopKey = f.positionals.first else {
                throw BoardError(message: "use: stream ensure-project HOP_KEY [--name NAME] [--scope SCOPE]")
            }
            let row = try store.ensureProject(hopKey: hopKey, name: f.values["--name"], scope: f.values["--scope"])
            emitJSON(["id": row.id, "hop_key": row.hopKey, "name": row.name, "scope": row.scope])

        case "create":
            let f = try parseFlags(rest)
            guard f.positionals.count >= 2 else { throw BoardError(message: "use: stream create PROJECT NAME") }
            emitJSON(try store.createStream(project: f.positionals[0], name: f.positionals[1]))

        case "rename":
            let f = try parseFlags(rest)
            guard f.positionals.count >= 2 else { throw BoardError(message: "use: stream rename STREAM_UUID NAME") }
            emitJSON(try store.renameStream(streamID: f.positionals[0], to: f.positionals[1]))

        case "delete":
            guard let streamID = rest.first else { throw BoardError(message: "use: stream delete STREAM_UUID") }
            emitJSON(try store.deleteStream(streamID: streamID))

        case "clear-done":
            guard let streamID = rest.first else { throw BoardError(message: "use: stream clear-done STREAM_UUID") }
            emitJSON(try store.clearDone(streamID: streamID))

        case "list":
            let f = try parseFlags(rest, valueFlags: ["--project", "--selected"])
            emitJSON(try store.overviewJSON(project: f.values["--project"], selectedStream: f.values["--selected"]))

        case "enqueue":
            let f = try parseFlags(rest, valueFlags: ["--text", "--file"], boolFlags: ["--draft"])
            guard f.positionals.count >= 2 else { throw BoardError(message: "use: stream enqueue STREAM_UUID TITLE --text|--file") }
            emitJSON(try store.createTask(
                project: nil, streamID: f.positionals[0], title: f.positionals[1],
                body: try readBody(values: f.values), draft: f.bools.contains("--draft")
            ))

        case "create-task":
            let f = try parseFlags(rest, valueFlags: ["--stream", "--pipe", "--text", "--file"], boolFlags: ["--draft"])
            guard f.positionals.count >= 2 else { throw BoardError(message: "use: stream create-task PROJECT TITLE [--stream UUID] [--draft] --text|--file") }
            emitJSON(try store.createTask(
                project: f.positionals[0], streamID: f.values["--stream"] ?? f.values["--pipe"],
                title: f.positionals[1], body: try readBody(values: f.values), draft: f.bools.contains("--draft")
            ))

        case "move-task":
            let f = try parseFlags(rest, valueFlags: ["--stream", "--pipe", "--project"], boolFlags: ["--inbox"])
            guard let taskRef = f.positionals.first else {
                throw BoardError(message: "use: stream move-task TASK_REF (--stream UUID | --inbox) [--project PROJECT]")
            }
            let targetStream = f.bools.contains("--inbox") ? nil : (f.values["--stream"] ?? f.values["--pipe"])
            guard f.bools.contains("--inbox") || targetStream != nil else {
                throw BoardError(message: "specify --stream UUID or --inbox")
            }
            var expectedProjID: String?
            if let pSel = f.values["--project"] {
                let db = try store.connect(initialize: false)
                expectedProjID = try store.findProject(db, selector: pSel)?.id ?? pSel
            }
            emitJSON(try store.moveTask(taskRef: taskRef, toStreamSelector: targetStream, expectedProjectID: expectedProjID))

        case "set-readiness":
            let f = try parseFlags(rest, valueFlags: ["--project", "--stream", "--pipe"])
            guard f.positionals.count >= 2 else {
                throw BoardError(message: "use: stream set-readiness TASK_REF ready|draft [--project P] [--stream S]")
            }
            let (taskRef, readyRaw) = f.positionals.count >= 3
                ? (f.positionals[1], f.positionals[2])
                : (f.positionals[0], f.positionals[1])
            let streamID = f.positionals.count >= 3 ? f.positionals[0] : (f.values["--stream"] ?? f.values["--pipe"])
            guard readyRaw == "ready" || readyRaw == "draft" else {
                throw BoardError(message: "readiness must be 'ready' or 'draft'")
            }
            emitJSON(try store.setReadiness(taskRef: taskRef, ready: readyRaw == "ready", projectID: f.values["--project"], streamID: streamID))

        case "edit-draft", "edit-task":
            let f = try parseFlags(rest, valueFlags: ["--text", "--file", "--project", "--stream", "--pipe"])
            guard f.positionals.count >= 2 else {
                throw BoardError(message: "use: stream edit-task TASK_REF TITLE --text|--file")
            }
            let (streamID, taskRef, title): (String?, String, String)
            if f.positionals.count >= 3 {
                streamID = f.positionals[0]
                taskRef = f.positionals[1]
                title = f.positionals[2]
            } else {
                streamID = f.values["--stream"] ?? f.values["--pipe"]
                taskRef = f.positionals[0]
                title = f.positionals[1]
            }
            emitJSON(try store.editTask(taskRef: taskRef, title: title, body: try readBody(values: f.values), projectID: f.values["--project"], streamID: streamID))

        case "set-status":
            let f = try parseFlags(rest, valueFlags: ["--agent", "--project", "--stream", "--pipe"])
            guard f.positionals.count >= 2 else {
                throw BoardError(message: "use: stream set-status TASK_REF STATUS [--agent MEMBER_UUID]")
            }
            let (streamID, taskRef, statusRaw): (String?, String, String)
            if f.positionals.count >= 3 {
                streamID = f.positionals[0]
                taskRef = f.positionals[1]
                statusRaw = f.positionals[2]
            } else {
                streamID = f.values["--stream"] ?? f.values["--pipe"]
                taskRef = f.positionals[0]
                statusRaw = f.positionals[1]
            }
            guard let st = TaskStatus(rawValue: statusRaw) else {
                throw BoardError(message: "invalid status '\(statusRaw)'")
            }
            emitJSON(try store.setStatus(taskRef: taskRef, status: st.databaseValue, memberID: f.values["--agent"], projectID: f.values["--project"], streamID: streamID))

        case "request-changes":
            let f = try parseFlags(rest, valueFlags: ["--agent", "--text", "--file", "--project", "--stream", "--pipe"])
            guard !f.positionals.isEmpty else {
                throw BoardError(message: "use: stream request-changes TASK_REF --text|--file")
            }
            let (streamID, taskRef): (String?, String) = f.positionals.count >= 2
                ? (f.positionals[0], f.positionals[1])
                : (f.values["--stream"] ?? f.values["--pipe"], f.positionals[0])
            emitJSON(try store.requestChanges(taskRef: taskRef, feedback: try readBody(values: f.values), memberID: f.values["--agent"], projectID: f.values["--project"], streamID: streamID))

        case "delete-task":
            let f = try parseFlags(rest, valueFlags: ["--project", "--stream", "--pipe"])
            guard !f.positionals.isEmpty else { throw BoardError(message: "use: stream delete-task TASK_REF") }
            let (streamID, taskRef): (String?, String) = f.positionals.count >= 2
                ? (f.positionals[0], f.positionals[1])
                : (f.values["--stream"] ?? f.values["--pipe"], f.positionals[0])
            emitJSON(try store.deleteTask(taskRef: taskRef, projectID: f.values["--project"], streamID: streamID))

        case "detach-agent":
            guard rest.count >= 2 else { throw BoardError(message: "use: stream detach-agent STREAM_UUID MEMBER_UUID") }
            emitJSON(try store.detachMember(streamID: rest[0], memberID: rest[1]))

        case "detach-orchestrator":
            guard let session = rest.first else { throw BoardError(message: "use: stream detach-orchestrator SESSION_UUID") }
            emitJSON(try store.detachOrchestrator(session: session))

        case "claim":
            let f = try parseFlags(rest, valueFlags: ["--wait"])
            guard let memberID = f.positionals.first else { throw BoardError(message: "use: stream claim MEMBER_UUID [--wait SECONDS]") }
            let wait = try doubleFlag(f.values["--wait"], default: 0, name: "--wait")
            if let task = try store.claim(memberID: memberID, wait: wait) {
                emitJSON([
                    "id": task.id, "seq": task.seq, "stream_id": task.streamID, "title": task.title,
                    "body": task.body, "status": task.status, "attempt": task.attempt,
                    "queued_at": task.queuedAt, "claimed_at": (task.claimedAt as Any?) ?? NSNull(),
                    "member_id": (task.memberID as Any?) ?? NSNull()
                ] as [String: Any])
            } else {
                print("null")
            }

        case "current":
            guard let memberID = rest.first else { throw BoardError(message: "use: stream current MEMBER_UUID") }
            if let task = try store.currentTask(memberID: memberID) {
                emitJSON([
                    "id": task.id, "seq": task.seq, "stream_id": task.streamID, "title": task.title,
                    "body": task.body, "status": task.status, "attempt": task.attempt,
                    "queued_at": task.queuedAt, "claimed_at": (task.claimedAt as Any?) ?? NSNull(),
                    "member_id": (task.memberID as Any?) ?? NSNull()
                ] as [String: Any])
            } else {
                print("null")
            }

        case "report":
            let f = try parseFlags(rest, valueFlags: ["--text", "--file"], boolFlags: ["--for-review"])
            guard f.positionals.count >= 4, let attempt = Int(f.positionals[2]),
                  let kind = ReportKind(rawValue: f.positionals[3]) else {
                throw BoardError(message: "use: stream report MEMBER_UUID TASK_REF ATTEMPT progress|blocked|done --text|--file")
            }
            emitJSON(try store.report(
                memberID: f.positionals[0], taskRef: f.positionals[1], attempt: attempt,
                kind: kind, body: try readBody(values: f.values), forReview: f.bools.contains("--for-review")
            ))

        case "reports":
            let f = try parseFlags(rest, valueFlags: ["--after", "--limit"])
            guard let streamID = f.positionals.first else { throw BoardError(message: "use: stream reports STREAM_UUID") }
            let after = try intFlag(f.values["--after"], default: 0, name: "--after")
            let limit = try intFlag(f.values["--limit"], default: 25, name: "--limit")
            let res = try store.reports(streamID: streamID, after: after, limit: limit)
            let reps = res.reports.map {
                [
                    "id": $0.id, "cursor": $0.cursor, "task_id": $0.taskId, "seq": $0.taskSeq,
                    "title": $0.title, "attempt": $0.attempt, "kind": $0.kind, "body": $0.body, "at": $0.atRaw
                ] as [String: Any]
            }
            emitJSON(["reports": reps, "cursor": res.cursor])

        case "retry":
            guard rest.count >= 3, let attempt = Int(rest[2]) else {
                throw BoardError(message: "use: stream retry STREAM_UUID TASK_REF ATTEMPT")
            }
            emitJSON(try store.retry(streamID: rest[0], taskRef: rest[1], attempt: attempt))

        default:
            throw BoardError(message: "unknown stream action '\(action)'")
        }
    }

    // MARK: - Tactical Board Subcommands

    private static func handleTactical(command: String, args: [String], paths: AIBoardPaths, actor: String) throws {
        let store = TacticalStore(paths: paths)
        switch command {
        case "list", "business", "show", "render":
            let f = try parseFlags(args, valueFlags: ["--zoom", "--project", "--id", "--item", "--out"], boolFlags: ["--all", "--md"])
            let project = f.values["--project"]
            let itemID = command == "show" ? f.positionals.first : (f.values["--id"] ?? f.values["--item"])
            let zoom = command == "business" ? "business" : (f.values["--zoom"] ?? (itemID != nil ? "item" : (project != nil ? "features" : "focus")))
            let rendered = try store.render(zoom: zoom, project: project, itemID: itemID, showAll: f.bools.contains("--all"), markdown: f.bools.contains("--md"))
            if let out = f.values["--out"] {
                let url = AIBoardPaths.standardize(out)
                try FileSync.atomicWrite(Data((rendered + "\n").utf8), to: url, permissions: 0o600)
                print(url.path)
            } else {
                print(rendered)
            }

        case "next":
            let f = try parseFlags(args, valueFlags: ["--project", "--owner"])
            print(try store.nextItem(project: f.values["--project"], owner: f.values["--owner"]))

        case "log":
            let f = try parseFlags(args, valueFlags: ["--project", "--since"])
            let since = try f.values["--since"].map { try TacticalStore.cutoff($0) }
            let db = try store.connect()
            let rows = try store.events(db, since: since, project: f.values["--project"])
            if rows.isEmpty {
                print("No events.")
            } else {
                for r in rows {
                    print("\(AIBoardTime.formatWarsaw(r.at))  \(r.actor) · \(r.action) · \(r.itemID)  \(r.summary)")
                }
            }

        case "add", "set", "done":
            let f = try parseFlags(
                args,
                valueFlags: ["--id", "--title", "--project", "--level", "--parent", "--parent-id", "--status",
                             "--priority", "--owner", "--ref", "--brief-path", "--target", "--session-id", "--milestones"],
                multiFlags: ["--evidence", "--done-note", "--next", "--next-note"],
                boolFlags: ["--clear-next", "--clear-evidence", "--verified"]
            )
            var req = TacticalUpsertRequest()
            req.actor = actor
            if command == "add" {
                req.id = f.values["--id"]
                req.title = f.values["--title"] ?? f.positionals.first
            } else {
                req.id = f.positionals.first ?? f.values["--id"]
                req.title = f.values["--title"]
            }
            req.project = f.values["--project"]
            if let rawLevel = f.values["--level"] {
                guard let lvl = TacticalLevel(rawValue: rawLevel) else { throw BoardError(message: "invalid level '\(rawLevel)'") }
                req.level = lvl
            }
            req.parentID = f.values["--parent"] ?? f.values["--parent-id"]
            if command == "done" {
                req.status = f.bools.contains("--verified") ? .verified : .done
            } else if let rawSt = f.values["--status"] {
                guard let st = TacticalStatus(rawValue: rawSt) else { throw BoardError(message: "invalid status '\(rawSt)'") }
                req.status = st
            }
            if let rawP = f.values["--priority"] {
                guard let p = Int(rawP) else { throw BoardError(message: "--priority must be an integer") }
                req.priority = p
            }
            req.owner = f.values["--owner"]
            req.ref = f.values["--ref"]
            req.briefPath = f.values["--brief-path"]
            req.target = f.values["--target"]
            req.sessionID = f.values["--session-id"]
            req.milestones = f.values["--milestones"]
            req.evidence = (f.multi["--evidence"] ?? []) + (f.multi["--done-note"] ?? [])
            req.next = (f.multi["--next"] ?? []) + (f.multi["--next-note"] ?? [])
            req.clearEvidence = f.bools.contains("--clear-evidence")
            req.clearNext = f.bools.contains("--clear-next")
            let saved = try store.save(req, creating: command == "add", actionOverride: command == "done" ? req.status?.rawValue : nil)
            print(saved.id)

        case "archive":
            let f = try parseFlags(args, valueFlags: ["--project", "--before"])
            let keys = try store.archive(ids: f.positionals, project: f.values["--project"], before: f.values["--before"], actor: actor)
            print("Archived " + (keys.isEmpty ? "0 items" : keys.joined(separator: ", ")))

        default:
            throw BoardError(message: "unknown command '\(command)'")
        }
    }

    // MARK: - Helpers

    private struct ParsedFlags {
        var positionals: [String] = []
        var values: [String: String] = [:]
        var multi: [String: [String]] = [:]
        var bools: Set<String> = []
    }

    private static func parseFlags(
        _ args: [String],
        valueFlags: Set<String> = [],
        multiFlags: Set<String> = [],
        boolFlags: Set<String> = []
    ) throws -> ParsedFlags {
        var out = ParsedFlags()
        var idx = 0
        var literalOnly = false
        while idx < args.count {
            let a = args[idx]
            if literalOnly {
                out.positionals.append(a)
                idx += 1
                continue
            }
            if a == "--" {
                literalOnly = true
                idx += 1
                continue
            }
            if boolFlags.contains(a) {
                out.bools.insert(a)
                idx += 1
            } else if valueFlags.contains(a) {
                guard idx + 1 < args.count else { throw BoardError(message: "\(a) requires a value") }
                out.values[a] = args[idx + 1]
                idx += 2
            } else if multiFlags.contains(a) {
                guard idx + 1 < args.count else { throw BoardError(message: "\(a) requires a value") }
                out.multi[a, default: []].append(args[idx + 1])
                idx += 2
            } else if a.hasPrefix("-") {
                throw BoardError(message: "unrecognized option \(a)")
            } else {
                out.positionals.append(a)
                idx += 1
            }
        }
        return out
    }

    private static func readBody(values: [String: String]) throws -> String {
        if let text = values["--text"] { return text }
        guard let file = values["--file"] else {
            throw BoardError(message: "provide --text or --file")
        }
        if file == "-" {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            return String(decoding: data, as: UTF8.self)
        }
        return try String(contentsOf: AIBoardPaths.standardize(file), encoding: .utf8)
    }

    private static func intFlag(_ raw: String?, default fallback: Int, name: String) throws -> Int {
        guard let raw else { return fallback }
        guard let v = Int(raw) else { throw BoardError(message: "\(name) must be an integer") }
        return v
    }

    private static func doubleFlag(_ raw: String?, default fallback: Double, name: String) throws -> Double {
        guard let raw else { return fallback }
        guard let v = Double(raw) else { throw BoardError(message: "\(name) must be a number") }
        return v
    }

    private static func emitJSON(_ object: Any) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            print("{}")
            return
        }
        print(text)
    }

    private static func printUsage() {
        print("""
        ai-board \(AIBoardMetadata.version) — Native macOS Swift work board, streams, live telemetry & MCP server.

        Home: ~/.ai-board/ (board.db + tactical.db; override with AI_BOARD_HOME, --db, --board-db, --tactical-db)

        Usage:
          ai-board mcp                                   Run the built-in stdio MCP server (4 compact tools)
          ai-board agent bind --target UUID [--role ...] Bind to any Project or Stream UUIDv7
          ai-board agent status|take|resume|report ...   Operate a bound worker session
          ai-board agent assign|move|tasks|reports|peek  Orchestrate project/stream tasks & live telemetry
          ai-board agent pulse --session-id ID --event   Fast-path fail-open live hook pulse
          ai-board stream create|list|create-task ...    Manage projects, streams, and UUIDv7 tasks
          ai-board [list|business|show|add|set|done ...] Tactical board CLI (tactical.db)
          ai-board import-legacy [--from DIR]            Copy legacy tactical DB safely into ~/.ai-board/
        """)
    }
}
