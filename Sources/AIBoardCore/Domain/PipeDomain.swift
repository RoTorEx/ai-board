import Foundation

// MARK: - Domain Validation & Errors

public struct BoardError: LocalizedError, Equatable, Sendable {
    public let message: String
    public let isRunningTaskConflict: Bool

    public init(message: String, isRunningTaskConflict: Bool = false) {
        self.message = message
        self.isRunningTaskConflict = isRunningTaskConflict
    }

    public var errorDescription: String? { message }
}

public enum DomainValidation {
    public static func cleanLine(_ value: String, field: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BoardError(message: "\(field) must contain printable, non-empty text on one line")
        }
        for scalar in value.unicodeScalars {
            let code = scalar.value
            if code < 32 || (code >= 127 && code < 160) {
                throw BoardError(message: "\(field) must contain printable, non-empty text on one line")
            }
        }
        return trimmed
    }

    public static func validateBody(_ value: String, allowEmpty: Bool = false) throws -> String {
        if value.unicodeScalars.contains(where: { $0.value == 0 })
            || (!allowEmpty && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            throw BoardError(message: "provide non-empty task or report text")
        }
        return value
    }

    public static func validatePage(after: Int, limit: Int) throws {
        guard after >= 0, (1...100).contains(limit) else {
            throw BoardError(message: "use a non-negative cursor and a limit of 1 to 100")
        }
    }

    public static func validateWait(_ wait: Double) throws {
        guard wait >= 0 && wait <= 300 else {
            throw BoardError(message: "wait must be between 0 and 300 seconds")
        }
    }

    public static func clipText(_ value: String?, maxChars: Int) -> String {
        guard let value, maxChars > 0 else { return "" }
        let cleaned = value
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard cleaned.count > maxChars else { return cleaned }
        if maxChars <= 3 { return String(cleaned.prefix(maxChars)) }
        let prefix = String(cleaned.prefix(maxChars - 3)).trimmingCharacters(in: .whitespaces)
        return prefix + "..."
    }

    public static func isUUID(_ value: String) -> Bool {
        UUIDv7.isUUID(value)
    }
}

// MARK: - Value Objects

/// Identifies a specific task attempt: `<task_uuid>.<attempt>` (also parses `<seq>.<attempt>` for CLI ergonomics).
public struct TaskReceipt: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let taskRef: String
    public let attempt: Int

    public init(taskRef: String, attempt: Int) {
        self.taskRef = taskRef
        self.attempt = attempt
    }

    public var description: String { "\(taskRef).\(attempt)" }

    public static func parse(_ value: String) throws -> TaskReceipt {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dotIdx = trimmed.lastIndex(of: ".") else {
            throw BoardError(message: "use a TASK_ID.ATTEMPT receipt")
        }
        let ref = String(trimmed[..<dotIdx]).trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let aStr = String(trimmed[trimmed.index(after: dotIdx)...])
        guard !ref.isEmpty, !aStr.hasPrefix("0"), let attempt = Int(aStr), attempt > 0 else {
            throw BoardError(message: "use a TASK_ID.ATTEMPT receipt")
        }
        if UUIDv7.isUUID(ref) || (Int(ref).map({ $0 > 0 }) ?? false) {
            return TaskReceipt(taskRef: ref.lowercased(), attempt: attempt)
        }
        if let key = TaskPrefix.parseKey(ref) {
            return TaskReceipt(taskRef: "\(key.prefix)-\(key.seq)", attempt: attempt)
        }
        throw BoardError(message: "use a TASK_ID.ATTEMPT receipt")
    }
}

public struct SessionIdentity: Equatable, Hashable, Sendable {
    public let vendor: String
    public let sessionName: String
    public let sessionID: String

    public init(vendor: String, sessionName: String, sessionID: String) {
        self.vendor = vendor
        self.sessionName = sessionName
        self.sessionID = sessionID
    }

    public var label: String {
        "\(vendor) (\(sessionName)) | \(sessionID)"
    }
}

public enum ReportKind: String, CaseIterable, Codable, Sendable {
    case progress
    case blocked
    case done
}

public enum TaskStatus: String, CaseIterable, Codable, Sendable {
    case draft
    case toDo = "to-do"
    case inProgress = "in-progress"
    case waiting = "waiting-for-review"
    case review
    case done
    case blocked

