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

struct DatabaseProbe: Equatable {
    let pipes: Int
    let tasks: Int
    let attention: Int
}

struct DiscoveredDatabase: Identifiable, Equatable {
    let path: String
    let label: String
    let source: String
    let exists: Bool
    let pipes: Int
    let tasks: Int
    let attention: Int

    var id: String { path }

    var displayPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    var summary: String {
        if !exists { return "Not initialized yet" }
        var parts = ["\(pipes) \(pipes == 1 ? "pipe" : "pipes")", "\(tasks) \(tasks == 1 ? "task" : "tasks")"]
        if attention > 0 { parts.append("\(attention) attention") }
        return parts.joined(separator: " · ")
    }
}

struct CLIInstallation: Equatable {
    let activeHome: String
    let installedPath: String?
    let installedVersion: String?
    let appVersion: String
    let toolbeltAvailable: Bool
    let bundledPath: String?

    var isCurrent: Bool {
        installedPath != nil && installedVersion == appVersion
    }

    var recommendedInstallHome: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return toolbeltAvailable ? "\(home)/.toolbelt/ai-board" : "\(home)/.ai-board"
    }

    var displayInstalledPath: String {
        guard let installedPath else { return "Bundled inside AI Board.app" }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return installedPath.hasPrefix(home + "/") ? "~" + installedPath.dropFirst(home.count) : installedPath
    }
}

