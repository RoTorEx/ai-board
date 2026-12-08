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

struct ProjectPipe: Decodable, Identifiable, Equatable {
    let id: String
    let name: String
    let drafts: Int
    let queued: Int
    let running: Int
    let blocked: Int
    let attachedAt: String?
    let waiting: Bool

    var status: String {
        if running > 0 { return "Task claimed" }
        if waiting { return "Waiting for work" }
        if attachedAt == nil { return "Ready to attach" }
        if queued > 0 { return "Needs a nudge" }
        return "Attached"
    }

    var hasAttention: Bool { blocked > 0 || (queued > 0 && running == 0 && !waiting) }
}

struct PipeTask: Decodable, Identifiable, Equatable {
    let id: Int
    let title: String
    let body: String
    let status: String
    let attempt: Int
    let createdAt: Date?
    let createdBy: String?
    let agent: String?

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
}

struct PipeMember: Decodable, Identifiable, Equatable {
    let id: String
    let label: String
    let busy: Bool
}

struct PipeReport: Decodable, Identifiable, Equatable {
    let id: Int
    let taskId: Int
    let title: String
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

struct PipeDetail: Decodable, Equatable {
    let id: String
    let worker: String
    let tasks: [PipeTask]
    let reports: [PipeReport]
    let members: [PipeMember]
}

struct ProjectSnapshot: Decodable, Equatable {
    let pipes: [ProjectPipe]
    let detailRevision: String?
    var detail: PipeDetail?
}

struct CreatedPipe: Decodable {
    let id: String
}

struct BoardError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

actor BoardClient {
    private let python = URL(fileURLWithPath: "/usr/bin/python3")
    private let cli = Bundle.main.url(forResource: "ai-board", withExtension: "pyz")
    private let db: String

    init() {
        let args = CommandLine.arguments
        let override = args.firstIndex(of: "--db").flatMap { args.dropFirst($0 + 1).first }
        let path = override ?? ProcessInfo.processInfo.environment["AI_BOARD_PIPE_DB"]
            ?? "~/.local/state/ai-board/pipes.db"
        db = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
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
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = formatter.date(from: raw) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid report timestamp.")
            }
            return date
        }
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
            "Use 'take SESSION --wait 60' for work, 'status SESSION' to check without taking,",
            "and 'resume SESSION' after an interruption.",
            "Report with 'report SESSION TASK.ATTEMPT progress|blocked|done --text BODY',",
            "using the receipt from take or resume.",
            "Add '--for-review' to a done report when the work needs review.",
            "After reporting done or blocked, take the next task. Tell the operator when a wait returns idle."
        ].joined(separator: " ")
    }

    nonisolated func coordinatorPrompt(_ project: String) -> String {
        let command = shellCommand(["agent", "bind", "--project", project, "--vendor", "VENDOR", "--session-name", "NAME"])
        return [
            "Coordinate this project in AI Board. Run \(command) and keep the returned session as SESSION.",
            "Replace VENDOR and NAME with your client and this session's name. Add --session-id if known.",
            "Reuse the command prefix through agent.",
            "Use 'status SESSION' to see pipes and 'assign SESSION PIPE TITLE --request KEY --draft --text BODY' to save a draft.",
            "Use 'set-readiness SESSION PIPE TASK ready' when asked to release a draft.",
            "Keep one stable key per intended task and reuse it after a lost response.",
            "Read results with 'reports SESSION PIPE --after CURSOR', starting at 0.",
            "Add '--wait 60' to wait for a new report during this turn.",
            "Report results and decisions to the operator."
        ].joined(separator: " ")
    }

    private nonisolated func shellCommand(_ args: [String]) -> String {
        let values = [python.path, cli?.path ?? "ai-board", "--db", db] + args
        return values.map(quote).joined(separator: " ")
    }

    private nonisolated func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