    public var label: String {
        switch self {
        case .toDo: return "To Do"
        case .inProgress: return "In Progress"
        case .waiting: return "Waiting for Review"
        default: return rawValue.capitalized
        }
    }

    public var databaseValue: String {
        switch self {
        case .toDo: return "queued"
        case .inProgress: return "running"
        case .waiting: return "waiting_review"
        default: return rawValue
        }
    }
}

// MARK: - Projects & Environment Entities

public enum TaskPrefix {
    public static func suggested(for name: String) -> String {
        let letters = name.split { !$0.isLetter }.flatMap { word -> [Character] in
            let chars = Array(word)
            return chars.indices.compactMap { i in
                if i == 0 { return chars[i] }
                // Split camel case and acronym boundaries, e.g. CloudSync and AIBoard.
                guard chars[i].isUppercase,
                      chars[i - 1].isLowercase || (i + 1 < chars.count && chars[i + 1].isLowercase)
                else { return nil }
                return chars[i]
            }
        }
        return letters.isEmpty ? "T" : String(letters).uppercased().precomposedStringWithCanonicalMapping
    }

    public static func normalized(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().precomposedStringWithCanonicalMapping
        guard value.first?.isLetter == true, value.allSatisfy({ $0.isLetter || $0.isNumber }) else {
            throw BoardError(message: "Start the prefix with a letter and use only letters and numbers.")
        }
        return value
    }

    static func parseKey(_ text: String) -> (prefix: String, seq: Int)? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let prefix = try? normalized(String(parts[0])),
              let seq = Int(parts[1]), seq > 0, String(seq) == parts[1] else { return nil }
        return (prefix, seq)
    }
}

public struct Project: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let key: String
    public let name: String
    public let scope: String
    public let taskPrefix: String

    public var json: [String: String] {
        // Preserve the original output field for existing CLI consumers.
        ["id": id, "key": key, "hop_key": key, "name": name, "scope": scope, "task_prefix": taskPrefix]
    }
}

public struct DatabaseProbe: Equatable, Sendable {
    public let streams: Int
    public let tasks: Int
    public let attention: Int

    public init(streams: Int, tasks: Int, attention: Int) {
        self.streams = streams
        self.tasks = tasks
        self.attention = attention
    }

    public var pipes: Int { streams }
}

public struct DiscoveredDatabase: Identifiable, Equatable, Sendable {
    public let path: String
    public let label: String
    public let source: String
    public let exists: Bool
    public let pipes: Int
    public let tasks: Int
    public let attention: Int

    public init(path: String, label: String, source: String, exists: Bool, pipes: Int, tasks: Int, attention: Int) {
        self.path = path
        self.label = label
        self.source = source
        self.exists = exists
        self.pipes = pipes
        self.tasks = tasks
        self.attention = attention
    }

    public var id: String { path }

    public var displayPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    public var summary: String {
        if !exists { return "Not initialized yet" }
        var parts = ["\(pipes) \(pipes == 1 ? "stream" : "streams")", "\(tasks) \(tasks == 1 ? "task" : "tasks")"]
        if attention > 0 { parts.append("\(attention) attention") }
        return parts.joined(separator: " · ")
    }
}

public struct CLIInstallation: Equatable, Sendable {
    public let bundledPath: String?
    public let linkPath: String
    public let linkTarget: String?
    public let appVersion: String

    public init(bundledPath: String?, linkPath: String, linkTarget: String?, appVersion: String) {
        self.bundledPath = bundledPath
        self.linkPath = linkPath
        self.linkTarget = linkTarget
        self.appVersion = appVersion
    }

    public var isLinked: Bool {
        guard let bundledPath, let linkTarget else { return false }
        return URL(fileURLWithPath: linkTarget).standardizedFileURL.path
            == URL(fileURLWithPath: bundledPath).standardizedFileURL.path
    }

    public var displayLinkPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return linkPath.hasPrefix(home + "/") ? "~" + linkPath.dropFirst(home.count) : linkPath
    }
}

// MARK: - Stream, Task & Roster Entities

public struct ProjectActivity: Equatable, Sendable {
    public let projectId: String?
    public let pipes: Int
    public let waitingReview: Int
    public let blocked: Int
    public let running: Int
    public let queued: Int
    public let drafts: Int
    public let unassigned: Int
    public let done: Int