enum BoardEnvironment {
    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "AIBoardReleaseVersion") as? String ?? "0.0.0"
    }

    static var toolbeltRoot: String {
        standardized("~/.toolbelt")
    }

    static var toolbeltHome: String {
        standardized("~/.toolbelt/ai-board")
    }

    static var publicHome: String {
        standardized("~/.ai-board")
    }

    static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    static func activeHome() -> String {
        let fm = FileManager.default
        if let override = ProcessInfo.processInfo.environment["AI_BOARD_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return standardized(override)
        }
        let toolbelt = toolbeltHome
        if fm.fileExists(atPath: toolbelt + "/.ai-board-install")
            || fm.fileExists(atPath: toolbelt + "/bin/ai-board") {
            return toolbelt
        }
        return publicHome
    }

    static func defaultDatabasePath() -> String {
        activeHome() + "/tasks.db"
    }

    static func explicitDatabaseOverride() -> String? {
        let args = CommandLine.arguments
        if let override = args.firstIndex(of: "--db").flatMap({ args.dropFirst($0 + 1).first }) {
            return standardized(override)
        }
        let env = ProcessInfo.processInfo.environment
        if let tasksDB = env["AI_BOARD_TASKS_DB"]?.trimmingCharacters(in: .whitespacesAndNewlines), !tasksDB.isEmpty {
            return standardized(tasksDB)
        }
        if let pipeDB = env["AI_BOARD_PIPE_DB"]?.trimmingCharacters(in: .whitespacesAndNewlines), !pipeDB.isEmpty {
            return standardized(pipeDB)
        }
        return nil
    }

    static func discoverCLI(bundledPath: String?) -> CLIInstallation {
        let fm = FileManager.default
        let home = activeHome()
        let candidates = [
            home + "/bin/ai-board",
            toolbeltHome + "/bin/ai-board",
            publicHome + "/bin/ai-board",
            standardized("~/.local/bin/ai-board"),
        ]
        var seen = Set<String>()
        var foundPath: String?
        var foundVersion: String?
        for candidate in candidates where seen.insert(candidate).inserted {
            if fm.isExecutableFile(atPath: candidate) {
                foundPath = candidate
                foundVersion = cliVersion(at: candidate)
                break
            }
        }
        var isDir: ObjCBool = false
        let toolbeltAvailable = fm.fileExists(atPath: toolbeltRoot, isDirectory: &isDir) && isDir.boolValue
        return CLIInstallation(activeHome: home, installedPath: foundPath, installedVersion: foundVersion,
                               appVersion: appVersion, toolbeltAvailable: toolbeltAvailable,
                               bundledPath: bundledPath)
    }

    static func cliVersion(at executable: String) -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--version"]
        process.standardOutput = output
        process.standardError = Pipe()
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.hasPrefix("ai-board ") ? String(text.dropFirst("ai-board ".count)) : text
        } catch {
            return nil
        }
    }

    static func discoverDatabases(projects: [Project], currentDB: String, savedCustom: [String]) -> [DiscoveredDatabase] {
        let fm = FileManager.default
        let home = activeHome()
        let defaultPath = defaultDatabasePath()
        let homeSource = home == toolbeltHome ? "Toolbelt" : (home == publicHome ? "Public" : "AI_BOARD_HOME")

        var results: [DiscoveredDatabase] = []
        var seen = Set<String>()

        func appendCandidate(path rawPath: String, label: String, source: String, allowMissing: Bool) {
            let path = standardized(rawPath)
            guard seen.insert(path).inserted else { return }
            let exists = fm.fileExists(atPath: path)
            if !exists {
                if allowMissing {
                    results.append(DiscoveredDatabase(path: path, label: label, source: source,
                                                      exists: false, pipes: 0, tasks: 0, attention: 0))
                }
                return
            }
            if let probe = BoardReader.probeDatabase(at: path) {
                results.append(DiscoveredDatabase(path: path, label: label, source: source,
                                                  exists: true, pipes: probe.pipes, tasks: probe.tasks,
                                                  attention: probe.attention))
            } else if allowMissing {
                results.append(DiscoveredDatabase(path: path, label: label, source: source,
                                                  exists: true, pipes: 0, tasks: 0, attention: 0))
            }
        }

        appendCandidate(path: defaultPath, label: URL(fileURLWithPath: defaultPath).lastPathComponent,
                        source: homeSource, allowMissing: true)
        appendCandidate(path: home + "/pipes.db", label: "pipes.db", source: homeSource, allowMissing: false)
        appendCandidate(path: toolbeltHome + "/tasks.db", label: "tasks.db", source: "Toolbelt", allowMissing: false)
        appendCandidate(path: toolbeltHome + "/pipes.db", label: "pipes.db", source: "Toolbelt", allowMissing: false)
        appendCandidate(path: publicHome + "/tasks.db", label: "tasks.db", source: "Public", allowMissing: false)
        appendCandidate(path: publicHome + "/pipes.db", label: "pipes.db", source: "Public", allowMissing: false)
        appendCandidate(path: "~/.local/state/ai-board/tasks.db", label: "tasks.db", source: "Legacy XDG", allowMissing: false)
        appendCandidate(path: "~/.local/state/ai-board/pipes.db", label: "pipes.db", source: "Legacy XDG", allowMissing: false)

        for project in projects where project.available {
            guard let projectPath = project.path else { continue }
            for relative in [".ai-board/tasks.db", ".ai-board/pipes.db", "tasks.db"] {
                appendCandidate(path: projectPath + "/" + relative,
                                label: "\(project.name)/\(relative)",
                                source: "Project", allowMissing: false)
            }
        }

        for custom in savedCustom {
            let url = URL(fileURLWithPath: standardized(custom))
            appendCandidate(path: custom, label: url.lastPathComponent, source: "Custom", allowMissing: false)
        }

        let currentURL = URL(fileURLWithPath: standardized(currentDB))
        appendCandidate(path: currentDB, label: currentURL.lastPathComponent, source: "Active", allowMissing: true)
        return results
    }
}

struct ProjectActivity: Equatable {
    let pipes: Int
    let waitingReview: Int
    let blocked: Int
    let running: Int
    let queued: Int
    let drafts: Int

    var attentionCount: Int { waitingReview + blocked }
    var activeCount: Int { running + queued }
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

struct MemberTask: Identifiable, Equatable {
    let id: Int
    let title: String
    let status: String

