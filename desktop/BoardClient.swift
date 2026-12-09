import Darwin
import Foundation

struct Project: Decodable, Identifiable, Equatable {
    let id: String
    let name: String
    let scope: String
    let path: String?
    let available: Bool
}

struct ProjectCatalog: Decodable {
    let projects: [Project]
    let hopError: String?
}

struct ProjectActivity: Equatable {
    let pipes: Int
    let waitingReview: Int
    let blocked: Int
    let running: Int
    let queued: Int

    var attentionCount: Int { waitingReview + blocked }
    var hasActivity: Bool { pipes > 0 }
}

struct AttentionItem: Identifiable, Equatable {
    let id: Int
    let project: String
    let pipeId: String
    let pipeName: String
    let title: String
    let status: String
}

enum PipeAttentionKind: Equatable {
    case blocked
    case review
    case nudge
}

struct ProjectPipe: Identifiable, Equatable {
    let id: String
    let name: String
    let drafts: Int
    let queued: Int
    let running: Int
    let waitingReview: Int
    let review: Int
    let blocked: Int
    let done: Int
    let attachedAt: String?
    let waiting: Bool
    let activeAgents: Int
    let waitingAgents: Int

    var reviewCount: Int { waitingReview + review }
    var activeCount: Int { running + blocked }

    var attentionKind: PipeAttentionKind? {
        if blocked > 0 { return .blocked }
        if waitingReview > 0 { return .review }
        if queued > 0 && running == 0 && !waiting { return .nudge }
        return nil
    }

    var hasAttention: Bool { attentionKind != nil }

    var status: String {
        if blocked > 0 && waitingReview > 0 { return "\(blocked) blocked · \(waitingReview) to review" }
        if blocked > 0 { return "\(blocked) blocked" }
        if waitingReview > 0 { return "\(waitingReview) waiting for review" }
        if running > 0 && waitingAgents > 0 { return "\(running) running · \(waitingAgents) waiting" }
        if running > 0 { return running == 1 ? "Task in progress" : "\(running) tasks in progress" }
        if waiting { return "Waiting for work" }
        if attachedAt == nil { return "Ready to attach" }
        if queued > 0 { return "Needs a nudge" }
        return "Attached"
    }

    var sidebarSummary: String {
        var parts: [String] = []
        if blocked > 0 { parts.append("\(blocked) blocked") }
        if waitingReview > 0 { parts.append("\(waitingReview) review") }
        if running > 0 { parts.append("\(running) running") }
        if queued > 0 { parts.append("\(queued) to do") }
        if parts.isEmpty { return status }
        if waiting && running == 0 && blocked == 0 && waitingReview == 0 {
            parts.append("Waiting")
        } else if queued > 0 && running == 0 && !waiting && attachedAt != nil && blocked == 0 && waitingReview == 0 {
            parts.append("Needs nudge")
        }
        return parts.joined(separator: " · ")
    }
}

struct PipeTask: Identifiable, Equatable {
    let id: Int
    let title: String
    let status: String
    let attempt: Int
    let createdAt: Date?
    let createdBy: String?
    let agentId: String?
    let agent: String?
    let reportCount: Int

    var statusLabel: String {
        switch status {
        case "queued": return "To Do"
        case "running": return "In Progress"
        case "waiting_review": return "Waiting for Review"
        default: return status.capitalized
        }
    }

    var detailLine: String {
        let label = "#\(id)"
        return attempt > 1 ? "\(label) · Attempt \(attempt)" : label
    }

    var agentLabel: String {
        if let agent { return agent }
        if status == "running" { return "Classic worker" }
        return attempt > 0 && status != "queued" && status != "draft" ? "Session unavailable" : "Unassigned"
    }

    var isEditable: Bool { status == "draft" || status == "queued" }
    var canRequestChanges: Bool {
        status == "waiting_review" || status == "review" || status == "blocked" || status == "done"
    }
}

struct PipeMember: Identifiable, Equatable {
    let id: String
    let label: String
    let vendor: String
    let sessionName: String
    let sessionId: String
    let busy: Bool
    let waiting: Bool
    let currentTaskId: Int?
    let currentTaskTitle: String?
}

struct PipeReport: Identifiable, Equatable {
    let id: Int
    let taskId: Int
    let body: String
    let kind: String
    let attempt: Int
    let at: Date

    var statusLine: String {
        let label = "#\(taskId) · \(kind.capitalized)"
        let timestamp = at.formatted(date: .omitted, time: .shortened)
        return attempt > 1 ? "\(label) · Attempt \(attempt) · \(timestamp)" : "\(label) · \(timestamp)"
    }
}