    public init(
        projectId: String? = nil, pipes: Int, waitingReview: Int, blocked: Int, running: Int, queued: Int, drafts: Int,
        unassigned: Int = 0, done: Int = 0
    ) {
        self.projectId = projectId
        self.pipes = pipes
        self.waitingReview = waitingReview
        self.blocked = blocked
        self.running = running
        self.queued = queued
        self.drafts = drafts
        self.unassigned = unassigned
        self.done = done
    }

    public var attentionCount: Int { waitingReview + blocked }
    public var activeCount: Int { running + queued }
    public var totalTasks: Int { waitingReview + blocked + running + queued + drafts + done }
    public var hasActivity: Bool { pipes > 0 || totalTasks > 0 || unassigned > 0 }
}

public struct AttentionItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let seq: Int
    public let taskKey: String
    public let project: String
    public let projectId: String
    public let pipeId: String?
    public let pipeName: String
    public let title: String
    public let status: String

    public init(id: String, seq: Int, taskKey: String? = nil, project: String, projectId: String, pipeId: String?, pipeName: String, title: String, status: String) {
        self.id = id
        self.seq = seq
        self.taskKey = taskKey ?? "#\(seq)"
        self.project = project
        self.projectId = projectId
        self.pipeId = pipeId
        self.pipeName = pipeName
        self.title = title
        self.status = status
    }
}

public enum PipeAttentionKind: Equatable, Sendable {
    case blocked
    case review
    case nudge
}

public struct ProjectPipe: Identifiable, Equatable, Sendable {
    /// Stream UUIDv7 primary key.
    public let id: String
    public let name: String
    public let project: String
    public let projectId: String
    public let drafts: Int
    public let queued: Int
    public let running: Int
    public let waitingReview: Int
    public let review: Int
    public let blocked: Int
    public let done: Int
    public let attachedAt: String?
    public let waiting: Bool
    public let activeAgents: Int
    public let waitingAgents: Int

    public init(
        id: String, name: String, project: String = "", projectId: String = "",
        drafts: Int, queued: Int, running: Int,
        waitingReview: Int, review: Int, blocked: Int, done: Int, attachedAt: String?,
        waiting: Bool, activeAgents: Int, waitingAgents: Int
    ) {
        self.id = id
        self.name = name
        self.project = project
        self.projectId = projectId
        self.drafts = drafts
        self.queued = queued
        self.running = running
        self.waitingReview = waitingReview
        self.review = review
        self.blocked = blocked
        self.done = done
        self.attachedAt = attachedAt
        self.waiting = waiting
        self.activeAgents = activeAgents
        self.waitingAgents = waitingAgents
    }

    public var reviewCount: Int { waitingReview + review }
    public var activeCount: Int { running + blocked }

    public var attentionKind: PipeAttentionKind? {
        if blocked > 0 { return .blocked }
        if waitingReview > 0 { return .review }
        if queued > 0 && running == 0 && !waiting { return .nudge }
        return nil
    }

    public var hasAttention: Bool { attentionKind != nil }

