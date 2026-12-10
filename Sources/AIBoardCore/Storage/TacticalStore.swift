import Foundation

/// Unified SQLite WAL repository for the tactical board (`~/.ai-board/board.db`),
/// preserving 100% binary compatibility with existing `board.db` files (`application_id = 0x41494244`).
public final class TacticalStore: @unchecked Sendable {
    public static let applicationID = 0x4149_4244 // AIBD
    public static let defaultOwner = "user"

    public static let schema: [String] = [
        """
        CREATE TABLE items (
            id TEXT PRIMARY KEY NOT NULL, project TEXT NOT NULL, level TEXT NOT NULL DEFAULT 'feature'
            CHECK(level IN ('business','feature','task')), parent_id TEXT REFERENCES items(id),
            title TEXT NOT NULL, status TEXT NOT NULL CHECK(status IN
            ('blocked','to_agree','waiting','in_progress','recheck','ready','planned','done','verified')),
            priority INTEGER NOT NULL DEFAULT 2 CHECK(priority BETWEEN 1 AND 5),
            owner TEXT NOT NULL DEFAULT 'user', ref TEXT, brief_path TEXT, session_id TEXT, target TEXT,
            done_notes TEXT NOT NULL DEFAULT '[]', next_notes TEXT NOT NULL DEFAULT '[]',
            milestones_done INTEGER, milestones_total INTEGER,
            created_at TEXT NOT NULL, updated_at TEXT NOT NULL, completed_at TEXT, archived_at TEXT,
            CHECK ((milestones_done IS NULL AND milestones_total IS NULL) OR
                   (milestones_done IS NOT NULL AND milestones_total IS NOT NULL AND
                    milestones_done >= 0 AND milestones_total >= milestones_done))
        )
        """,
        "CREATE INDEX item_parents ON items(parent_id)",
        "CREATE INDEX item_projects ON items(project)",
        """
        CREATE TABLE events (
            id INTEGER PRIMARY KEY, item_id TEXT NOT NULL REFERENCES items(id), at TEXT NOT NULL,
            actor TEXT NOT NULL, action TEXT NOT NULL, summary TEXT NOT NULL
        )
        """,
        "CREATE INDEX event_items ON events(item_id, id)",
        "CREATE INDEX event_times ON events(at)",
        """
        CREATE TRIGGER events_no_update BEFORE UPDATE ON events
           BEGIN SELECT RAISE(ABORT, 'events are append-only'); END
        """,
        """
        CREATE TRIGGER events_no_delete BEFORE DELETE ON events
           BEGIN SELECT RAISE(ABORT, 'events are append-only'); END
        """,
        "CREATE TABLE exports (name TEXT PRIMARY KEY NOT NULL, scope_json TEXT NOT NULL, out_path TEXT UNIQUE NOT NULL)"
    ]

    public let paths: AIBoardPaths

    public init(paths: AIBoardPaths = AIBoardPaths()) {
        self.paths = paths
    }

    public func connect() throws -> SQLiteConnection {
        try SQLiteConnection.openReadWrite(
            path: paths.tacticalDB.path,
            privateDirectory: paths.home,
            applicationID: Self.applicationID,
            schema: Self.schema,
            initialize: true
        )
    }

    // MARK: - Queries

    private func decodeStringArray(_ raw: String) -> [String] {
        guard let data = raw.data(using: .utf8),
              let arr = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return arr
    }

    private func encodeStringArray(_ items: [String]) throws -> String {
        let data = try JSONEncoder().encode(items)
        return String(decoding: data, as: UTF8.self)
    }

    private func mapItem(_ row: SQLiteRow) -> TacticalItem {
        TacticalItem(
            id: row.string(0),
            project: row.string(1),
            level: TacticalLevel(rawValue: row.string(2)) ?? .feature,
            parentID: row.text(3),
            title: row.string(4),
            status: TacticalStatus(rawValue: row.string(5)) ?? .planned,
            priority: row.int(6),
            owner: row.string(7),
            ref: row.text(8),
            briefPath: row.text(9),
            sessionID: row.text(10),
            target: row.text(11),
            doneNotes: decodeStringArray(row.string(12)),
            nextNotes: decodeStringArray(row.string(13)),
            milestonesDone: row.optionalInt(14),
            milestonesTotal: row.optionalInt(15),
            createdAt: row.string(16),
            updatedAt: row.string(17),
            completedAt: row.text(18),
            archivedAt: row.text(19)
        )
    }