enum TaskFilter: String, Hashable, CaseIterable {
    case all
    case needsReview
    case ready
    case inProgress
    case drafts
    case done

    var sqlClause: String? {
        switch self {
        case .all: return nil
        case .needsReview: return "t.status IN ('waiting_review','review')"
        case .ready: return "t.status='queued'"
        case .inProgress: return "t.status IN ('running','blocked')"
        case .drafts: return "t.status='draft'"
        case .done: return "t.status='done'"
        }
    }

    var emptyLabel: String {
        switch self {
        case .all: return "No tasks yet"
        case .needsReview: return "Nothing waiting for review"
        case .ready: return "No tasks in To Do"
        case .inProgress: return "No active or blocked tasks"
        case .drafts: return "No drafts"
        case .done: return "No completed tasks"
        }
    }
}

struct BoardSelection: Equatable {
    let project: String
    let pipe: String?
    let filter: TaskFilter
    let search: String
    let taskLimit: Int
    let expandedTask: Int?
    let reportLimit: Int

    init(project: String, pipe: String?, filter: TaskFilter, search: String = "",
         taskLimit: Int, expandedTask: Int?, reportLimit: Int) {
        self.project = project
        self.pipe = pipe
        self.filter = filter
        self.search = search
        self.taskLimit = taskLimit
        self.expandedTask = expandedTask
        self.reportLimit = reportLimit
    }
}

struct TaskContent: Equatable {
    let id: Int
    let body: String
    let reports: [PipeReport]
    let hasEarlierReports: Bool
}

struct PipeDetail: Equatable {
    let id: String
    let worker: String
    let filter: TaskFilter
    let search: String
    let tasks: [PipeTask]
    let hasMoreTasks: Bool
    let members: [PipeMember]
    let expanded: TaskContent?
}

struct ProjectSnapshot: Equatable {
    let pipes: [ProjectPipe]
    let detail: PipeDetail?
    let activity: [String: ProjectActivity]
    let attention: [AttentionItem]

    static let empty = ProjectSnapshot(pipes: [], detail: nil, activity: [:], attention: [])
}

struct CreatedPipe: Decodable {
    let id: String
}

struct BoardError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

