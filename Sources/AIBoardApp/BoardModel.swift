import AIBoardCore
import AppKit
import Foundation
import UserNotifications

@MainActor
enum BoardPreferences {
    private static var defaults: UserDefaults { .standard }
    private static let lastPipesKey = "aiboard.lastPipes"
    private static let defaultReadyKey = "aiboard.defaultTaskReady"
    private static let selectedDatabaseKey = "aiboard.selectedDatabase"
    private static let customDatabasesKey = "aiboard.customDatabases"

    static var selectedDatabase: String? {
        get { defaults.string(forKey: selectedDatabaseKey) }
        set { defaults.set(newValue, forKey: selectedDatabaseKey) }
    }

    static var customDatabases: [String] {
        get { defaults.stringArray(forKey: customDatabasesKey) ?? [] }
        set { defaults.set(newValue, forKey: customDatabasesKey) }
    }

    static func lastPipe(for project: String) -> String? {
        (defaults.dictionary(forKey: lastPipesKey) as? [String: String])?[project]
    }

    static func setLastPipe(_ pipeId: String?, for project: String) {
        var map = (defaults.dictionary(forKey: lastPipesKey) as? [String: String]) ?? [:]
        map[project] = pipeId
        defaults.set(map, forKey: lastPipesKey)
    }

    static var defaultTaskReady: Bool {
        get { defaults.bool(forKey: defaultReadyKey) }
        set { defaults.set(newValue, forKey: defaultReadyKey) }
    }
}

@MainActor
final class BoardNotifier {
    static let shared = BoardNotifier()
    private var requested = false
    private var knownAttention: Set<String>?