    private static let itemColumns = """
        id, project, level, parent_id, title, status, priority, owner, ref, brief_path,
        session_id, target, done_notes, next_notes, milestones_done, milestones_total,
        created_at, updated_at, completed_at, archived_at
        """

    public func getItem(_ db: SQLiteConnection, id: String) throws -> TacticalItem {
        guard let item = try db.query("SELECT \(Self.itemColumns) FROM items WHERE id=?", [.text(id)], map: mapItem).first else {
            throw BoardError(message: "unknown item '\(id)'")
        }
        return item
    }

    public func allItems(_ db: SQLiteConnection) throws -> [TacticalItem] {
        try db.query("SELECT \(Self.itemColumns) FROM items", map: mapItem)
    }

    public func events(_ db: SQLiteConnection, since: String? = nil, project: String? = nil, itemID: String? = nil, limit: Int? = nil) throws -> [TacticalEvent] {
        var sql = "SELECT e.id, e.item_id, e.at, e.actor, e.action, e.summary FROM events e JOIN items i ON i.id=e.item_id WHERE 1=1"
        var params: [SQLValue] = []
        if let since { sql += " AND e.at >= ?"; params.append(.text(since)) }
        if let project { sql += " AND i.project = ?"; params.append(.text(project)) }
        if let itemID { sql += " AND e.item_id = ?"; params.append(.text(itemID)) }
        sql += " ORDER BY e.id DESC"
        if let limit { sql += " LIMIT ?"; params.append(.integer(limit)) }
        return try db.query(sql, params) {
            TacticalEvent(id: $0.int(0), itemID: $0.string(1), at: $0.string(2), actor: $0.string(3), action: $0.string(4), summary: $0.string(5))
        }
    }

    // MARK: - Mutations

    private func validateEdge(parent: TacticalItem, child: TacticalItem) throws {
        let valid = (parent.level == .business && child.level == .feature)
            || (parent.level == .feature && child.level == .task)
        guard valid else {
            throw BoardError(message: "a business item can parent features and a feature can parent tasks")
        }
        if parent.level == .feature && parent.project != child.project {
            throw BoardError(message: "a task must belong to its parent feature's project")
        }
    }

    private func recordEvent(_ db: SQLiteConnection, itemID: String, actor: String, action: String, summary: String, at: String) throws {
        let cleanActor = try DomainValidation.cleanLine(actor, field: "actor")
        try db.run(
            "INSERT INTO events(item_id, at, actor, action, summary) VALUES (?,?,?,?,?)",
            [.text(itemID), .text(at), .text(cleanActor), .text(action), .text(summary)]
        )
    }

