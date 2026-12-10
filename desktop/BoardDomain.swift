import Foundation

// MARK: - Projects & Environment Domain Entities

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

// MARK: - Pipe & Task Domain Entities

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

// MARK: - Orchestrators, Workers & Live Telemetry Entities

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

enum WorkerLiveState: String, Equatable {
    case runningTool = "running_tool"
    case thinking
    case idle
    case unknown

    init(raw: String?) {
        guard let raw, let parsed = WorkerLiveState(rawValue: raw) else {
            self = .unknown
            return
        }
        self = parsed
    }
}

struct WorkerThought: Identifiable, Equatable {
    let id: Int
    let taskId: Int?
    let kind: String
    let summary: String
    let createdAt: Date?

    var kindLabel: String {
        switch kind {
        case "thinking": return "Thinking"
        case "tool_start": return "Tool"
        case "tool_done": return "Done"
        case "assistant_note": return "Note"
        default: return kind.capitalized
        }
    }

    var iconName: String {
        switch kind {
        case "thinking": return "brain"
        case "tool_start": return "terminal"
        case "tool_done": return "checkmark.circle"
        case "assistant_note": return "text.bubble"
        default: return "circle.fill"
        }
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
    let tasks: [MemberTask]
    let liveState: WorkerLiveState
    let activeTool: String?
    let lastActivityAt: Date?
    let thoughts: [WorkerThought]

    init(id: String, label: String, vendor: String, sessionName: String, sessionId: String,
         busy: Bool, waiting: Bool, currentTaskId: Int?, currentTaskTitle: String?,
         tasks: [MemberTask], liveState: WorkerLiveState = .unknown, activeTool: String? = nil,
         lastActivityAt: Date? = nil, thoughts: [WorkerThought] = []) {
        self.id = id
        self.label = label
        self.vendor = vendor
        self.sessionName = sessionName
        self.sessionId = sessionId
        self.busy = busy
        self.waiting = waiting
        self.currentTaskId = currentTaskId
        self.currentTaskTitle = currentTaskTitle
        self.tasks = tasks
        self.liveState = liveState
        self.activeTool = activeTool
        self.lastActivityAt = lastActivityAt
        self.thoughts = thoughts
    }

    var liveBadgeText: String {
        switch liveState {
        case .runningTool:
            if let activeTool, !activeTool.isEmpty {
                let clipped = activeTool.count > 42 ? String(activeTool.prefix(39)) + "…" : activeTool
                return "Running: \(clipped)"
            }
            return "Running tool"
        case .thinking:
            return "Thinking"
        case .idle:
            return waiting ? "Waiting" : (busy ? "Idle (task open)" : "Idle")
        case .unknown:
            return busy ? "Working" : (waiting ? "Waiting" : "Idle")
        }
    }

    var isLiveActive: Bool {
        liveState == .runningTool || liveState == .thinking || (liveState == .unknown && busy)
    }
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

// MARK: - Selection, Queries & Snapshots

enum TaskStatus: String, CaseIterable {
    case draft, toDo = "to-do", inProgress = "in-progress", waiting = "waiting-for-review", review, done, blocked

    var label: String {
        switch self {
        case .toDo: return "To Do"
        case .inProgress: return "In Progress"
        case .waiting: return "Waiting for Review"
        default: return rawValue.capitalized
        }
    }

    var databaseValue: String {
        switch self {
        case .toDo: return "queued"
        case .inProgress: return "running"
        case .waiting: return "waiting_review"
        default: return rawValue
        }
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