    private var canUseNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    func prepare() {
        guard canUseNotifications, !requested else { return }
        requested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func reset() {
        knownAttention = nil
        NSApp.dockTile.badgeLabel = nil
    }

    func observe(_ items: [AttentionItem]) {
        let count = items.count
        NSApp.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
        let keys = Set(items.map { "\($0.id):\($0.status)" })
        defer { knownAttention = keys }
        guard let previous = knownAttention, canUseNotifications else { return }
        let newlyArrived = items.filter { !previous.contains("\($0.id):\($0.status)") }
        for item in newlyArrived.prefix(3) {
            let content = UNMutableNotificationContent()
            content.title = item.status == "blocked" ? "Task Blocked · \(item.pipeName)" : "Ready for Review · \(item.pipeName)"
            content.body = "#\(item.seq) \(item.title)"
            content.sound = .default
            let request = UNNotificationRequest(identifier: "aiboard-\(item.id)-\(item.status)",
                                                content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request)
        }
    }
}

/// Serialized in-process actor wrapping `PipeStore` directly (pure Swift 6, zero subprocess writes).
actor BoardService {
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

    private var dbPath: String
    private var reader: SQLiteConnection?
    private var lastSelection: BoardSelection?
    private var lastVersion: Int?
    private var lastSnapshot: ProjectSnapshot?

    init(initialDatabase: String) {
        self.dbPath = AIBoardPaths.standardize(initialDatabase).path
    }

    private func makeStore() -> PipeStore {
        PipeStore(paths: AIBoardPaths(boardDBOverride: URL(fileURLWithPath: dbPath)))
    }

    func selectDatabase(_ path: String) {
        let normalized = AIBoardPaths.standardize(path).path
        guard normalized != dbPath else { return }
        dbPath = normalized
        reader = nil
        lastSelection = nil
        lastVersion = nil
        lastSnapshot = nil
    }

    func projects() -> ProjectCatalog {
        makeStore().projects()
    }

    /// Registers a Hop project in `projects` (if absent) and returns its persistent UUIDv7 primary key.
    func ensureProject(_ project: Project) throws -> String {
        let row = try makeStore().ensureProject(hopKey: project.hopKey, name: project.name, scope: project.scope)
        lastVersion = nil
        return row.id
    }

    func discoverDatabases(projects: [Project], savedCustom: [String]) -> [DiscoveredDatabase] {
        PipeStore.discoverDatabases(projects: projects, currentDB: dbPath, savedCustom: savedCustom)
    }

    func discoverCLI() -> CLIInstallation {
        PipeStore.discoverCLI()
    }

    func linkCLI() throws -> String {
        try PipeStore.linkBundledCLI()
    }

    func importLegacy() throws -> (imported: [String], skipped: [String]) {
        let res = try PipeStore().importLegacyDatabases()
        reader = nil
        lastVersion = nil
        return (
            imported: (res["imported"] as? [String]) ?? [],
            skipped: (res["skipped"] as? [String]) ?? []
        )
    }

    private func openReader() throws -> SQLiteConnection? {
        guard FileManager.default.fileExists(atPath: dbPath) else {
            reader = nil
            return nil
        }
        let identity = try FileIdentity.ofRegularFile(path: dbPath)
        if let reader, reader.identity == identity { return reader }
        let conn = try SQLiteConnection.openQueryOnly(path: dbPath, applicationID: PipeStore.applicationID)
        reader = conn
        lastVersion = nil
        return conn
    }

    func snapshot(_ selection: BoardSelection) throws -> ProjectSnapshot {
        guard let conn = try openReader() else { return .empty }
        let version = try conn.scalarInt("PRAGMA data_version") ?? 0
        if lastSelection == selection, lastVersion == version, let lastSnapshot {
            return lastSnapshot
        }
        let snap = try makeStore().readSnapshot(conn, selection: selection)
        lastSelection = selection
        lastVersion = version
        lastSnapshot = snap
        return snap
    }

    func taskBody(_ id: String) throws -> String {
        guard let conn = try openReader() else {
            throw BoardError(message: "The board database has not been initialized yet.")
        }
        return try makeStore().taskBody(conn, id: id)
    }

    func latestReport(_ id: String) throws -> String {
        guard let conn = try openReader() else {
            throw BoardError(message: "The board database has not been initialized yet.")
        }
        return try makeStore().latestReport(conn, id: id)
    }

    func createStream(name: String, in project: Project) throws -> String {
        let res = try makeStore().createStream(project: project.uuid ?? project.hopKey, name: name)
        lastVersion = nil
        return (res["id"] as? String) ?? ""
    }

    func renameStream(_ streamID: String, to name: String) throws {
        _ = try makeStore().renameStream(streamID: streamID, to: name)
        lastVersion = nil
    }

    func deleteStream(_ streamID: String) throws {
        _ = try makeStore().deleteStream(streamID: streamID)
        lastVersion = nil
    }

    func clearDone(in streamID: String) throws {
        _ = try makeStore().clearDone(streamID: streamID)
        lastVersion = nil
    }

    func addTask(title: String, body: String, ready: Bool, project: Project, streamID: String?) throws {
        _ = try makeStore().createTask(
            project: project.uuid ?? project.hopKey,
            streamID: streamID,
            title: title,
            body: body,
            draft: !ready,
            author: "User"
        )
        lastVersion = nil
    }

    func moveTask(_ taskID: String, to streamID: String?, expectedProjectID: String?) throws {
        _ = try makeStore().moveTask(taskRef: taskID, toStreamSelector: streamID, expectedProjectID: expectedProjectID)
        lastVersion = nil
    }

    func editTask(_ taskID: String, title: String, body: String) throws {
        _ = try makeStore().editTask(taskRef: taskID, title: title, body: body)
        lastVersion = nil
    }

    func requestChanges(_ taskID: String, feedback: String, agent: String?) throws {
        _ = try makeStore().requestChanges(taskRef: taskID, feedback: feedback, memberID: agent)
        lastVersion = nil
    }

    func deleteTask(_ taskID: String) throws {
        _ = try makeStore().deleteTask(taskRef: taskID)
        lastVersion = nil
    }

    func setStatus(_ status: TaskStatus, for taskID: String, agent: String?) throws {
        _ = try makeStore().setStatus(taskRef: taskID, status: status.databaseValue, memberID: agent)
        lastVersion = nil
    }

    func detachWorker(_ member: PipeMember, from streamID: String) throws {
        _ = try makeStore().detachMember(streamID: streamID, memberID: member.id)
        lastVersion = nil
    }

    func detachOrchestrator(_ orchestrator: PipeOrchestrator) throws {
        _ = try makeStore().detachOrchestrator(session: orchestrator.id)
        lastVersion = nil
    }

    nonisolated func nudgePrompt(streamName: String, task: PipeTask? = nil, member: PipeMember? = nil) -> String {
        let q = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        if let task {
            switch task.status {
            case "running":
                return "Check AI Board stream \(q(streamName)): task #\(task.seq) (\(task.title)) is assigned to you. Run 'resume' and continue."
            case "queued":
                return "Check AI Board stream \(q(streamName)): task #\(task.seq) (\(task.title)) is ready in To Do. Run 'take' and work on it."
            default:
                return "Check AI Board stream \(q(streamName)) for task #\(task.seq) (\(task.title))."
            }
        }
        if let member, let seq = member.currentTaskSeq {
            return "Check AI Board stream \(q(streamName)): resume task #\(seq) in your session \(q(member.sessionName))."
        }
        return "Check AI Board stream \(q(streamName)): run 'take --wait 60' (or 'resume' if assigned) and pick up the next task."
    }
}

@MainActor
final class BoardModel: ObservableObject {
    private static let taskPageSize = 50
    private static let reportPageSize = 20
    let service: BoardService
    private let hasExplicitDatabaseOverride: Bool
    private let observers = NotificationObserverBag()