    public func save(_ req: TacticalUpsertRequest, creating: Bool, actionOverride: String? = nil) throws -> TacticalItem {
        let db = try connect()
        let saved: TacticalItem = try db.transaction(write: true) {
            let now = AIBoardTime.utcStamp()
            var item: TacticalItem
            let before: TacticalItem

            if creating {
                let rawID: String
                if let explicit = req.id {
                    rawID = explicit
                } else {
                    let maxNum = try db.scalarInt(
                        """
                        SELECT COALESCE(MAX(CAST(substr(id,3) AS INTEGER)),0) FROM items
                        WHERE id GLOB 'B-[0-9]*' AND substr(id,3) NOT GLOB '*[^0-9]*'
                        """
                    ) ?? 0
                    rawID = String(format: "B-%02d", maxNum + 1)
                }
                let itemID = try DomainValidation.cleanLine(rawID, field: "id")
                if itemID.contains(where: { $0.isWhitespace }) {
                    throw BoardError(message: "an ID must be a single token")
                }
                if try !db.query("SELECT 1 FROM items WHERE id=?", [.text(itemID)], map: { $0.int(0) }).isEmpty {
                    throw BoardError(message: "item '\(itemID)' already exists")
                }
                item = TacticalItem(
                    id: itemID, project: "inbox", level: .feature, parentID: nil,
                    title: "", status: .planned, priority: 2, owner: Self.defaultOwner,
                    ref: nil, briefPath: nil, sessionID: nil, target: nil,
                    doneNotes: [], nextNotes: [], milestonesDone: nil, milestonesTotal: nil,
                    createdAt: now, updatedAt: now, completedAt: nil, archivedAt: nil
                )
                before = item
            } else {
                guard let id = req.id else { throw BoardError(message: "an item ID is required") }
                item = try getItem(db, id: id)
                if item.archivedAt != nil {
                    throw BoardError(message: "\(id) is archived")
                }
                before = item
            }

            if let project = req.project { item.project = try DomainValidation.cleanLine(project, field: "project") }
            if let level = req.level { item.level = level }
            if req.clearParent { item.parentID = nil }
            else if let parent = req.parentID { item.parentID = parent.isEmpty ? nil : try DomainValidation.cleanLine(parent, field: "parent_id") }
            if let title = req.title { item.title = try DomainValidation.cleanLine(title, field: "title") }
            if let status = req.status { item.status = status }
            if let priority = req.priority {
                guard (1...5).contains(priority) else { throw BoardError(message: "priority must be between 1 and 5") }
                item.priority = priority
            }
            if let owner = req.owner { item.owner = try DomainValidation.cleanLine(owner, field: "owner") }
            if req.clearRef { item.ref = nil }
            else if let ref = req.ref { item.ref = ref.isEmpty ? nil : try DomainValidation.cleanLine(ref, field: "ref") }
            if req.clearBriefPath { item.briefPath = nil }
            else if let bp = req.briefPath { item.briefPath = bp.isEmpty ? nil : try DomainValidation.cleanLine(bp, field: "brief_path") }
            if req.clearSessionID { item.sessionID = nil }
            else if let sid = req.sessionID { item.sessionID = sid.isEmpty ? nil : try DomainValidation.cleanLine(sid, field: "session_id") }
            if req.clearTarget { item.target = nil }
            else if let t = req.target { item.target = t.isEmpty ? nil : try DomainValidation.cleanLine(t, field: "target") }

            guard !item.title.isEmpty else { throw BoardError(message: "a title is required") }

            if let parentID = item.parentID {
                if parentID == item.id { throw BoardError(message: "an item cannot be its own parent") }
                let parent = try getItem(db, id: parentID)
                if parent.archivedAt != nil && (creating || before.parentID != parent.id) {
                    throw BoardError(message: "cannot add a child to an archived item")
                }
                try validateEdge(parent: parent, child: item)
            }
            if !creating && (item.project != before.project || item.level != before.level) {
                let children = try db.query("SELECT \(Self.itemColumns) FROM items WHERE parent_id=?", [.text(item.id)], map: mapItem)
                for child in children { try validateEdge(parent: item, child: child) }
            }

            let baseDone = req.clearEvidence ? [] : item.doneNotes
            item.doneNotes = baseDone + (try req.evidence.map { try DomainValidation.cleanLine($0, field: "evidence") })
            let baseNext = req.clearNext ? [] : item.nextNotes
            item.nextNotes = baseNext + (try req.next.map { try DomainValidation.cleanLine($0, field: "next") })

            if let milestones = req.milestones {
                if milestones == "auto" {
                    item.milestonesDone = nil
                    item.milestonesTotal = nil
                } else {
                    let parts = milestones.split(separator: "/")
                    guard parts.count == 2, let d = Int(parts[0]), let tot = Int(parts[1]), d >= 0, d <= tot else {
                        throw BoardError(message: "milestones must be DONE/TOTAL with 0 <= DONE <= TOTAL, or auto")
                    }
                    item.milestonesDone = d
                    item.milestonesTotal = tot
                }
            }

            if item.status.isFinished {
                item.completedAt = item.completedAt ?? now
            } else {
                item.completedAt = nil
            }

            if !creating && item == before { return item }
            item.updatedAt = now

            let doneJSON = try encodeStringArray(item.doneNotes)
            let nextJSON = try encodeStringArray(item.nextNotes)

            if creating {
                try db.run(
                    """
                    INSERT INTO items (\(Self.itemColumns))
                    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """,
                    [
                        .text(item.id), .text(item.project), .text(item.level.rawValue),
                        item.parentID.map(SQLValue.text) ?? .null, .text(item.title), .text(item.status.rawValue),
                        .integer(item.priority), .text(item.owner),
                        item.ref.map(SQLValue.text) ?? .null, item.briefPath.map(SQLValue.text) ?? .null,
                        item.sessionID.map(SQLValue.text) ?? .null, item.target.map(SQLValue.text) ?? .null,
                        .text(doneJSON), .text(nextJSON),
                        item.milestonesDone.map(SQLValue.integer) ?? .null, item.milestonesTotal.map(SQLValue.integer) ?? .null,
                        .text(item.createdAt), .text(item.updatedAt),
                        item.completedAt.map(SQLValue.text) ?? .null, .null
                    ]
                )
                try recordEvent(db, itemID: item.id, actor: req.actor, action: actionOverride ?? "add",
                                summary: "\(item.title) (\(item.project), \(item.status.rawValue), \(item.owner))", at: now)
            } else {
                try db.run(
                    """
                    UPDATE items SET project=?, level=?, parent_id=?, title=?, status=?, priority=?, owner=?,
                        ref=?, brief_path=?, session_id=?, target=?, done_notes=?, next_notes=?,
                        milestones_done=?, milestones_total=?, updated_at=?, completed_at=?
                    WHERE id=?
                    """,
                    [
                        .text(item.project), .text(item.level.rawValue),
                        item.parentID.map(SQLValue.text) ?? .null, .text(item.title), .text(item.status.rawValue),
                        .integer(item.priority), .text(item.owner),
                        item.ref.map(SQLValue.text) ?? .null, item.briefPath.map(SQLValue.text) ?? .null,
                        item.sessionID.map(SQLValue.text) ?? .null, item.target.map(SQLValue.text) ?? .null,
                        .text(doneJSON), .text(nextJSON),
                        item.milestonesDone.map(SQLValue.integer) ?? .null, item.milestonesTotal.map(SQLValue.integer) ?? .null,
                        .text(item.updatedAt), item.completedAt.map(SQLValue.text) ?? .null,
                        .text(item.id)
                    ]
                )
                try recordEvent(db, itemID: item.id, actor: req.actor, action: actionOverride ?? "set",
                                summary: "status=\(item.status.rawValue), title=\(item.title)", at: now)
            }
            return item
        }
        try? refreshExports(db)
        return saved
    }

