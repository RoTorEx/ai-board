import AppKit
import Foundation
import UserNotifications

enum BoardPreferences {
    private static let defaults = UserDefaults.standard
    private static let lastPipesKey = "aiboard.lastPipes"
    private static let lastVendorKey = "aiboard.lastVendor"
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

    static var lastVendor: String {
        get { defaults.string(forKey: lastVendorKey) ?? "Codex" }
        set { defaults.set(newValue, forKey: lastVendorKey) }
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
            content.body = "#\(item.id) \(item.title)"
            content.sound = .default
            let request = UNNotificationRequest(identifier: "aiboard-\(item.id)-\(item.status)",
                                                content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request)
        }
    }
}

@MainActor
final class BoardModel: ObservableObject {
    private static let taskPageSize = 50
    private static let reportPageSize = 20
    let client: BoardClient
    private let hasExplicitDatabaseOverride: Bool
    @Published private(set) var databasePath: String
    @Published private(set) var databases: [DiscoveredDatabase] = []
    @Published private(set) var cliStatus: CLIInstallation?
    @Published private(set) var projects: [Project] = []
    @Published private(set) var project: Project?
    @Published var pipeId: String? {
        didSet {
            if oldValue != pipeId {
                taskFilter = .all
                searchQuery = ""
                if let projectId = project?.id {
                    BoardPreferences.setLastPipe(pipeId, for: projectId)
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
    @Published private(set) var expandedTask: Int?
    @Published private var taskLimit = taskPageSize
    @Published private var reportLimit = reportPageSize
    @Published private(set) var snapshot: ProjectSnapshot?
    @Published private(set) var catalogError: String?
    @Published private(set) var refreshError: String?
    @Published private(set) var loadingProjects = true

    init() {
        let explicit = BoardEnvironment.explicitDatabaseOverride()
        hasExplicitDatabaseOverride = explicit != nil
        let defaultPath = BoardEnvironment.defaultDatabasePath()
        let saved = BoardPreferences.selectedDatabase.map(BoardEnvironment.standardized)
        let chosen: String
        if let explicit {
            chosen = explicit
        } else if let saved, saved == defaultPath || FileManager.default.fileExists(atPath: saved) {
            chosen = saved
        } else {
            chosen = defaultPath
        }
        databasePath = chosen
        client = BoardClient(initialDatabase: chosen)
    }

    var activeDatabase: DiscoveredDatabase? {
        databases.first { $0.path == databasePath }
    }

    var pipe: ProjectPipe? { snapshot?.pipes.first { $0.id == pipeId } }
    var detail: PipeDetail? { snapshot?.detail.flatMap { $0.id == pipeId ? $0 : nil } }
    var selection: BoardSelection {
        BoardSelection(project: project?.id, pipe: pipeId, filter: taskFilter, search: searchQuery,
                       taskLimit: taskLimit, expandedTask: expandedTask, reportLimit: reportLimit)
    }

    var projectsWithPipes: [Project] {
        let activity = snapshot?.activity ?? [:]
        return projects.filter { (activity[$0.id]?.pipes ?? 0) > 0 }.sorted { lhs, rhs in
            let la = activity[lhs.id]
            let ra = activity[rhs.id]
            let lAtt = la?.attentionCount ?? 0
            let rAtt = ra?.attentionCount ?? 0
            if lAtt != rAtt { return lAtt > rAtt }
            let lAct = la?.activeCount ?? 0
            let rAct = ra?.activeCount ?? 0
            if lAct != rAct { return lAct > rAct }
            if lhs.scope != rhs.scope { return lhs.scope < rhs.scope }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    func loadProjects() async {
        loadingProjects = true
        defer { loadingProjects = false }
        do {
            let result = try await client.read(ProjectCatalog.self, ["projects"])
            projects = result.projects
            catalogError = result.hopError
            if let current = project {
                self.project = projects.first { $0.id == current.id }
                if self.project == nil {
                    pipeId = nil
                }
            }
        } catch {
            catalogError = error.localizedDescription
        }
        await refreshEnvironment()
    }

    func refreshEnvironment() async {
        let currentProjects = projects
        let custom = BoardPreferences.customDatabases
        let foundDBs = await client.discoverDatabases(projects: currentProjects, savedCustom: custom)
        let cli = await client.discoverCLI()
        databases = foundDBs
        cliStatus = cli
    }

    func selectDatabase(_ path: String, rememberCustom: Bool = false) async {
        let normalized = BoardEnvironment.standardized(path)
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
        await client.selectDatabase(normalized)
        databasePath = normalized
        project = nil
        snapshot = nil
        pipeId = nil
        expandedTask = nil
        refreshError = nil
        await loadProjects()
        await refresh()
    }

    func goHome() {
        project = nil
        pipeId = nil
        expandedTask = nil
        searchQuery = ""
        taskFilter = .all
        refreshError = nil
    }

    func installCLI(toToolbelt: Bool) async throws -> String {
        let installed = try await client.installCLI(toToolbelt: toToolbelt)
        await refreshEnvironment()
        return installed
    }

    func select(_ project: Project, preferredPipe: String? = nil) {
        if self.project?.id == project.id {
            if let preferredPipe, pipeId != preferredPipe {
                pipeId = preferredPipe
            }
            return
        }
        snapshot = nil
        refreshError = nil
        self.project = project
        pipeId = preferredPipe ?? BoardPreferences.lastPipe(for: project.id)
    }

    func jumpTo(_ item: AttentionItem) {
        if let targetProject = projects.first(where: { $0.id == item.project }) {
            select(targetProject, preferredPipe: item.pipeId)
            taskFilter = .all
            searchQuery = ""
            expandedTask = item.id
            reportLimit = Self.reportPageSize
        }
    }

    func focusTask(_ taskId: Int) {
        taskFilter = .all
        searchQuery = ""
        expandedTask = taskId
        reportLimit = Self.reportPageSize
    }

    func refresh() async {
        let selection = self.selection
        do {
            let result = try await client.snapshot(selection)
            guard !Task.isCancelled, self.selection == selection else { return }
            if snapshot != result { snapshot = result }
            BoardNotifier.shared.observe(result.attention)
            if selection.project != nil, pipe == nil, pipeId != result.pipes.first?.id {
                pipeId = result.pipes.first?.id
            }
            if refreshError != nil { refreshError = nil }
        } catch {
            guard !Task.isCancelled, self.selection == selection else { return }
            if refreshError != error.localizedDescription { refreshError = error.localizedDescription }
        }
    }

    func toggleTask(_ id: Int) {
        expandedTask = expandedTask == id ? nil : id
        reportLimit = Self.reportPageSize
    }

    func showMoreTasks() { taskLimit += Self.taskPageSize }

    func showEarlierReports() { reportLimit += Self.reportPageSize }

    func create(_ name: String, in project: Project) async throws {
        let created = try await client.read(CreatedPipe.self, ["create", "--", project.id, name])
        if self.project?.id == project.id { pipeId = created.id }
        await refresh()
    }

    func renamePipe(_ pipe: ProjectPipe, to name: String) async throws {
        _ = try await client.run(["rename", "--", pipe.id, name])
        await refresh()
    }

    func deletePipe(_ pipe: ProjectPipe) async throws {
        _ = try await client.run(["delete", pipe.id])
        if pipeId == pipe.id { pipeId = nil }
        await refresh()
    }

    func clearDone(in pipe: ProjectPipe) async throws {
        _ = try await client.run(["clear-done", pipe.id])
        await refresh()
    }

    func addTask(_ title: String, body: String, ready: Bool, to pipe: ProjectPipe) async throws {
        var args = ["enqueue", "--file", "-"]
        if !ready { args.append("--draft") }
        _ = try await client.run(args + ["--", pipe.id, title], input: body)
        await refresh()
    }

    func editTask(_ task: PipeTask, title: String, body: String, in pipe: ProjectPipe) async throws {
        _ = try await client.run(["edit-task", "--file", "-", "--", pipe.id, String(task.id), title], input: body)
        await refresh()
    }

    func requestChanges(_ task: PipeTask, feedback: String, in pipe: ProjectPipe, agent: String?) async throws {
        var args = ["request-changes", "--file", "-"]
        if let agent { args += ["--agent", agent] }
        _ = try await client.run(args + ["--", pipe.id, String(task.id)], input: feedback)
        await refresh()
    }

    func deleteTask(_ task: PipeTask, in pipe: ProjectPipe) async throws {
        _ = try await client.run(["delete-task", pipe.id, String(task.id)])
        if expandedTask == task.id { expandedTask = nil }
        await refresh()
    }

    func setStatus(_ status: TaskStatus, for task: PipeTask, in pipe: ProjectPipe, agent: String?) async throws {
        var args = ["set-status", pipe.id, String(task.id), status.rawValue]
        if let agent { args += ["--agent", agent] }
        _ = try await client.run(args)
        await refresh()
    }

    func detach(_ member: PipeMember?, from pipe: ProjectPipe) async throws {
        let args = member.map { ["detach-agent", pipe.id, $0.id] } ?? ["replace-worker", pipe.id]
        _ = try await client.run(args)
        await refresh()
    }

    func detachOrchestrator(_ orchestrator: PipeOrchestrator) async throws {
        _ = try await client.run(["detach-orchestrator", orchestrator.id])
        await refresh()
    }
}