    @Published private(set) var databasePath: String
    @Published private(set) var databases: [DiscoveredDatabase] = []
    @Published private(set) var cliStatus: CLIInstallation?
    @Published private(set) var projects: [Project] = []
    @Published private(set) var project: Project?
    @Published private(set) var activeProjectUUID: String?
    @Published var pipeId: String? {
        didSet {
            if oldValue != pipeId {
                taskFilter = .all
                searchQuery = ""
                if let projectKey = project?.hopKey {
                    BoardPreferences.setLastPipe(pipeId, for: projectKey)
                }
            }
        }
    }
    @Published var taskFilter = TaskFilter.all {
        didSet {
            taskLimit = Self.taskPageSize
            expandedTask = nil
            reportLimit = Self.reportPageSize
        }
    }
    @Published var searchQuery = "" {
        didSet {
            if oldValue != searchQuery {
                taskLimit = Self.taskPageSize
            }
        }
    }
    @Published private(set) var expandedTask: String?
    @Published private var taskLimit = taskPageSize
    @Published private var reportLimit = reportPageSize
    @Published private(set) var snapshot: ProjectSnapshot?
    @Published private(set) var catalogError: String?
    @Published private(set) var refreshError: String?
    @Published private(set) var loadingProjects = true

    init() {
        let explicit = AIBoardPaths.explicitTasksDBFromArguments()?.path
        hasExplicitDatabaseOverride = explicit != nil
        let defaultPath = AIBoardPaths().boardDB.path
        let saved = BoardPreferences.selectedDatabase.map { AIBoardPaths.standardize($0).path }
        let chosen: String
        if let explicit {
            chosen = explicit
        } else if let saved, saved == defaultPath || (FileManager.default.fileExists(atPath: saved) && PipeStore.probeDatabase(at: saved) != nil) {
            chosen = saved
        } else {
            chosen = defaultPath
            BoardPreferences.selectedDatabase = defaultPath
        }
        databasePath = chosen
        service = BoardService(initialDatabase: chosen)

        observers.addDistributed(name: AIBoardIPC.boardChangedNotificationName) { [weak self] _ in
            Task { @MainActor in
                await self?.refresh()
            }
        }
    }

    var activeDatabase: DiscoveredDatabase? {
        databases.first { $0.path == databasePath }
    }

    /// Persistent UUIDv7 primary key of the currently selected project (auto-registered on open).
    var projectUUID: String? {
        snapshot?.projectId ?? activeProjectUUID ?? project?.uuid
    }