    public func archive(ids: [String], project: String?, before: String?, actor: String = "user") throws -> [String] {
        if !ids.isEmpty && before != nil {
            throw BoardError(message: "choose item IDs or --before")
        }
        let db = try connect()
        let archived: [String] = try db.transaction(write: true) {
            let selected: [String]
            if !ids.isEmpty {
                var unique: [String] = []
                for id in ids where !unique.contains(id) { unique.append(id) }
                let items = try unique.map { try getItem(db, id: $0) }
                if let project, items.contains(where: { $0.project != project }) {
                    throw BoardError(message: "an item is outside the selected project")
                }
                selected = items.filter { $0.archivedAt == nil }.map(\.id)
            } else {
                let deadline = try Self.cutoff(before ?? "1d")
                let projVal: SQLValue = project.map(SQLValue.text) ?? .null
                selected = try db.query(
                    "SELECT id FROM items WHERE archived_at IS NULL AND completed_at < ? AND (? IS NULL OR project=?) ORDER BY id",
                    [.text(deadline), projVal, projVal]
                ) { $0.string(0) }
            }
            let now = AIBoardTime.utcStamp()
            for id in selected {
                try db.run("UPDATE items SET archived_at=?, updated_at=? WHERE id=?", [.text(now), .text(now), .text(id)])
                try recordEvent(db, itemID: id, actor: actor, action: "archive", summary: "Archived", at: now)
            }
            return selected
        }
        try? refreshExports(db)
        return archived
    }