actor BoardClient {
    static let briefTemplate = """
    ## Goal

    Describe the concrete outcome.

    ## Constraints

    - Keep changes scoped to the target files.

    ## Verify

    - Run the project check command and record the observed result.

    ## Report

    Return changed files, check output, and any open questions.
    """

    private let python = URL(fileURLWithPath: "/usr/bin/python3")
    private let cli = Bundle.main.url(forResource: "ai-board", withExtension: "pyz")
    private let db: String
    private var database: BoardReader?

    init() {
        let args = CommandLine.arguments
        let override = args.firstIndex(of: "--db").flatMap { args.dropFirst($0 + 1).first }
        let path = override ?? ProcessInfo.processInfo.environment["AI_BOARD_PIPE_DB"]
            ?? "~/.local/state/ai-board/pipes.db"
        db = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    private func reader() throws -> BoardReader? {
        guard FileManager.default.fileExists(atPath: db) else {
            database = nil
            return nil
        }
        let identity = try BoardReader.fileIdentity(at: db)
        if let database, database.identity == identity { return database }
        let reader = try BoardReader(path: db, identity: identity)
        database = reader
        return reader
    }

    func snapshot(_ selection: BoardSelection) throws -> ProjectSnapshot {
        guard let reader = try reader() else { return .empty }
        return try reader.snapshot(selection)
    }

    func taskBody(_ id: Int, in pipe: String) throws -> String {
        guard let reader = try reader() else {
            throw BoardError(message: "The board database has not been initialized yet.")
        }
        return try reader.taskBody(id, in: pipe)
    }

    func latestReport(_ id: Int, in pipe: String) throws -> String {
        guard let reader = try reader() else {
            throw BoardError(message: "The board database has not been initialized yet.")
        }
        return try reader.latestReport(id, in: pipe)
    }

    func run(_ args: [String], input: String? = nil) throws -> Data {
        guard let cli else { throw BoardError(message: "The bundled AI Board command is missing.") }
        let process = Process()
        let output = Pipe()
        process.executableURL = python
        process.arguments = [cli.path, "--db", db, "pipe"] + args
        process.standardOutput = output
        process.standardError = output
        let stdin = try input.map(inputHandle)
        defer { try? stdin?.close() }
        process.standardInput = stdin ?? FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw BoardError(message: message.isEmpty ? "The AI Board command failed." : message)
        }
        return data
    }

    private func inputHandle(_ text: String) throws -> FileHandle {
        let template = FileManager.default.temporaryDirectory.appendingPathComponent("ai-board-input.XXXXXX")
        var path = Array(template.path.utf8CString)
        let descriptor = mkstemp(&path)
        guard descriptor >= 0 else { throw BoardError(message: "Could not prepare the task text.") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard unlink(path) == 0 else { throw BoardError(message: "Could not prepare the task text.") }
        try handle.write(contentsOf: Data(text.utf8))
        try handle.seek(toOffset: 0)
        return handle
    }

    func read<T: Decodable>(_ type: T.Type, _ args: [String]) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: run(args))
    }

    nonisolated func workerPrompt(_ worker: String, project: Project, vendor: String? = nil,
                                  name: String? = nil, sessionID: String = "") -> String {
        var args = ["agent", "bind", "--worker", worker, "--vendor", vendor ?? "VENDOR", "--session-name", name ?? "NAME"]
        if !sessionID.isEmpty { args += ["--session-id", sessionID] }
        let command = shellCommand(args)
        let identity = vendor == nil ? " Replace VENDOR and NAME with your client and this session's name. Add --session-id if known." : ""
        let location = project.path.map { " Hop lists the primary checkout at \(quote($0))." } ?? ""
        return [
            "Work this AI Board pipe for \(quote(project.id)).\(location)",
            "Run \(command) from the intended checkout and keep the returned session as SESSION.\(identity)",
            "Reuse the command prefix through agent.",
            "Use 'resume SESSION' first if a task is already assigned to you, 'take SESSION --wait 60' to pick up ready work, and 'status SESSION' to check without taking.",
            "Report with 'report SESSION TASK.ATTEMPT progress|blocked|done --file - <<'EOF' ... EOF' (or --text for a short line), using the receipt from take or resume.",
            "Add '--for-review' to a done report when the work needs human review.",
            "After reporting done or blocked, take the next task. Tell the operator when a wait returns idle."
        ].joined(separator: " ")
    }

    nonisolated func coordinatorPrompt(_ project: String, vendor: String? = nil,
                                       name: String? = nil, sessionID: String = "") -> String {
        var args = ["agent", "bind", "--project", project, "--vendor", vendor ?? "VENDOR", "--session-name", name ?? "NAME"]
        if !sessionID.isEmpty { args += ["--session-id", sessionID] }
        let command = shellCommand(args)
        let identity = vendor == nil ? " Replace VENDOR and NAME with your client and this session's name. Add --session-id if known." : ""
        return [
            "Coordinate \(quote(project)) in AI Board. Run \(command) and keep the returned session as SESSION.\(identity)",
            "Reuse the command prefix through agent.",
            "Use 'status SESSION' to inspect pipes and 'assign SESSION PIPE TITLE --request KEY --draft --file - <<'EOF' ... EOF' to save a draft.",
            "Structure Markdown briefs with ## Goal, ## Constraints, ## Verify, and ## Report sections.",
            "Use 'set-readiness SESSION PIPE TASK ready' to release a draft, and 'request-changes SESSION PIPE TASK --file -' to return a task with review notes.",
            "Keep one stable --request key per intended task and reuse it after a lost response.",
            "Read results with 'reports SESSION PIPE --after CURSOR' starting at 0; add '--wait 60' to wait for a new report during this turn.",
            "Report results and decisions to the operator."
        ].joined(separator: " ")
    }

    nonisolated func nudgePrompt(pipeName: String, task: PipeTask? = nil, member: PipeMember? = nil) -> String {
        if let task {
            switch task.status {
            case "running":
                return "Check AI Board pipe \(quote(pipeName)): task #\(task.id) (\(task.title)) is assigned to you. Run 'resume' and continue."
            case "queued":
                return "Check AI Board pipe \(quote(pipeName)): task #\(task.id) (\(task.title)) is ready in To Do. Run 'take' and work on it."
            default:
                return "Check AI Board pipe \(quote(pipeName)) for task #\(task.id) (\(task.title))."
            }
        }
        if let member, let taskId = member.currentTaskId {
            return "Check AI Board pipe \(quote(pipeName)): resume task #\(taskId) in your session \(quote(member.sessionName))."
        }
        return "Check AI Board pipe \(quote(pipeName)): run 'take --wait 60' (or 'resume' if assigned) and pick up the next task."
    }

    private nonisolated func shellCommand(_ args: [String]) -> String {
        let values = [python.path, cli?.path ?? "ai-board", "--db", db] + args
        return values.map(quote).joined(separator: " ")
    }

    private nonisolated func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
