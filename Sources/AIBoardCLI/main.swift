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
        "version", "mcp", "import-legacy", "agent", "pipe",
        "list", "business", "show", "next", "log", "add", "set", "done", "archive", "render", "help"
    ]

    private static func run(rawArgs: [String]) throws {
        var dbOpt: String?
        var tasksDBOpt: String?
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
            case "--tasks-db":
                guard i + 1 < rawArgs.count else { throw BoardError(message: "--tasks-db requires a path") }
                tasksDBOpt = rawArgs[i + 1]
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

        let paths = resolvePaths(command: command, dbOpt: dbOpt, tasksDBOpt: tasksDBOpt, tacticalDBOpt: tacticalDBOpt)
        if verbose {
            let line = "AI Board home: \(paths.home.path) (tasks: \(paths.tasksDB.path), board: \(paths.tacticalDB.path))\n"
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
        case "pipe":
            try handlePipe(subArgs, paths: paths)
        default:
            try handleTactical(command: command, args: subArgs, paths: paths, actor: actor)
        }
    }

    private static func resolvePaths(command: String, dbOpt: String?, tasksDBOpt: String?, tacticalDBOpt: String?) -> AIBoardPaths {
        var tDB = tasksDBOpt.map(AIBoardPaths.standardize)
        var bDB = tacticalDBOpt.map(AIBoardPaths.standardize)
        if let dbOpt {
            let url = AIBoardPaths.standardize(dbOpt)
            if command == "pipe" || command == "agent" {
                if tDB == nil { tDB = url }
            } else if command == "mcp" {
                if url.lastPathComponent == "board.db" {
                    if bDB == nil { bDB = url }
                } else {
                    if tDB == nil { tDB = url }
                }
            } else {
                if bDB == nil { bDB = url }
            }
        }
        return AIBoardPaths(tasksDBOverride: tDB, tacticalDBOverride: bDB)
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
            throw BoardError(message: "missing agent subcommand (use: projects, bind, status, take, resume, report, tasks, task, assign, edit-draft, edit-task, set-readiness, set-status, request-changes, delete-task, detach-agent, retry, reports, pulse, peek)")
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
                ["id": $0.id, "name": $0.name, "scope": $0.scope, "path": $0.path as Any, "available": $0.available]
            }
            emitJSON(["projects": projs, "hop_error": cat.hopError as Any])
            return
        }

        guard FileManager.default.fileExists(atPath: paths.tasksDB.path) else {
            throw BoardError(message: "open the intended board or create a pipe there first")
        }

        if action == "bind" {
            let f = try parseFlags(rest, valueFlags: [
                "--worker", "--project", "--pipe", "--role", "--checkout",
                "--vendor", "--session-name", "--session-id", "--journal"
            ])
            let result = try store.bindAgent(
                pipeSelector: f.values["--pipe"],
                workerInvitation: f.values["--worker"],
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

        let db = try store.connect(initialize: false)

        if action == "peek" {
            let f = try parseFlags(rest, valueFlags: ["--after", "--limit"])
            let after = try intFlag(f.values["--after"], default: 0, name: "--after")
            let limit = try intFlag(f.values["--limit"], default: 10, name: "--limit")
            guard f.positionals.count == 1 || f.positionals.count == 2 else {
                throw BoardError(message: "use: agent peek [SESSION] TARGET [--after CURSOR] [--limit 10]")
            }
            let scope: AgentBindingScope? = f.positionals.count == 2
                ? try store.readBinding(db, handle: f.positionals[0])
                : nil
            let target = f.positionals.last!
            let snap = try telemetry.peek(db: db, target: target, after: after, limit: limit, scope: scope)
            emitJSON(snap.toJSONObject(includeThoughts: true))
            return
        }

        switch action {
        case "status":
            guard let handle = rest.first else { throw BoardError(message: "agent status requires SESSION") }
            let scope = try store.readBinding(db, handle: handle)
            if scope.isWorker { _ = try store.validateWorkerBinding(db, scope: scope) }
            emitJSON(try store.agentStatus(db, scope: scope))

        case "take":
            let f = try parseFlags(rest, valueFlags: ["--wait"])
            guard let handle = f.positionals.first else { throw BoardError(message: "agent take requires SESSION") }
            let wait = try doubleFlag(f.values["--wait"], default: 0, name: "--wait")
            let scope = try store.readBinding(db, handle: handle)
            let worker = try store.validateWorkerBinding(db, scope: scope)
            do {
                if let task = try store.claim(worker: worker, wait: wait) {
                    emitJSON(["receipt": task.receipt, "title": task.title, "body": task.body])
                } else {
                    emitJSON(["state": "idle"])
                }
            } catch let err as BoardError where err.isRunningTaskConflict {
                throw BoardError(message: "this pipe already has a running task; use agent resume \(handle)")
            }

        case "resume":
            guard let handle = rest.first else { throw BoardError(message: "agent resume requires SESSION") }
            let scope = try store.readBinding(db, handle: handle)
            let worker = try store.validateWorkerBinding(db, scope: scope)
            if let task = try store.currentTask(worker: worker) {
                emitJSON(["receipt": task.receipt, "title": task.title, "body": task.body])
            } else {
                emitJSON(["state": "idle"])
            }

        case "report":
            let f = try parseFlags(rest, valueFlags: ["--text", "--file"], boolFlags: ["--for-review"])
            guard f.positionals.count >= 3 else { throw BoardError(message: "use: agent report SESSION TASK.ATTEMPT kind --text|--file") }
            let scope = try store.readBinding(db, handle: f.positionals[0])
            let worker = try store.validateWorkerBinding(db, scope: scope)
            let receipt = try TaskReceipt.parse(f.positionals[1])
            guard let kind = ReportKind(rawValue: f.positionals[2]) else {
                throw BoardError(message: "kind must be progress, blocked, or done")
            }
            let body = try readBody(values: f.values)
            emitJSON(try store.report(worker: worker, taskID: receipt.taskID, attempt: receipt.attempt,
                                      kind: kind, body: body, forReview: f.bools.contains("--for-review")))

        case "tasks":
            let f = try parseFlags(rest, valueFlags: ["--after", "--limit"], boolFlags: ["--inbox", "--all"])
            guard let handle = f.positionals.first else { throw BoardError(message: "use: agent tasks SESSION [PIPE | --inbox | --all]") }
            let scope = try store.readBinding(db, handle: handle)
            let after = try intFlag(f.values["--after"], default: 0, name: "--after")
            let limit = try intFlag(f.values["--limit"], default: 25, name: "--limit")
            let isInbox = f.bools.contains("--inbox")
            let isAll = f.bools.contains("--all") || (!scope.isWorker && scope.pipe == nil && f.positionals.count == 1 && !isInbox)
            if isInbox || isAll {
                if scope.isWorker || scope.pipe != nil {
                    throw BoardError(message: "project-wide task listing requires a project orchestrator binding")
                }
                emitJSON(try store.taskPage(db, project: scope.project, pipeID: nil, unassignedOnly: isInbox, after: after, limit: limit, includeDrafts: true))
            } else {
                let pipeID = try store.resolvePipe(db, scope: scope, selector: f.positionals.count > 1 ? f.positionals[1] : nil)
                emitJSON(try store.taskPage(db, project: scope.project, pipeID: pipeID, after: after, limit: limit, includeDrafts: !scope.isWorker))
            }

        case "task":
            guard rest.count >= 2, let taskID = Int(rest[1]) else { throw BoardError(message: "use: agent task SESSION TASK_ID") }
            let scope = try store.readBinding(db, handle: rest[0])
            emitJSON(try store.taskDetail(db, scope: scope, taskID: taskID))

        case "reports":
            let f = try parseFlags(rest, valueFlags: ["--after", "--limit", "--wait"])
            guard let handle = f.positionals.first else { throw BoardError(message: "use: agent reports SESSION [PIPE]") }
            let scope = try store.readBinding(db, handle: handle)
            let pipeID = try store.resolvePipe(db, scope: scope, selector: f.positionals.count > 1 ? f.positionals[1] : nil)
            let after = try intFlag(f.values["--after"], default: 0, name: "--after")
            let limit = try intFlag(f.values["--limit"], default: 25, name: "--limit")
            let wait = try doubleFlag(f.values["--wait"], default: 0, name: "--wait")
            let res = try store.reports(pipeID: pipeID, after: after, limit: limit, wait: wait)
            let workers = try telemetry.pipeWorkerSummaries(db: db, pipeID: pipeID).map { $0.toJSONObject() }
            let reps = res.reports.map {
                ["id": $0.id, "task_id": $0.taskId, "title": $0.title, "attempt": $0.attempt, "kind": $0.kind, "body": $0.body, "at": $0.atRaw] as [String: Any]
            }
            emitJSON(["reports": reps, "cursor": res.cursor, "workers": workers])

        case "assign":
            let f = try parseFlags(rest, valueFlags: ["--request", "--text", "--file"], boolFlags: ["--draft", "--inbox"])
            let toInbox = f.bools.contains("--inbox")
            guard f.positionals.count >= (toInbox ? 2 : 3) else {
                throw BoardError(message: "use: agent assign SESSION PIPE TITLE --text|--file (or --inbox SESSION TITLE)")
            }
            let scope = try store.readBinding(db, handle: f.positionals[0])
            if scope.isWorker { throw BoardError(message: "assign requires an orchestrator binding") }
            let pipeID: String?
            let title: String
            if toInbox {
                if scope.pipe != nil { throw BoardError(message: "--inbox requires a project-scoped orchestrator binding") }
                pipeID = nil
                title = f.positionals[1]
            } else {
                pipeID = try store.resolvePipe(db, scope: scope, selector: f.positionals[1])
                title = f.positionals[2]
            }
            let body = try readBody(values: f.values)
            let author = scope.author ?? SessionIdentity(vendor: "Unknown vendor", sessionName: "Unnamed session", sessionID: f.positionals[0]).label
            emitJSON(try store.createTask(project: scope.project, pipeID: pipeID, title: title, body: body,
                                          request: f.values["--request"], draft: f.bools.contains("--draft"), author: author))

        case "move":
            let f = try parseFlags(rest, valueFlags: ["--pipe"], boolFlags: ["--inbox"])
            guard f.positionals.count >= 2, let taskID = Int(f.positionals[1]) else {
                throw BoardError(message: "use: agent move SESSION TASK_ID (--pipe PIPE | --inbox)")
            }
            let scope = try store.readBinding(db, handle: f.positionals[0])
            if scope.isWorker || scope.pipe != nil {
                throw BoardError(message: "move requires a project-scoped orchestrator binding")
            }
            let targetPipe: String?
            if f.bools.contains("--inbox") {
                targetPipe = nil
            } else if let sel = f.values["--pipe"] ?? (f.positionals.count >= 3 ? f.positionals[2] : nil) {
                targetPipe = try store.resolvePipe(db, scope: scope, selector: sel)
            } else {
                throw BoardError(message: "specify --pipe PIPE or --inbox")
            }
            emitJSON(try store.moveTask(taskID: taskID, toPipeID: targetPipe, expectedProject: scope.project))

        case "set-readiness":
            guard rest.count >= 4, let taskID = Int(rest[2]), (rest[3] == "ready" || rest[3] == "draft") else {
                throw BoardError(message: "use: agent set-readiness SESSION PIPE TASK ready|draft")
            }
            let scope = try store.readBinding(db, handle: rest[0])
            if scope.isWorker { throw BoardError(message: "set-readiness requires a project orchestrator binding") }
            let pipeID = try store.resolvePipe(db, scope: scope, selector: rest[1])
            emitJSON(try store.setReadiness(pipeID: pipeID, taskID: taskID, ready: rest[3] == "ready"))

        case "edit-draft", "edit-task":
            let f = try parseFlags(rest, valueFlags: ["--text", "--file"])
            guard f.positionals.count >= 4, let taskID = Int(f.positionals[2]) else {
                throw BoardError(message: "use: agent \(action) SESSION PIPE TASK TITLE --text|--file")
            }
            let scope = try store.readBinding(db, handle: f.positionals[0])
            if scope.isWorker { throw BoardError(message: "\(action) requires a project orchestrator binding") }
            let pipeID = try store.resolvePipe(db, scope: scope, selector: f.positionals[1])
            let body = try readBody(values: f.values)
            if action == "edit-draft" {
                emitJSON(try store.editDraft(pipeID: pipeID, taskID: taskID, title: f.positionals[3], body: body))
            } else {
                emitJSON(try store.editTask(pipeID: pipeID, taskID: taskID, title: f.positionals[3], body: body))
            }

        case "set-status":
            let f = try parseFlags(rest, valueFlags: ["--agent"])
            guard f.positionals.count >= 4, let taskID = Int(f.positionals[2]),
                  let st = TaskStatus(rawValue: f.positionals[3]) else {
                throw BoardError(message: "use: agent set-status SESSION PIPE TASK STATUS [--agent M-...]")
            }
            let scope = try store.readBinding(db, handle: f.positionals[0])
            if scope.isWorker { throw BoardError(message: "set-status requires a project orchestrator binding") }
            let pipeID = try store.resolvePipe(db, scope: scope, selector: f.positionals[1])
            emitJSON(try store.setStatus(pipeID: pipeID, taskID: taskID, status: st.databaseValue, memberID: f.values["--agent"]))

        case "request-changes":
            let f = try parseFlags(rest, valueFlags: ["--agent", "--text", "--file"])
            guard f.positionals.count >= 3, let taskID = Int(f.positionals[2]) else {
                throw BoardError(message: "use: agent request-changes SESSION PIPE TASK --text|--file")
            }
            let scope = try store.readBinding(db, handle: f.positionals[0])
            if scope.isWorker { throw BoardError(message: "request-changes requires a project orchestrator binding") }
            let pipeID = try store.resolvePipe(db, scope: scope, selector: f.positionals[1])
            emitJSON(try store.requestChanges(pipeID: pipeID, taskID: taskID, feedback: try readBody(values: f.values), memberID: f.values["--agent"]))

        case "delete-task":
            guard rest.count >= 3, let taskID = Int(rest[2]) else { throw BoardError(message: "use: agent delete-task SESSION PIPE TASK") }
            let scope = try store.readBinding(db, handle: rest[0])
            if scope.isWorker { throw BoardError(message: "delete-task requires a project orchestrator binding") }
            let pipeID = try store.resolvePipe(db, scope: scope, selector: rest[1])
            emitJSON(try store.deleteTask(pipeID: pipeID, taskID: taskID))

        case "detach-agent":
            guard rest.count >= 3 else { throw BoardError(message: "use: agent detach-agent SESSION PIPE AGENT") }
            let scope = try store.readBinding(db, handle: rest[0])
            if scope.isWorker { throw BoardError(message: "detach-agent requires a project orchestrator binding") }
            let pipeID = try store.resolvePipe(db, scope: scope, selector: rest[1])
            emitJSON(try store.detachMember(pipeID: pipeID, memberID: rest[2]))

        case "retry":
            guard rest.count >= 3 else { throw BoardError(message: "use: agent retry SESSION PIPE TASK.ATTEMPT") }
            let scope = try store.readBinding(db, handle: rest[0])
            if scope.isWorker { throw BoardError(message: "retry requires a project orchestrator binding") }
            let pipeID = try store.resolvePipe(db, scope: scope, selector: rest[1])
            let receipt = try TaskReceipt.parse(rest[2])
            emitJSON(try store.retry(pipeID: pipeID, taskID: receipt.taskID, attempt: receipt.attempt))

        default:
            throw BoardError(message: "unknown agent action '\(action)'")
        }
    }

    // MARK: - pipe subcommands

    private static func handlePipe(_ args: [String], paths: AIBoardPaths) throws {
        guard let action = args.first else {
            throw BoardError(message: "missing pipe subcommand")
        }
        let rest = Array(args.dropFirst())
        let store = PipeStore(paths: paths)

        switch action {
        case "projects":
            let f = try parseFlags(rest, valueFlags: ["--hop"])
            let hop = f.values["--hop"].map(AIBoardPaths.standardize) ?? AIBoardPaths.defaultHopBinary
            let cat = store.projects(hopBinary: hop)
            let projs: [[String: Any]] = cat.projects.map {
                ["id": $0.id, "name": $0.name, "scope": $0.scope, "path": $0.path as Any, "available": $0.available]
            }
            emitJSON(["projects": projs, "hop_error": cat.hopError as Any])

        case "create":
            let f = try parseFlags(rest)
            guard f.positionals.count >= 2 else { throw BoardError(message: "use: pipe create PROJECT NAME") }
            emitJSON(try store.createPipe(project: f.positionals[0], name: f.positionals[1]))

        case "rename":
            let f = try parseFlags(rest)
            guard f.positionals.count >= 2 else { throw BoardError(message: "use: pipe rename PIPE NAME") }
            emitJSON(try store.renamePipe(pipeID: f.positionals[0], to: f.positionals[1]))

        case "delete":
            guard let pipeID = rest.first else { throw BoardError(message: "use: pipe delete PIPE") }
            emitJSON(try store.deletePipe(pipeID: pipeID))

        case "clear-done":
            guard let pipeID = rest.first else { throw BoardError(message: "use: pipe clear-done PIPE") }
            emitJSON(try store.clearDone(pipeID: pipeID))

        case "list":
            let f = try parseFlags(rest, valueFlags: ["--project", "--selected", "--known-detail"])
            emitJSON(try store.overviewJSON(project: f.values["--project"], selectedPipe: f.values["--selected"]))

        case "invite":
            guard let pipeID = rest.first else { throw BoardError(message: "use: pipe invite PIPE") }
            emitJSON(["worker": try store.invite(pipeID: pipeID)])

        case "replace-worker":
            guard let pipeID = rest.first else { throw BoardError(message: "use: pipe replace-worker PIPE") }
            emitJSON(try store.replaceWorker(pipeID: pipeID))

        case "attach":
            guard let worker = rest.first else { throw BoardError(message: "use: pipe attach WORKER") }
            let info = try store.attachLegacyWorker(worker)
            print("Attached to \(info["name"] ?? "") (\(info["id"] ?? "")) in project \(info["project"] ?? "").")

        case "enqueue":
            let f = try parseFlags(rest, valueFlags: ["--text", "--file"], boolFlags: ["--draft"])
            guard f.positionals.count >= 2 else { throw BoardError(message: "use: pipe enqueue PIPE TITLE --text|--file") }
            emitJSON(try store.enqueue(pipeID: f.positionals[0], title: f.positionals[1],
                                       body: try readBody(values: f.values), draft: f.bools.contains("--draft")))

        case "create-task":
            let f = try parseFlags(rest, valueFlags: ["--pipe", "--text", "--file"], boolFlags: ["--draft"])
            guard f.positionals.count >= 2 else { throw BoardError(message: "use: pipe create-task PROJECT TITLE [--pipe P-...] [--draft] --text|--file") }
            emitJSON(try store.createTask(project: f.positionals[0], pipeID: f.values["--pipe"], title: f.positionals[1],
                                          body: try readBody(values: f.values), draft: f.bools.contains("--draft")))

        case "move-task":
            let f = try parseFlags(rest, valueFlags: ["--pipe", "--project"], boolFlags: ["--inbox"])
            guard let first = f.positionals.first, let taskID = Int(first) else {
                throw BoardError(message: "use: pipe move-task TASK_ID (--pipe P-... | --inbox)")
            }
            let targetPipe = f.bools.contains("--inbox") ? nil : f.values["--pipe"]
            guard f.bools.contains("--inbox") || targetPipe != nil else {
                throw BoardError(message: "specify --pipe P-... or --inbox")
            }
            emitJSON(try store.moveTask(taskID: taskID, toPipeID: targetPipe, expectedProject: f.values["--project"]))

        case "set-readiness":
            guard rest.count >= 3, let taskID = Int(rest[1]), (rest[2] == "ready" || rest[2] == "draft") else {
                throw BoardError(message: "use: pipe set-readiness PIPE TASK ready|draft")
            }
            emitJSON(try store.setReadiness(pipeID: rest[0], taskID: taskID, ready: rest[2] == "ready"))

        case "edit-draft", "edit-task":
            let f = try parseFlags(rest, valueFlags: ["--text", "--file"])
            guard f.positionals.count >= 3, let taskID = Int(f.positionals[1]) else {
                throw BoardError(message: "use: pipe \(action) PIPE TASK TITLE --text|--file")
            }
            let body = try readBody(values: f.values)
            if action == "edit-draft" {
                emitJSON(try store.editDraft(pipeID: f.positionals[0], taskID: taskID, title: f.positionals[2], body: body))
            } else {
                emitJSON(try store.editTask(pipeID: f.positionals[0], taskID: taskID, title: f.positionals[2], body: body))
            }

        case "set-status":
            let f = try parseFlags(rest, valueFlags: ["--agent"])
            guard f.positionals.count >= 3, let taskID = Int(f.positionals[1]),
                  let st = TaskStatus(rawValue: f.positionals[2]) else {
                throw BoardError(message: "use: pipe set-status PIPE TASK STATUS [--agent M-...]")
            }
            emitJSON(try store.setStatus(pipeID: f.positionals[0], taskID: taskID, status: st.databaseValue, memberID: f.values["--agent"]))

        case "request-changes":
            let f = try parseFlags(rest, valueFlags: ["--agent", "--text", "--file"])
            guard f.positionals.count >= 2, let taskID = Int(f.positionals[1]) else {
                throw BoardError(message: "use: pipe request-changes PIPE TASK --text|--file")
            }
            emitJSON(try store.requestChanges(pipeID: f.positionals[0], taskID: taskID, feedback: try readBody(values: f.values), memberID: f.values["--agent"]))

        case "delete-task":
            guard rest.count >= 2, let taskID = Int(rest[1]) else { throw BoardError(message: "use: pipe delete-task PIPE TASK") }
            emitJSON(try store.deleteTask(pipeID: rest[0], taskID: taskID))

        case "detach-agent":
            guard rest.count >= 2 else { throw BoardError(message: "use: pipe detach-agent PIPE AGENT") }
            emitJSON(try store.detachMember(pipeID: rest[0], memberID: rest[1]))

        case "detach-orchestrator":
            guard let session = rest.first else { throw BoardError(message: "use: pipe detach-orchestrator SESSION") }
            emitJSON(try store.detachOrchestrator(session: session))

        case "claim":
            let f = try parseFlags(rest, valueFlags: ["--wait"])
            guard let worker = f.positionals.first else { throw BoardError(message: "use: pipe claim WORKER [--wait SECONDS]") }
            let wait = try doubleFlag(f.values["--wait"], default: 0, name: "--wait")
            if let task = try store.claim(worker: worker, wait: wait) {
                emitJSON([
                    "id": task.id, "pipe_id": task.pipeID, "title": task.title, "body": task.body,
                    "status": task.status, "attempt": task.attempt, "queued_at": task.queuedAt,
                    "claimed_at": task.claimedAt as Any, "member_id": task.memberID as Any
                ])
            } else {
                print("null")
            }

        case "current":
            guard let worker = rest.first else { throw BoardError(message: "use: pipe current WORKER") }
            if let task = try store.currentTask(worker: worker) {
                emitJSON([
                    "id": task.id, "pipe_id": task.pipeID, "title": task.title, "body": task.body,
                    "status": task.status, "attempt": task.attempt, "queued_at": task.queuedAt,
                    "claimed_at": task.claimedAt as Any, "member_id": task.memberID as Any
                ])
            } else {
                print("null")
            }

        case "report":
            let f = try parseFlags(rest, valueFlags: ["--text", "--file"], boolFlags: ["--for-review"])
            guard f.positionals.count >= 4, let taskID = Int(f.positionals[1]), let attempt = Int(f.positionals[2]),
                  let kind = ReportKind(rawValue: f.positionals[3]) else {
                throw BoardError(message: "use: pipe report WORKER TASK ATTEMPT progress|blocked|done --text|--file")
            }
            emitJSON(try store.report(worker: f.positionals[0], taskID: taskID, attempt: attempt,
                                      kind: kind, body: try readBody(values: f.values), forReview: f.bools.contains("--for-review")))

        case "reports":
            let f = try parseFlags(rest, valueFlags: ["--after", "--limit"])
            guard let pipeID = f.positionals.first else { throw BoardError(message: "use: pipe reports PIPE") }
            let after = try intFlag(f.values["--after"], default: 0, name: "--after")
            let limit = try intFlag(f.values["--limit"], default: 25, name: "--limit")
            let res = try store.reports(pipeID: pipeID, after: after, limit: limit)
            let reps = res.reports.map {
                ["id": $0.id, "task_id": $0.taskId, "title": $0.title, "attempt": $0.attempt, "kind": $0.kind, "body": $0.body, "at": $0.atRaw] as [String: Any]
            }
            emitJSON(["reports": reps, "cursor": res.cursor])

        case "retry":
            guard rest.count >= 3, let taskID = Int(rest[1]), let attempt = Int(rest[2]) else {
                throw BoardError(message: "use: pipe retry PIPE TASK ATTEMPT")
            }
            emitJSON(try store.retry(pipeID: rest[0], taskID: taskID, attempt: attempt))

        default:
            throw BoardError(message: "unknown pipe action '\(action)'")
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
        ai-board \(AIBoardMetadata.version) — Native macOS Swift work board, agent pipes, live telemetry & MCP server.

        Home: ~/.ai-board/ (override with AI_BOARD_HOME, --db, --tasks-db, --tactical-db)

        Usage:
          ai-board mcp                                   Run the built-in stdio MCP server (12 typed tools)
          ai-board agent bind --pipe P-... [--role ...]  Bind a worker or orchestrator session
          ai-board agent status|take|resume|report ...   Operate a bound worker session
          ai-board agent assign|tasks|reports|peek ...   Orchestrate pipes and inspect live worker thoughts
          ai-board agent pulse --session-id ID --event   Fast-path fail-open live hook pulse
          ai-board pipe create|list|enqueue|claim ...    Direct pipe management commands
          ai-board import-legacy [--from DIR]            Copy legacy ~/.toolbelt/ai-board DBs into ~/.ai-board
          ai-board [PROJECT | show ID | add | set | done | archive | log | next]
        """)
    }
}