    public static func cutoff(_ raw: String, now: Date = Date()) throws -> String {
        if raw.count >= 2, let unit = raw.last, let num = Int(raw.dropLast()), num >= 0 {
            let seconds: TimeInterval?
            switch unit {
            case "m": seconds = Double(num) * 60
            case "h": seconds = Double(num) * 3600
            case "d": seconds = Double(num) * 86400
            case "w": seconds = Double(num) * 604800
            default: seconds = nil
            }
            if let seconds {
                return AIBoardTime.utcStamp(now.addingTimeInterval(-seconds))
            }
        }
        if let parsed = AIBoardTime.parseISO8601(raw) {
            return AIBoardTime.utcStamp(parsed)
        }
        throw BoardError(message: "invalid time '\(raw)' (use 1h, 1d or an ISO date/time)")
    }

    // MARK: - Rendering Views & Exports

    public func render(zoom: String, project: String? = nil, itemID: String? = nil, showAll: Bool = false, markdown: Bool = false) throws -> String {
        let db = try connect()
        return try db.transaction(write: false) {
            let text = try renderInTransaction(db, zoom: zoom, project: project, itemID: itemID, showAll: showAll)
            return markdown ? "```text\n\(text)\n```" : text
        }
    }

    private func renderInTransaction(_ db: SQLiteConnection, zoom: String, project: String?, itemID: String?, showAll: Bool) throws -> String {
        let items = try allItems(db)
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let children = Dictionary(grouping: items.filter { $0.parentID != nil }, by: { $0.parentID! })
        let active = items.filter { $0.archivedAt == nil }.sorted {
            if $0.status.sortOrder != $1.status.sortOrder { return $0.status.sortOrder < $1.status.sortOrder }
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.id < $1.id
        }

        func progress(_ item: TacticalItem) -> (Int, Int) {
            if let kids = children[item.id], !kids.isEmpty {
                return (kids.filter { $0.status.isFinished }.count, kids.count)
            }
            if let d = item.milestonesDone, let t = item.milestonesTotal { return (d, t) }
            return (item.doneNotes.count, item.doneNotes.count + item.nextNotes.count)
        }

        func bar(_ done: Int, _ total: Int) -> String {
            let filled = total > 0 ? (12 * done + total / 2) / total : 0
            return String(repeating: "█", count: filled) + String(repeating: "░", count: max(0, 12 - filled)) + " \(done)/\(total)"
        }

        if zoom == "item" {
            guard let itemID else { throw BoardError(message: "the item view requires --id ID") }
            let item = try getItem(db, id: itemID)
            let p = progress(item)
            var lines = [
                "\(item.id)  \(item.title)",
                "\(item.status.label) · \(bar(p.0, p.1))",
                "project       \(item.project)",
                "level         \(item.level.rawValue)",
                "parent_id     \(item.parentID ?? "—")",
                "priority      \(item.priority)",
                "owner         \(item.owner)",
                "ref           \(item.ref ?? "—")",
                "brief_path    \(item.briefPath ?? "—")",
                "target        \(item.target ?? "—")",
                "updated_at    \(AIBoardTime.formatWarsaw(item.updatedAt))",
                ""
            ]
            lines += item.doneNotes.map { "✓ \($0)" }
            lines += item.nextNotes.map { "→ \($0)" }
            let recent = try events(db, itemID: itemID, limit: 8)
            lines += ["", "RECENT EVENTS"]
            lines += recent.isEmpty ? ["No events."] : recent.map {
                "\(AIBoardTime.formatWarsaw($0.at))  \($0.actor) · \($0.action) · \($0.itemID)  \($0.summary)"
            }
            return lines.joined(separator: "\n")
        }

        if zoom == "focus" {
            let needs = active.filter {
                $0.status == .blocked || $0.status == .toAgree || $0.status == .waiting
                    || ($0.owner.caseInsensitiveCompare(Self.defaultOwner) == .orderedSame
                        && ($0.status == .inProgress || $0.status == .recheck || $0.status == .ready))
            }
            var lines = ["NEEDS USER"]
            if needs.isEmpty {
                lines.append("No items need user.")
            } else {
                let shown = showAll ? needs : Array(needs.prefix(5))
                for i in shown {
                    let next = i.nextNotes.first ?? "Open item for details."
                    lines.append("\(i.status.label) | \(i.project) | \(i.id) \(i.title) — \(next)")
                }
                if needs.count > shown.count {
                    lines.append("\(needs.count - shown.count) more · ai-board --all")
                }
            }
            let activeProjects = Set(active.filter { !$0.status.isFinished }.map(\.project)).sorted()
            lines += ["", "PROJECTS PULSE"]
            if activeProjects.isEmpty {
                lines.append("No active projects.")
            } else {
                for proj in activeProjects {
                    let leaves = items.filter {
                        $0.project == proj && ($0.archivedAt == nil || $0.status.isFinished)
                            && !(children[$0.id]?.contains(where: { $0.project == proj }) ?? false)
                    }
                    let completed = leaves.filter { $0.status.isFinished }.count
                    lines.append("\(proj)  \(bar(completed, leaves.count))")
                }
            }
            let today = AIBoardTime.warsawDay(Date())
            let doneToday = items.filter {
                guard let c = $0.completedAt, let d = AIBoardTime.parseISO8601(c) else { return false }
                return AIBoardTime.warsawDay(d) == today
            }.count
            let archivedCount = items.filter { $0.archivedAt != nil }.count
            lines += ["", "🟢 Done today: \(doneToday) · 📦 Archived: \(archivedCount)"]
            return lines.joined(separator: "\n")
        }

        let rows = active.filter { item in
            if let project, item.project != project { return false }
            if zoom == "business" { return item.level == .business }
            if item.level != .task || item.parentID == nil { return item.level != .business }
            return byID[item.parentID!]?.archivedAt != nil
        }
        let heading = zoom == "business" ? "BUSINESS" : (project ?? "All projects").uppercased()
        var lines = [heading]
        if rows.isEmpty {
            lines.append("No items in this view.")
        } else {
            for i in rows {
                let p = progress(i)
                let notes = (i.doneNotes.map { "✓ \($0)" } + i.nextNotes.map { "→ \($0)" }).joined(separator: " ; ")
                lines.append("\(i.status.label) | P\(i.priority) · \(i.owner) | \(i.id) \(i.title) | \(bar(p.0, p.1)) | \(notes.isEmpty ? "—" : notes)")
            }
        }
        let archived = items.filter {
            $0.archivedAt != nil && (project == nil || $0.project == project) && (zoom != "business" || $0.level == .business)
        }.count
        lines.append("📦 Archived: \(archived)")
        return lines.joined(separator: "\n")
    }