    var pipe: ProjectPipe? { snapshot?.pipes.first { $0.id == pipeId } }
    var detail: PipeDetail? { snapshot?.detail.flatMap { $0.id == pipeId ? $0 : nil } }
    var projectTasks: ProjectTaskDetail? { snapshot?.projectTasks }
    var selection: BoardSelection {
        BoardSelection(project: project?.hopKey, pipe: pipeId, filter: taskFilter, search: searchQuery,
                       taskLimit: taskLimit, expandedTask: expandedTask, reportLimit: reportLimit)
    }

    var projectsWithPipes: [Project] {
        let activity = snapshot?.activity ?? [:]
        return projects.filter { activity[$0.hopKey]?.hasActivity == true }.sorted { lhs, rhs in
            let la = activity[lhs.hopKey], ra = activity[rhs.hopKey]
            let lAtt = la?.attentionCount ?? 0, rAtt = ra?.attentionCount ?? 0
            if lAtt != rAtt { return lAtt > rAtt }
            let lAct = la?.activeCount ?? 0, rAct = ra?.activeCount ?? 0
            if lAct != rAct { return lAct > rAct }
            let lUn = la?.unassigned ?? 0, rUn = ra?.unassigned ?? 0
            if lUn != rUn { return lUn > rUn }
            if lhs.scope != rhs.scope { return lhs.scope < rhs.scope }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    func loadProjects() async {
        loadingProjects = true
        defer { loadingProjects = false }
        let result = await service.projects()
        projects = result.projects
        catalogError = result.hopError
        if let current = project {
            self.project = projects.first { $0.hopKey == current.hopKey }
            if let matched = self.project {
                if let uuid = matched.uuid { activeProjectUUID = uuid }
            } else {
                pipeId = nil
                activeProjectUUID = nil
            }
        }
        await refreshEnvironment()
    }

    func refreshEnvironment() async {
        let foundDBs = await service.discoverDatabases(projects: projects, savedCustom: BoardPreferences.customDatabases)
        let cli = await service.discoverCLI()
        databases = foundDBs
        cliStatus = cli
    }

    func selectDatabase(_ path: String, rememberCustom: Bool = false) async {
        let normalized = AIBoardPaths.standardize(path).path
        if rememberCustom {
            var list = BoardPreferences.customDatabases
            if !list.contains(normalized) {
                list.append(normalized)
                BoardPreferences.customDatabases = list
            }
        }
        if !hasExplicitDatabaseOverride {
            BoardPreferences.selectedDatabase = normalized
        }
        BoardNotifier.shared.reset()
        await service.selectDatabase(normalized)
        databasePath = normalized
        project = nil
        activeProjectUUID = nil
        snapshot = nil
        pipeId = nil
        expandedTask = nil
        refreshError = nil
        await loadProjects()
        await refresh()
    }

    func linkCLI() async throws -> String {
        let linked = try await service.linkCLI()
        await refreshEnvironment()
        return linked
    }

    func importLegacyDatabases() async throws -> String {
        let res = try await service.importLegacy()
        let imported = res.imported
        let skipped = res.skipped
        await refreshEnvironment()
        await refresh()
        if imported.isEmpty {
            return skipped.isEmpty ? "No legacy tactical database found in ~/.toolbelt/ai-board." : "Already present: \(skipped.joined(separator: ", "))"
        }
        return "Imported \(imported.joined(separator: ", ")) into ~/.ai-board"
    }

    func goHome() {
        project = nil
        activeProjectUUID = nil
        pipeId = nil
        expandedTask = nil
        searchQuery = ""
        taskFilter = .all
        refreshError = nil
    }

    func select(_ project: Project, preferredPipe: String? = nil) {
        if self.project?.hopKey == project.hopKey {
            if pipeId != preferredPipe { pipeId = preferredPipe }
            if projectUUID == nil {
                Task { await ensureActiveProjectUUID(project) }
            }
            return
        }
        snapshot = nil
        refreshError = nil
        expandedTask = nil
        self.project = project
        activeProjectUUID = project.uuid
        pipeId = preferredPipe
        Task { await ensureActiveProjectUUID(project) }
    }

    private func ensureActiveProjectUUID(_ target: Project) async {
        do {
            let uuid = try await service.ensureProject(target)
            guard self.project?.hopKey == target.hopKey else { return }
            activeProjectUUID = uuid
            await refresh()
        } catch {
            guard self.project?.hopKey == target.hopKey else { return }
            refreshError = error.localizedDescription
        }
    }

    func selectProjectInbox() {
        pipeId = nil
        expandedTask = nil
    }

    func jumpTo(_ item: AttentionItem) {
        if let targetProject = projects.first(where: { $0.hopKey == item.project }) {
            select(targetProject, preferredPipe: item.pipeId)
            taskFilter = .all
            searchQuery = ""
            expandedTask = item.id
            reportLimit = Self.reportPageSize
        }
    }

    func focusTask(_ taskId: String) {
        taskFilter = .all
        searchQuery = ""
        expandedTask = taskId
        reportLimit = Self.reportPageSize
    }

    func refresh() async {
        let selection = self.selection
        do {
            let result = try await service.snapshot(selection)
            guard !Task.isCancelled, self.selection == selection else { return }
            if snapshot != result { snapshot = result }
            if let pid = result.projectId { activeProjectUUID = pid }
            BoardNotifier.shared.observe(result.attention)
            if let selectedPipe = selection.pipe, !result.pipes.contains(where: { $0.id == selectedPipe }) {
                pipeId = nil
            }
            if refreshError != nil { refreshError = nil }
        } catch {
            guard !Task.isCancelled, self.selection == selection else { return }
            if refreshError != error.localizedDescription { refreshError = error.localizedDescription }
        }
    }

    func toggleTask(_ id: String) {
        expandedTask = expandedTask == id ? nil : id
        reportLimit = Self.reportPageSize
    }

    func showMoreTasks() { taskLimit += Self.taskPageSize }
    func showEarlierReports() { reportLimit += Self.reportPageSize }

    func create(_ name: String, in project: Project) async throws {
        let id = try await service.createStream(name: name, in: project)
        if self.project?.hopKey == project.hopKey { pipeId = id }
        await refresh()
    }

    func renamePipe(_ pipe: ProjectPipe, to name: String) async throws {
        try await service.renameStream(pipe.id, to: name)
        await refresh()
    }

    func deletePipe(_ pipe: ProjectPipe) async throws {
        try await service.deleteStream(pipe.id)
        if pipeId == pipe.id { pipeId = nil }
        await refresh()
    }

    func clearDone(in pipe: ProjectPipe) async throws {
        try await service.clearDone(in: pipe.id)
        await refresh()
    }

    func addTask(_ title: String, body: String, ready: Bool, in project: Project, pipeID: String?) async throws {
        try await service.addTask(title: title, body: body, ready: ready, project: project, streamID: pipeID)
        await refresh()
    }

    func moveTask(_ task: PipeTask, to pipeID: String?, in project: Project) async throws {
        try await service.moveTask(task.id, to: pipeID, expectedProjectID: task.projectId ?? projectUUID)
        if expandedTask == task.id && self.pipeId != nil && self.pipeId != pipeID {
            expandedTask = nil
        }
        await refresh()
    }

    func editTask(_ task: PipeTask, title: String, body: String) async throws {
        try await service.editTask(task.id, title: title, body: body)
        await refresh()
    }

    func requestChanges(_ task: PipeTask, feedback: String, agent: String?) async throws {
        try await service.requestChanges(task.id, feedback: feedback, agent: agent)
        await refresh()
    }

    func deleteTask(_ task: PipeTask) async throws {
        try await service.deleteTask(task.id)
        if expandedTask == task.id { expandedTask = nil }
        await refresh()
    }

    func setStatus(_ status: TaskStatus, for task: PipeTask, agent: String?) async throws {
        try await service.setStatus(status, for: task.id, agent: agent)
        await refresh()
    }

    func detach(_ member: PipeMember, from pipeId: String) async throws {
        try await service.detachWorker(member, from: pipeId)
        await refresh()
    }

    func detachOrchestrator(_ orchestrator: PipeOrchestrator) async throws {
        try await service.detachOrchestrator(orchestrator)
        await refresh()
    }
}