    var statusLabel: String {
        switch status {
        case "running": return "In Progress"
        case "waiting_review": return "Waiting for Review"
        default: return status.capitalized
        }
    }
}

struct PipeOrchestrator: Identifiable, Equatable {
    let id: String
    let vendor: String
    let sessionName: String
    let sessionId: String
    let scopePipeId: String?
    let author: String
    let authoredTasks: Int

    var isProjectScoped: Bool { scopePipeId == nil }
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
    let tasks: [MemberTask]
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
    let project: String?
    let pipe: String?
    let filter: TaskFilter
    let search: String
    let taskLimit: Int
    let expandedTask: Int?
    let reportLimit: Int

    init(project: String?, pipe: String?, filter: TaskFilter, search: String = "",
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
    let orchestrators: [PipeOrchestrator]
    let members: [PipeMember]
    let expanded: TaskContent?
}

struct ProjectSnapshot: Equatable {
    let pipes: [ProjectPipe]
    let detail: PipeDetail?
    let projectOrchestrators: [PipeOrchestrator]
    let activity: [String: ProjectActivity]
    let attention: [AttentionItem]

    static let empty = ProjectSnapshot(pipes: [], detail: nil, projectOrchestrators: [], activity: [:], attention: [])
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
    private var db: String
    private var database: BoardReader?

    init(initialDatabase: String? = nil) {
        let resolved = initialDatabase.map(BoardEnvironment.standardized)
            ?? BoardEnvironment.explicitDatabaseOverride()
            ?? BoardEnvironment.defaultDatabasePath()
        db = resolved
    }

    func currentDatabasePath() -> String { db }

    func selectDatabase(_ path: String) {
        let normalized = BoardEnvironment.standardized(path)
        guard normalized != db else { return }
        db = normalized
        database = nil
    }

    func discoverCLI() -> CLIInstallation {
        BoardEnvironment.discoverCLI(bundledPath: cli?.path)
    }

    func discoverDatabases(projects: [Project], savedCustom: [String]) -> [DiscoveredDatabase] {
        BoardEnvironment.discoverDatabases(projects: projects, currentDB: db, savedCustom: savedCustom)
    }

    func installCLI(toToolbelt: Bool) throws -> String {
        guard let cli else { throw BoardError(message: "The bundled AI Board command is missing.") }
        let process = Process()
        let output = Pipe()
        process.executableURL = python
        process.arguments = [cli.path, "install-cli"] + (toToolbelt ? ["--toolbelt"] : ["--dir", BoardEnvironment.publicHome])
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw BoardError(message: message.isEmpty ? "Could not install the AI Board CLI." : message)
        }
        return message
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

    nonisolated func workerPrompt(_ worker: String, project: Project, databasePath: String,
                                  preferredCLI: String? = nil, vendor: String? = nil,
                                  name: String? = nil, sessionID: String = "") -> String {
        var args = ["agent", "bind", "--worker", worker, "--vendor", vendor ?? "VENDOR", "--session-name", name ?? "NAME"]
        if !sessionID.isEmpty { args += ["--session-id", sessionID] }
        let command = shellCommand(args, databasePath: databasePath, preferredCLI: preferredCLI)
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

    nonisolated func coordinatorPrompt(_ project: String, databasePath: String,
                                       preferredCLI: String? = nil, vendor: String? = nil,
                                       name: String? = nil, sessionID: String = "") -> String {
        var args = ["agent", "bind", "--project", project, "--vendor", vendor ?? "VENDOR", "--session-name", name ?? "NAME"]
        if !sessionID.isEmpty { args += ["--session-id", sessionID] }
        let command = shellCommand(args, databasePath: databasePath, preferredCLI: preferredCLI)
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

    private nonisolated func shellCommand(_ args: [String], databasePath: String, preferredCLI: String?) -> String {
        let prefix: [String]
        if let preferredCLI {
            prefix = [preferredCLI, "--db", databasePath]
        } else {
            prefix = [python.path, cli?.path ?? "ai-board", "--db", databasePath]
        }
        return (prefix + args).map(quote).joined(separator: " ")
    }

    private nonisolated func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