    public var status: String {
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

    public var sidebarSummary: String {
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

public struct PipeTask: Identifiable, Equatable, Sendable {
    /// Immutable UUIDv7 primary key.
    public let id: String
    /// Per-project human-readable sequential index (`#1`, `#2`, `#3` ...).
    public let seq: Int
    public let taskKey: String
    public let title: String
    public let status: String
    public let attempt: Int
    public let createdAt: Date?
    public let createdBy: String?
    public let agentId: String?
    public let agent: String?
    public let reportCount: Int
    public let pipeId: String?
    public let pipeName: String?
    public let project: String?
    public let projectId: String?

    public init(
        id: String, seq: Int, taskKey: String? = nil, title: String, status: String, attempt: Int, createdAt: Date?,
        createdBy: String?, agentId: String?, agent: String?, reportCount: Int,
        pipeId: String? = nil, pipeName: String? = nil, project: String? = nil, projectId: String? = nil
    ) {
        self.id = id
        self.seq = seq
        self.taskKey = taskKey ?? "#\(seq)"
        self.title = title
        self.status = status
        self.attempt = attempt
        self.createdAt = createdAt
        self.createdBy = createdBy
        self.agentId = agentId
        self.agent = agent
        self.reportCount = reportCount
        self.pipeId = pipeId
        self.pipeName = pipeName
        self.project = project
        self.projectId = projectId
    }

    public var statusLabel: String {
        switch status {
        case "queued": return "To Do"
        case "running": return "In Progress"
        case "waiting_review": return "Waiting for Review"
        default: return status.capitalized
        }
    }

    public var detailLine: String {
        attempt > 1 ? "\(taskKey) · Attempt \(attempt)" : taskKey
    }

    public var agentLabel: String {
        if let agent { return agent }
        if status == "running" { return "Active worker" }
        return attempt > 0 && status != "queued" && status != "draft" ? "Session unavailable" : "Unassigned"
    }

    public var isEditable: Bool { status == "draft" || status == "queued" }
    public var canRequestChanges: Bool {
        status == "waiting_review" || status == "review" || status == "blocked" || status == "done"
    }
}

public struct MemberTask: Identifiable, Equatable, Sendable {
    public let id: String
    public let seq: Int
    public let taskKey: String
    public let title: String
    public let status: String

    public init(id: String, seq: Int, taskKey: String? = nil, title: String, status: String) {
        self.id = id
        self.seq = seq
        self.taskKey = taskKey ?? "#\(seq)"
        self.title = title
        self.status = status
    }

    public var statusLabel: String {
        switch status {
        case "running": return "In Progress"
        case "waiting_review": return "Waiting for Review"
        default: return status.capitalized
        }
    }
}

public struct PipeOrchestrator: Identifiable, Equatable, Sendable {
    public let id: String
    public let vendor: String
    public let sessionName: String
    public let sessionId: String
    public let scopePipeId: String?
    public let scopePipeName: String?
    public let author: String
    public let authoredTasks: Int

    public init(
        id: String, vendor: String, sessionName: String, sessionId: String,
        scopePipeId: String?, scopePipeName: String? = nil, author: String, authoredTasks: Int
    ) {
        self.id = id
        self.vendor = vendor
        self.sessionName = sessionName
        self.sessionId = sessionId
        self.scopePipeId = scopePipeId
        self.scopePipeName = scopePipeName
        self.author = author
        self.authoredTasks = authoredTasks
    }

    public var isProjectScoped: Bool { scopePipeId == nil }
}

public struct PipeMember: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let vendor: String
    public let sessionName: String
    public let sessionId: String
    public let pipeId: String?
    public let pipeName: String?
    public let busy: Bool
    public let waiting: Bool
    public let currentTaskId: String?
    public let currentTaskSeq: Int?
    public let currentTaskTitle: String?
    public let tasks: [MemberTask]
    public let liveState: WorkerLiveState
    public let activeTool: String?
    public let lastActivityAt: Date?
    public let thoughts: [WorkerThought]

    public init(
        id: String, label: String, vendor: String, sessionName: String, sessionId: String,
        pipeId: String? = nil, pipeName: String? = nil,
        busy: Bool, waiting: Bool, currentTaskId: String?, currentTaskSeq: Int? = nil, currentTaskTitle: String?,
        tasks: [MemberTask], liveState: WorkerLiveState = .unknown, activeTool: String? = nil,
        lastActivityAt: Date? = nil, thoughts: [WorkerThought] = []
    ) {
        self.id = id
        self.label = label
        self.vendor = vendor
        self.sessionName = sessionName
        self.sessionId = sessionId
        self.pipeId = pipeId
        self.pipeName = pipeName
        self.busy = busy
        self.waiting = waiting
        self.currentTaskId = currentTaskId
        self.currentTaskSeq = currentTaskSeq
        self.currentTaskTitle = currentTaskTitle
        self.tasks = tasks
        self.liveState = liveState
        self.activeTool = activeTool
        self.lastActivityAt = lastActivityAt
        self.thoughts = thoughts
    }

    public var liveBadgeText: String {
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

    public var isLiveActive: Bool {
        liveState == .runningTool || liveState == .thinking || (liveState == .unknown && busy)
    }
}

public struct PipeReport: Identifiable, Equatable, Sendable {
    public let id: String
    public let cursor: Int
    public let taskId: String
    public let taskSeq: Int
    public let title: String
    public let body: String
    public let kind: String
    public let attempt: Int
    public let at: Date
    public let atRaw: String

    public init(
        id: String, cursor: Int = 0, taskId: String, taskSeq: Int = 0, title: String = "",
        body: String, kind: String, attempt: Int, at: Date, atRaw: String = ""
    ) {
        self.id = id
        self.cursor = cursor
        self.taskId = taskId
        self.taskSeq = taskSeq
        self.title = title
        self.body = body
        self.kind = kind
        self.attempt = attempt
        self.at = at
        self.atRaw = atRaw
    }

    public var statusLine: String {
        let label = "#\(taskSeq) · \(kind.capitalized)"
        let timestamp = at.formatted(date: .omitted, time: .shortened)
        return attempt > 1 ? "\(label) · Attempt \(attempt) · \(timestamp)" : "\(label) · \(timestamp)"
    }
}

public enum TaskFilter: String, Hashable, CaseIterable, Sendable {
    case all
    case unassigned
    case needsReview
    case ready
    case inProgress
    case drafts
    case done

    public var sqlClause: String? {
        switch self {
        case .all: return nil
        case .unassigned: return "t.stream_id IS NULL"
        case .needsReview: return "t.status IN ('waiting_review','review')"
        case .ready: return "t.status='queued'"
        case .inProgress: return "t.status IN ('running','blocked')"
        case .drafts: return "t.status='draft'"
        case .done: return "t.status='done'"
        }
    }

    public var emptyLabel: String {
        switch self {
        case .all: return "No tasks yet"
        case .unassigned: return "No unassigned tasks in Project Inbox"
        case .needsReview: return "Nothing waiting for review"
        case .ready: return "No tasks in To Do"
        case .inProgress: return "No active or blocked tasks"
        case .drafts: return "No drafts"
        case .done: return "No completed tasks"
        }
    }
}

public struct BoardSelection: Equatable, Sendable {
    public let project: String?
    public let pipe: String?
    public let filter: TaskFilter
    public let search: String
    public let taskLimit: Int
    public let expandedTask: String?
    public let reportLimit: Int

    public init(
        project: String?, pipe: String?, filter: TaskFilter, search: String = "",
        taskLimit: Int, expandedTask: String?, reportLimit: Int
    ) {
        self.project = project
        self.pipe = pipe
        self.filter = filter
        self.search = search
        self.taskLimit = taskLimit
        self.expandedTask = expandedTask
        self.reportLimit = reportLimit
    }
}

public struct TaskContent: Equatable, Sendable {
    public let id: String
    public let body: String
    public let reports: [PipeReport]
    public let hasEarlierReports: Bool

    public init(id: String, body: String, reports: [PipeReport], hasEarlierReports: Bool) {
        self.id = id
        self.body = body
        self.reports = reports
        self.hasEarlierReports = hasEarlierReports
    }
}

public struct PipeDetail: Equatable, Sendable {
    public let id: String
    public let filter: TaskFilter
    public let search: String
    public let tasks: [PipeTask]
    public let hasMoreTasks: Bool
    public let orchestrators: [PipeOrchestrator]
    public let members: [PipeMember]
    public let expanded: TaskContent?

    public init(
        id: String, filter: TaskFilter, search: String, tasks: [PipeTask],
        hasMoreTasks: Bool, orchestrators: [PipeOrchestrator], members: [PipeMember], expanded: TaskContent?
    ) {
        self.id = id
        self.filter = filter
        self.search = search
        self.tasks = tasks
        self.hasMoreTasks = hasMoreTasks
        self.orchestrators = orchestrators
        self.members = members
        self.expanded = expanded
    }
}

public struct ProjectTaskDetail: Equatable, Sendable {
    public let project: String
    public let projectId: String?
    public let filter: TaskFilter
    public let search: String
    public let tasks: [PipeTask]
    public let hasMoreTasks: Bool
    public let unassignedCount: Int
    public let reviewCount: Int
    public let queuedCount: Int
    public let activeCount: Int
    public let draftsCount: Int
    public let doneCount: Int
    public let totalCount: Int
    public let expanded: TaskContent?

    public init(
        project: String, projectId: String? = nil, filter: TaskFilter, search: String, tasks: [PipeTask], hasMoreTasks: Bool,
        unassignedCount: Int, reviewCount: Int, queuedCount: Int, activeCount: Int,
        draftsCount: Int, doneCount: Int, totalCount: Int, expanded: TaskContent?
    ) {
        self.project = project
        self.projectId = projectId
        self.filter = filter
        self.search = search
        self.tasks = tasks
        self.hasMoreTasks = hasMoreTasks
        self.unassignedCount = unassignedCount
        self.reviewCount = reviewCount
        self.queuedCount = queuedCount
        self.activeCount = activeCount
        self.draftsCount = draftsCount
        self.doneCount = doneCount
        self.totalCount = totalCount
        self.expanded = expanded
    }
}

public struct ProjectSnapshot: Equatable, Sendable {
    public let projects: [Project]
    public let projectId: String?
    public let pipes: [ProjectPipe]
    public let detail: PipeDetail?
    public let projectTasks: ProjectTaskDetail?
    public let projectOrchestrators: [PipeOrchestrator]
    public let projectMembers: [PipeMember]
    public let activity: [String: ProjectActivity]
    public let attention: [AttentionItem]

    public init(
        projects: [Project] = [], projectId: String? = nil, pipes: [ProjectPipe], detail: PipeDetail?, projectTasks: ProjectTaskDetail? = nil,
        projectOrchestrators: [PipeOrchestrator], projectMembers: [PipeMember] = [],
        activity: [String: ProjectActivity], attention: [AttentionItem]
    ) {
        self.projects = projects
        self.projectId = projectId
        self.pipes = pipes
        self.detail = detail
        self.projectTasks = projectTasks
        self.projectOrchestrators = projectOrchestrators
        self.projectMembers = projectMembers
        self.activity = activity
        self.attention = attention
    }

    public static let empty = ProjectSnapshot(projectId: nil, pipes: [], detail: nil, projectTasks: nil, projectOrchestrators: [], projectMembers: [], activity: [:], attention: [])
}

public struct ClaimedTaskRecord: Equatable, Sendable {
    public let id: String
    public let seq: Int
    public let taskKey: String
    public let streamID: String
    public let title: String
    public let body: String
    public let status: String
    public let attempt: Int
    public let queuedAt: String
    public let claimedAt: String?
    public let memberID: String?

    public init(
        id: String, seq: Int, taskKey: String? = nil, streamID: String, title: String, body: String, status: String,
        attempt: Int, queuedAt: String, claimedAt: String?, memberID: String?
    ) {
        self.id = id
        self.seq = seq
        self.taskKey = taskKey ?? "#\(seq)"
        self.streamID = streamID
        self.title = title
        self.body = body
        self.status = status
        self.attempt = attempt
        self.queuedAt = queuedAt
        self.claimedAt = claimedAt
        self.memberID = memberID
    }

    public var receipt: String { "\(id).\(attempt)" }
}

public struct AgentBindingScope: Codable, Equatable, Sendable {
    public var database: [Int]
    public var projectID: String
    public var project: String
    public var role: String?
    public var streamID: String?
    public var memberID: String?
    public var checkout: String?
    public var checkoutID: [Int]?
    public var gitRoot: String?
    public var author: String?
    public var vendor: String?
    public var sessionName: String?
    public var sessionID: String?
    public var attachedAt: String?
    public var detachedAt: String?

    enum CodingKeys: String, CodingKey {
        case database, project, role, checkout, author, vendor
        case projectID = "project_id"
        case streamID = "stream_id"
        case memberID = "member_id"
        case checkoutID = "checkout_id"
        case gitRoot = "git_root"
        case sessionName = "session_name"
        case sessionID = "session_id"
        case attachedAt = "attached_at"
        case detachedAt = "detached_at"
    }

    public init(
        database: [Int], projectID: String, project: String, role: String? = nil, streamID: String? = nil,
        memberID: String? = nil, checkout: String? = nil, checkoutID: [Int]? = nil,
        gitRoot: String? = nil, author: String? = nil, vendor: String? = nil,
        sessionName: String? = nil, sessionID: String? = nil, attachedAt: String? = nil,
        detachedAt: String? = nil
    ) {
        self.database = database
        self.projectID = projectID
        self.project = project
        self.role = role
        self.streamID = streamID
        self.memberID = memberID
        self.checkout = checkout
        self.checkoutID = checkoutID
        self.gitRoot = gitRoot
        self.author = author
        self.vendor = vendor
        self.sessionName = sessionName
        self.sessionID = sessionID
        self.attachedAt = attachedAt
        self.detachedAt = detachedAt
    }

    public var isWorker: Bool { memberID != nil }
}
