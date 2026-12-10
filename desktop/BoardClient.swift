import Darwin
import Foundation

// MARK: - Safe Subprocess Execution (Zero FD Leaks + Timeout Protection)

enum SubprocessRunner {
    struct Output {
        let data: Data
        let status: Int32
    }

    static func run(
        executable: URL,
        arguments: [String],
        stdin: FileHandle? = nil,
        mergeStderr: Bool = true,
        timeoutSeconds: TimeInterval = 30
    ) throws -> Output {
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = mergeStderr ? output : FileHandle.nullDevice
        process.standardInput = stdin ?? FileHandle.nullDevice

        let readHandle = output.fileHandleForReading
        let writeHandle = output.fileHandleForWriting
        defer { try? readHandle.close() }

        try process.run()
        // Close parent's copy of the write end so EOF arrives reliably when the child exits.
        try? writeHandle.close()

        let timedOut = LockedFlag()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + timeoutSeconds)
        timer.setEventHandler {
            if process.isRunning {
                timedOut.set()
                process.terminate()
                let pid = process.processIdentifier
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
                    if process.isRunning && pid > 0 {
                        kill(pid, SIGKILL)
                    }
                }
            }
        }
        timer.resume()
        defer { timer.cancel() }

        let data = readHandle.readDataToEndOfFile()
        process.waitUntilExit()
        if timedOut.value {
            throw BoardError(message: "Command timed out after \(Int(timeoutSeconds))s.")
        }
        return Output(data: data, status: process.terminationStatus)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

// MARK: - Environment & Multi-Location Discovery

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
        do {
            let result = try SubprocessRunner.run(
                executable: URL(fileURLWithPath: executable),
                arguments: ["--version"],
                mergeStderr: false,
                timeoutSeconds: 5
            )
            guard result.status == 0 else { return nil }
            let text = String(decoding: result.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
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

// MARK: - BoardClient Actor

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
        let args = [cli.path, "install-cli"] + (toToolbelt ? ["--toolbelt"] : ["--dir", BoardEnvironment.publicHome])
        let result = try SubprocessRunner.run(executable: python, arguments: args, mergeStderr: true, timeoutSeconds: 20)
        let message = String(decoding: result.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0 else {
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
        let stdin = try input.map(inputHandle)
        defer { try? stdin?.close() }
        let result = try SubprocessRunner.run(
            executable: python,
            arguments: [cli.path, "--db", db, "pipe"] + args,
            stdin: stdin,
            mergeStderr: true,
            timeoutSeconds: 30
        )
        guard result.status == 0 else {
            let message = String(decoding: result.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw BoardError(message: message.isEmpty ? "The AI Board command failed." : message)
        }
        return result.data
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

    private nonisolated func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
