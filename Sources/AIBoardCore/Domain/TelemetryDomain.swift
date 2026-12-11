import Foundation

public enum TelemetryLimits {
    public static let maxThoughtSummaryChars = 400
    public static let maxActiveToolChars = 120
    public static let maxThoughtsPerMember = 100
    public static let journalTailBytes = 64 * 1024
}

public enum WorkerLiveState: String, Codable, Equatable, Sendable {
    case runningTool = "running_tool"
    case thinking
    case idle
    case unknown

    public init(raw: String?) {
        guard let raw, let parsed = WorkerLiveState(rawValue: raw) else {
            self = .unknown
            return
        }
        self = parsed
    }
}

public enum PulseEventKind: String, CaseIterable, Codable, Sendable {
    case preTool = "pre_tool"
    case postTool = "post_tool"
    case stop
}

public enum WorkerVerdict: String, Codable, Equatable, Sendable {
    case busy = "BUSY"
    case idle = "IDLE"
    case unknown = "UNKNOWN"
}

public struct WorkerThought: Identifiable, Equatable, Sendable {
    public let id: Int
    public let taskId: String?
    public let kind: String
    public let summary: String
    public let createdAt: Date?
    public let createdAtRaw: String

    public init(id: Int, taskId: String?, kind: String, summary: String, createdAt: Date?, createdAtRaw: String = "") {
        self.id = id
        self.taskId = taskId
        self.kind = kind
        self.summary = summary
        self.createdAt = createdAt
        self.createdAtRaw = createdAtRaw
    }

    public var kindLabel: String {
        switch kind {
        case "thinking": return "Thinking"
        case "tool_start": return "Tool"
        case "tool_done": return "Done"
        case "assistant_note": return "Note"
        default: return kind.capitalized
        }
    }

    public var iconName: String {
        switch kind {
        case "thinking": return "brain"
        case "tool_start": return "terminal"
        case "tool_done": return "checkmark.circle"
        case "assistant_note": return "text.bubble"
        default: return "circle.fill"
        }
    }

    public func toJSONObject() -> [String: Any] {
        [
            "id": id,
            "task_id": taskId ?? NSNull(),
            "kind": kind,
            "summary": summary,
            "created_at": createdAtRaw
        ]
    }
}

public struct WorkerSummary: Equatable, Sendable {
    public let memberID: String
    public let vendor: String
    public let sessionName: String
    public let sessionID: String
    public let taskID: String?
    public let taskSeq: Int?
    public let liveState: WorkerLiveState
    public let activeTool: String?
    public let lastActivityAt: String?
    public let verdict: WorkerVerdict

    public init(
        memberID: String, vendor: String, sessionName: String, sessionID: String,
        taskID: String?, taskSeq: Int? = nil, liveState: WorkerLiveState, activeTool: String?,
        lastActivityAt: String?, verdict: WorkerVerdict
    ) {
        self.memberID = memberID
        self.vendor = vendor
        self.sessionName = sessionName
        self.sessionID = sessionID
        self.taskID = taskID
        self.taskSeq = taskSeq
        self.liveState = liveState
        self.activeTool = activeTool
        self.lastActivityAt = lastActivityAt
        self.verdict = verdict
    }

    public func toJSONObject() -> [String: Any] {
        [
            "member_id": memberID,
            "vendor": vendor,
            "session_name": sessionName,
            "session_id": sessionID,
            "task_id": taskID ?? NSNull(),
            "task_seq": taskSeq ?? NSNull(),
            "live_state": liveState.rawValue,
            "active_tool": activeTool ?? NSNull(),
            "last_activity_at": lastActivityAt ?? NSNull(),
            "verdict": verdict.rawValue
        ]
    }
}

public struct WorkerTelemetrySnapshot: Equatable, Sendable {
    public let memberID: String
    public let streamID: String
    public let sessionID: String
    public let vendor: String
    public let sessionName: String
    public let taskID: String?
    public let taskSeq: Int?
    public let verdict: WorkerVerdict
    public let liveState: WorkerLiveState
    public let activeTool: String?
    public let lastActivityAt: String?
    public let secondsSinceUpdate: Int?
    public let latestCursor: Int
    public let thoughts: [WorkerThought]

    public init(
        memberID: String, streamID: String, sessionID: String, vendor: String,
        sessionName: String, taskID: String?, taskSeq: Int? = nil, verdict: WorkerVerdict, liveState: WorkerLiveState,
        activeTool: String?, lastActivityAt: String?, secondsSinceUpdate: Int?,
        latestCursor: Int, thoughts: [WorkerThought]
    ) {
        self.memberID = memberID
        self.streamID = streamID
        self.sessionID = sessionID
        self.vendor = vendor
        self.sessionName = sessionName
        self.taskID = taskID
        self.taskSeq = taskSeq
        self.verdict = verdict
        self.liveState = liveState
        self.activeTool = activeTool
        self.lastActivityAt = lastActivityAt
        self.secondsSinceUpdate = secondsSinceUpdate
        self.latestCursor = latestCursor
        self.thoughts = thoughts
    }

    public func toJSONObject(includeThoughts: Bool = true) -> [String: Any] {
        var obj: [String: Any] = [
            "member_id": memberID,
            "stream_id": streamID,
            "session_id": sessionID,
            "vendor": vendor,
            "session_name": sessionName,
            "task_id": taskID ?? NSNull(),
            "task_seq": taskSeq ?? NSNull(),
            "verdict": verdict.rawValue,
            "live_state": liveState.rawValue,
            "active_tool": activeTool ?? NSNull(),
            "last_activity_at": lastActivityAt ?? NSNull(),
            "seconds_since_update": secondsSinceUpdate ?? NSNull(),
            "latest_cursor": latestCursor
        ]
        if includeThoughts {
            obj["thoughts"] = thoughts.map { $0.toJSONObject() }
        }
        return obj
    }
}