    public func nextItem(project: String?, owner: String?) throws -> String {
        let db = try connect()
        let active = try allItems(db).filter { $0.archivedAt == nil && $0.status == .ready }.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.id < $1.id
        }
        guard let item = active.first(where: {
            (project == nil || $0.project == project)
                && (owner == nil || $0.owner.caseInsensitiveCompare(owner!) == .orderedSame)
        }) else {
            return "No ready item matches."
        }
        return """
        \(item.id)  \(item.title)
        Project  \(item.project) · Priority \(item.priority) · \(item.owner)
        Brief    \(item.briefPath ?? "—")
        Ref      \(item.ref ?? "—")
        Target   \(item.target ?? "—")
        """
    }

    public func refreshExports(_ db: SQLiteConnection) throws {
        let rows = try db.query("SELECT name, scope_json, out_path FROM exports ORDER BY name") {
            ($0.string(0), $0.string(1), $0.string(2))
        }
        for (_, scopeRaw, outPath) in rows {
            guard let data = scopeRaw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let zoom = (obj["zoom"] as? String) ?? "focus"
            let project = obj["project"] as? String
            let itemID = obj["id"] as? String
            let showAll = (obj["all"] as? Bool) ?? false
            let md = (obj["md"] as? Bool) ?? false
            let rendered = try renderInTransaction(db, zoom: zoom, project: project, itemID: itemID, showAll: showAll)
            let content = (md ? "```text\n\(rendered)\n```" : rendered) + "\n"
            try FileSync.atomicWrite(Data(content.utf8), to: URL(fileURLWithPath: outPath), permissions: 0o600)
        }
    }
}
