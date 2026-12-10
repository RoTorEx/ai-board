import Foundation

public enum TacticalStatus: String, CaseIterable, Codable, Sendable {
    case blocked
    case toAgree = "to_agree"
    case waiting
    case inProgress = "in_progress"
    case recheck
    case ready
    case planned
    case done
    case verified

    public var label: String {
        switch self {
        case .blocked: return "🔴 Blocked"
        case .toAgree: return "🟣 To agree"
        case .waiting: return "🟠 Waiting"
        case .inProgress: return "🔵 In progress"
        case .recheck: return "🟡 Recheck"
        case .ready: return "⚪ Ready"
        case .planned: return "⚪ Planned"
        case .done: return "🟢 Done"
        case .verified: return "🟢 Verified"
        }
    }

    public var sortOrder: Int {
        Self.allCases.firstIndex(of: self) ?? 99
    }

    public var isFinished: Bool {
        self == .done || self == .verified
    }
}

public enum TacticalLevel: String, CaseIterable, Codable, Sendable {
    case business
    case feature
    case task
}

public struct TacticalItem: Equatable, Identifiable, Sendable {
    public var id: String
    public var project: String
    public var level: TacticalLevel
    public var parentID: String?
    public var title: String
    public var status: TacticalStatus
    public var priority: Int
    public var owner: String
    public var ref: String?
    public var briefPath: String?
    public var sessionID: String?
    public var target: String?
    public var doneNotes: [String]
    public var nextNotes: [String]
    public var milestonesDone: Int?
    public var milestonesTotal: Int?
    public var createdAt: String
    public var updatedAt: String
    public var completedAt: String?
    public var archivedAt: String?

    public func toJSONObject() -> [String: Any] {
        [
            "id": id,
            "project": project,
            "level": level.rawValue,
            "parent_id": parentID as Any,
            "title": title,
            "status": status.rawValue,
            "priority": priority,
            "owner": owner,
            "ref": ref as Any,
            "brief_path": briefPath as Any,
            "session_id": sessionID as Any,
            "target": target as Any,
            "done_notes": doneNotes,
            "next_notes": nextNotes,
            "milestones_done": milestonesDone as Any,
            "milestones_total": milestonesTotal as Any,
            "created_at": createdAt,
            "updated_at": updatedAt,
            "completed_at": completedAt as Any,
            "archived_at": archivedAt as Any
        ]
    }
}

public struct TacticalEvent: Equatable, Identifiable, Sendable {
    public let id: Int
    public let itemID: String
    public let at: String
    public let actor: String
    public let action: String
    public let summary: String
}

public struct TacticalUpsertRequest: Sendable {
    public var id: String?
    public var project: String?
    public var level: TacticalLevel?
    public var parentID: String?
    public var clearParent: Bool = false
    public var title: String?
    public var status: TacticalStatus?
    public var priority: Int?
    public var owner: String?
    public var ref: String?
    public var clearRef: Bool = false
    public var briefPath: String?
    public var clearBriefPath: Bool = false
    public var sessionID: String?
    public var clearSessionID: Bool = false
    public var target: String?
    public var clearTarget: Bool = false
    public var evidence: [String] = []
    public var next: [String] = []
    public var clearEvidence: Bool = false
    public var clearNext: Bool = false
    public var milestones: String?
    public var actor: String = "user"

    public init() {}
}
