import AppKit
import SwiftUI
import UserNotifications

private enum BoardPreferences {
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
private final class BoardNotifier {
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

    var preferredCLIForPrompts: String? {
        guard let cliStatus, cliStatus.isCurrent else { return nil }
        return cliStatus.installedPath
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

@MainActor
struct BoardView: View {
    @StateObject private var model = BoardModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var choosingProject = false
    @State private var choosingDatabase = false
    @State private var showingSettings = false
    @State private var agentsExpanded = true
    @State private var form: BoardForm?
    @State private var reviewTarget: ReviewTarget?
    @State private var pendingDelete: DeleteConfirmation?
    @State private var toastMessage: String?
    @State private var actionError: String?
    @FocusState private var searchFocused: Bool

    var body: some View {
        ZStack(alignment: .bottom) {
            HStack(spacing: 0) {
                sidebar.frame(width: 244)
                Divider()
                board.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let toastMessage {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(toastMessage).font(.callout.weight(.medium))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.quaternary))
                .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: toastMessage)
        .frame(minWidth: 820, minHeight: 500)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    choosingProject.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "square.grid.2x2")
                        if let total = totalAttentionCount, total > 0 {
                            Text("\(total)")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.red.opacity(0.18), in: Capsule())
                                .foregroundStyle(.red)
                        }
                    }
                }
                .keyboardShortcut("p", modifiers: .command)
                .accessibilityLabel("Browse Hop Projects")
                .help("Browse all Hop projects (⌘P)")
                .popover(isPresented: $choosingProject, arrowEdge: .bottom) {
                    ProjectPicker(projects: model.projects,
                                  activity: model.snapshot?.activity ?? [:],
                                  selection: model.project?.id,
                                  loading: model.loadingProjects,
                                  error: model.catalogError) { project in
                        model.select(project)
                        choosingProject = false
                    } reload: {
                        Task { await model.loadProjects() }
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                if let project = model.project {
                    Button {
                        copy(project.id, label: "Copied project ID: \(project.id)")
                    } label: {
                        Label("Copy Project ID", systemImage: "doc.on.doc")
                    }
                    .help("Copy Hop project key (\(project.id)) for board-orchestrator")
                }
            }
        }
        .background {
            Button("") { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .hidden()
        }
        .task {
            BoardNotifier.shared.prepare()
            await model.loadProjects()
        }
        .task(id: RefreshSelection(database: model.databasePath, selection: model.selection, visible: scenePhase != .background)) {
            guard scenePhase != .background else { return }
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .sheet(item: $form) { form in
            EditorSheet(form: form) { title, body, ready in
                switch form {
                case .pipe(let project):
                    try await model.create(title, in: project)
                    showToast("Created pipe \(title)")
                case .renamePipe(let pipe):
                    try await model.renamePipe(pipe, to: title)
                    showToast("Renamed pipe to \(title)")
                case .task(let pipe):
                    try await model.addTask(title, body: body, ready: ready, to: pipe)
                    if model.taskFilter != .all { model.taskFilter = .all }
                    showToast(ready ? "Task added to To Do" : "Draft saved")
                case .editTask(let pipe, let task, _):
                    try await model.editTask(task, title: title, body: body, in: pipe)
                    showToast("Updated task #\(task.id)")
                }
            }
        }
        .sheet(item: $reviewTarget) { target in
            RequestChangesSheet(target: target) { feedback, agentId in
                try await model.requestChanges(target.task, feedback: feedback, in: target.pipe, agent: agentId)
                showToast(agentId == nil ? "Sent #\(target.task.id) back to To Do" : "Reassigned #\(target.task.id) with feedback")
            }
        }
        .alert("AI Board", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK") { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
        .confirmationDialog(pendingDelete?.title ?? "",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            if let confirmation = pendingDelete {
                Button(confirmation.confirmLabel, role: .destructive) {
                    runDelete(confirmation)
                }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            }
        } message: {
            Text(pendingDelete?.message ?? "")
        }
    }

    private var totalAttentionCount: Int? {
        model.snapshot?.attention.count
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            if let project = model.project {
                projectPipesSidebar(project)
            } else {
                projectsHomeSidebar
            }
            Divider()
            Button {
                choosingDatabase.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "cylinder.split.1x2").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.activeDatabase.map { "\($0.source) · \($0.label)" }
                             ?? URL(fileURLWithPath: model.databasePath).lastPathComponent)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Text(model.databases.count > 1 ? "\(model.databases.count) boards found" : "Active database")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $choosingDatabase, arrowEdge: .trailing) {
                DatabaseSwitcherView(
                    databases: model.databases,
                    currentPath: model.databasePath,
                    select: { path in
                        choosingDatabase = false
                        Task { await model.selectDatabase(path) }
                    },
                    rescan: { Task { await model.refreshEnvironment() } },
                    chooseFile: {
                        choosingDatabase = false
                        openDatabasePicker()
                    }
                )
                .padding(12)
                .frame(width: 340)
                .task { await model.refreshEnvironment() }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            Divider()
            Button {
                showingSettings.toggle()
            } label: {
                HStack {
                    Label("Settings", systemImage: "gearshape")
                    Spacer()
                    if let cli = model.cliStatus, !cli.isCurrent {
                        Circle().fill(.orange).frame(width: 6, height: 6)
                            .help("CLI needs install or update")
                    }
                }
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(",", modifiers: .command)
            .popover(isPresented: $showingSettings, arrowEdge: .trailing) {
                BoardSettings(updater: .shared, model: model)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(.regularMaterial)
    }

    private var projectsHomeSidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Projects").font(.headline)
                Spacer()
                Button {
                    choosingProject = true
                } label: {
                    Label("Open Hop Project", systemImage: "plus").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Open or add a Hop project (⌘P)")
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            if model.projectsWithPipes.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No projects with pipes yet.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Choose Hop Project…") { choosingProject = true }
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                List {
                    ForEach(model.projectsWithPipes) { project in
                        let summary = model.snapshot?.activity[project.id]
                        Button {
                            model.select(project)
                        } label: {
                            sidebarProjectRow(project, summary: summary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.sidebar)
            }
        }
    }

    private func projectPipesSidebar(_ project: Project) -> some View {
        let otherAttention = (model.snapshot?.attention ?? []).filter { $0.project != project.id }.count
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    model.goHome()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").font(.caption.weight(.semibold))
                        Text("Projects").font(.callout.weight(.medium))
                        if otherAttention > 0 {
                            miniCountBadge("\(otherAttention)", color: .orange)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .keyboardShortcut("[", modifiers: .command)
                .help("Back to Projects (⌘[)")
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 4)

            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(project.name).font(.headline).lineLimit(1)
                    Text(project.available ? project.scope.capitalized : "Unavailable")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    form = .pipe(project)
                } label: {
                    Label("New Pipe", systemImage: "plus").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .help("New Pipe (⇧⌘N)")
                .disabled(!project.available)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
            Divider()
            List(selection: $model.pipeId) {
                ForEach(model.snapshot?.pipes ?? []) { pipe in
                    sidebarPipeRow(pipe)
                        .tag(pipe.id)
                        .contextMenu {
                            Button("Copy Pipe ID") {
                                copy(pipe.id, label: "Copied Pipe ID: \(pipe.id)")
                            }
                            Button("Rename Pipe…") { form = .renamePipe(pipe) }
                            if pipe.done > 0 {
                                Divider()
                                Button("Clear Done Tasks (\(pipe.done))…", role: .destructive) {
                                    pendingDelete = .clearDone(pipe)
                                }
                            }
                            Divider()
                            Button("Delete Pipe…", role: .destructive) {
                                pendingDelete = .pipe(pipe)
                            }
                            .disabled(pipe.running > 0)
                        }
                }
            }
            .listStyle(.sidebar)
        }
    }

    private func sidebarProjectRow(_ project: Project, summary: ProjectActivity?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(projectIndicatorColor(summary))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(project.name).fontWeight(.medium).lineLimit(1)
                Spacer(minLength: 4)
                if let rev = summary?.waitingReview, rev > 0 {
                    miniCountBadge("\(rev)", color: .purple)
                }
                if let blk = summary?.blocked, blk > 0 {
                    miniCountBadge("\(blk)", color: .red)
                }
            }
            Text(projectSummaryLine(summary))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func projectIndicatorColor(_ summary: ProjectActivity?) -> Color {
        guard let summary else { return .secondary.opacity(0.4) }
        if summary.blocked > 0 { return .red }
        if summary.waitingReview > 0 { return .purple }
        if summary.running > 0 { return .blue }
        if summary.queued > 0 { return .orange }
        return .green.opacity(0.6)
    }

    private func projectSummaryLine(_ summary: ProjectActivity?) -> String {
        guard let summary else { return "0 pipes" }
        var parts = ["\(summary.pipes) \(summary.pipes == 1 ? "pipe" : "pipes")"]
        if summary.running > 0 { parts.append("\(summary.running) running") }
        if summary.queued > 0 { parts.append("\(summary.queued) to do") }
        if summary.drafts > 0 && summary.running == 0 && summary.queued == 0 {
            parts.append("\(summary.drafts) drafts")
        }
        return parts.joined(separator: " · ")
    }

    private func sidebarPipeRow(_ pipe: ProjectPipe) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(pipeIndicatorColor(pipe))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(pipe.name).fontWeight(.medium).lineLimit(1)
                Spacer(minLength: 4)
                if pipe.waitingReview > 0 {
                    miniCountBadge("\(pipe.waitingReview)", color: .purple)
                }
                if pipe.blocked > 0 {
                    miniCountBadge("\(pipe.blocked)", color: .red)
                }
            }
            Text(pipe.sidebarSummary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 3)
    }

    private func pipeIndicatorColor(_ pipe: ProjectPipe) -> Color {
        switch pipe.attentionKind {
        case .blocked: return .red
        case .review: return .purple
        case .nudge: return .orange
        case nil:
            if pipe.running > 0 { return .blue }
            if pipe.waiting { return .green }
            return pipe.attachedAt == nil ? .secondary.opacity(0.4) : .green.opacity(0.55)
        }
    }

    private func miniCountBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    @ViewBuilder
    private var board: some View {
        if let error = model.refreshError {
            VStack(spacing: 12) {
                Placeholder(title: "Board Unavailable", icon: "exclamationmark.triangle", message: error)
                Button("Retry") { Task { await model.refresh() } }
            }
        } else if let project = model.project, let pipe = model.pipe, let detail = model.detail {
            VStack(spacing: 0) {
                pipeHeader(pipe, detail: detail, project: project)
                Divider()
                agentRoster(pipe, orchestrators: detail.orchestrators, members: detail.members)
                tasksColumn(pipe, detail: detail)
            }
        } else if model.project == nil {
            projectsHomeBoard
        } else if model.snapshot?.pipes.isEmpty == true {
            VStack(spacing: 0) {
                Placeholder(title: "No Pipes Yet", icon: "tray",
                            message: model.project?.available == true ? "Create a pipe for your first worker track." : "This Hop project is unavailable.")
                if let project = model.project, project.available {
                    Button("New Pipe") { form = .pipe(project) }
                        .controlSize(.large)
                }
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private var projectsHomeBoard: some View {
        let activities = Array((model.snapshot?.activity ?? [:]).values)
        let attention = model.snapshot?.attention ?? []
        let totalProjects = activities.filter { $0.pipes > 0 }.count
        let totalPipes = activities.reduce(0) { $0 + $1.pipes }
        let totalRunning = activities.reduce(0) { $0 + $1.running }
        let totalQueued = activities.reduce(0) { $0 + $1.queued }
        let totalReview = activities.reduce(0) { $0 + $1.waitingReview }
        let totalBlocked = activities.reduce(0) { $0 + $1.blocked }

        return VStack(spacing: 0) {
            HStack(spacing: 14) {
                overviewStat("Projects", value: totalProjects, accent: .primary)
                overviewStat("Pipes", value: totalPipes, accent: .secondary)
                overviewStat("Running", value: totalRunning, accent: .blue)
                overviewStat("To Do", value: totalQueued, accent: .orange)
                overviewStat("Review", value: totalReview, accent: .purple)
                overviewStat("Blocked", value: totalBlocked, accent: .red)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            Divider()

            if !attention.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Image(systemName: "bell.badge.fill").foregroundStyle(.orange)
                            Text("Needs Attention (\(attention.count))").font(.headline)
                        }
                        VStack(spacing: 6) {
                            ForEach(attention) { item in
                                let isBlocked = item.status == "blocked"
                                let accent: Color = isBlocked ? .red : .purple
                                Button {
                                    model.jumpTo(item)
                                } label: {
                                    HStack(spacing: 10) {
                                        Text(isBlocked ? "Blocked" : "Review")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(accent.opacity(0.16), in: Capsule())
                                            .foregroundStyle(accent)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("#\(item.id) \(item.title)")
                                                .font(.callout.weight(.semibold))
                                                .lineLimit(1)
                                            Text("\(item.project.split(separator: "/").last.map(String.init) ?? item.project) · \(item.pipeName)")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                                    .overlay(alignment: .leading) {
                                        RoundedRectangle(cornerRadius: 2)
                                            .fill(accent.opacity(0.85))
                                            .frame(width: 3)
                                            .padding(.vertical, 5)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(18)
                }
            } else if totalProjects == 0 {
                VStack(spacing: 0) {
                    Placeholder(title: "No Active Projects Yet", icon: "square.grid.2x2",
                                message: model.catalogError ?? "Click + in the sidebar or press ⌘P to open a Hop project.")
                    Button("Open Hop Project") { choosingProject = true }
                        .controlSize(.large)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Placeholder(title: "All Clear", icon: "checkmark.circle",
                            message: "Nothing is blocked or waiting for review.\nSelect a project on the left to open its pipes.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func overviewStat(_ label: String, value: Int, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(value)")
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(value > 0 ? accent : .secondary)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
    }

    private func pipeHeader(_ pipe: ProjectPipe, detail: PipeDetail, project: Project) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(pipe.name).font(.title2.weight(.semibold))
                    Text(pipe.id)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                        .textSelection(.enabled)
                }
                Text(pipe.status).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                copy(pipe.id, label: "Copied Pipe ID: \(pipe.id)")
            } label: {
                Label("Copy Pipe ID", systemImage: "doc.on.doc")
            }
            .help("Copy Pipe ID to attach board-worker or board-orchestrator")
            Button {
                form = .task(pipe)
            } label: {
                Label("New Task", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut("n", modifiers: .command)
            .help("Create a new task (⌘N)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private func agentRoster(_ pipe: ProjectPipe, orchestrators: [PipeOrchestrator], members: [PipeMember]) -> some View {
        let workerCount = members.isEmpty ? (pipe.attachedAt != nil ? 1 : 0) : members.count
        let busyCount = members.isEmpty ? (pipe.running > 0 ? 1 : 0) : members.filter(\.busy).count
        let waitingCount = members.isEmpty ? (pipe.waiting ? 1 : 0) : members.filter(\.waiting).count
        let rosterTitle = rosterSummaryTitle(orchestrators: orchestrators.count, workers: workerCount,
                                             busy: busyCount, waiting: waitingCount)
        DisclosureGroup(rosterTitle, isExpanded: $agentsExpanded) {
            if orchestrators.isEmpty && workerCount == 0 {
                HStack(spacing: 6) {
                    Text("No orchestrators or workers connected yet. Copy Pipe ID or Project ID to attach.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.top, 4)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    if !orchestrators.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Orchestrators (\(orchestrators.count))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(orchestrators) { orchestrator in
                                orchestratorRow(orchestrator)
                            }
                        }
                    }
                    if workerCount > 0 {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Workers (\(workerCount))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            if members.isEmpty {
                                legacyAgentRow(pipe)
                            } else {
                                ForEach(members) { member in
                                    namedAgentRow(member, in: pipe)
                                }
                            }
                        }
                    }
                }
                .padding(.top, 6)
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 9)
        Divider()
    }

    private func rosterSummaryTitle(orchestrators: Int, workers: Int, busy: Int, waiting: Int) -> String {
        var bits: [String] = []
        if orchestrators > 0 { bits.append("\(orchestrators) \(orchestrators == 1 ? "orchestrator" : "orchestrators")") }
        if workers > 0 { bits.append("\(workers) \(workers == 1 ? "worker" : "workers")") }
        if busy > 0 { bits.append("\(busy) working") }
        if waiting > 0 { bits.append("\(waiting) waiting") }
        return bits.isEmpty ? "Orchestrators & Workers (0)" : "Orchestrators & Workers · \(bits.joined(separator: " · "))"
    }

    private func orchestratorRow(_ orchestrator: PipeOrchestrator) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "person.2.wave.2")
                .font(.caption)
                .foregroundStyle(.purple)
            Text("\(orchestrator.vendor) · \(orchestrator.sessionName)").fontWeight(.medium)
            Text(orchestrator.sessionId).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Text(orchestrator.isProjectScoped ? "Project" : "Pipe")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Color.purple.opacity(0.15), in: Capsule())
                .foregroundStyle(.purple)
            if orchestrator.authoredTasks > 0 {
                Text("\(orchestrator.authoredTasks) \(orchestrator.authoredTasks == 1 ? "task" : "tasks")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Detach") { detachOrchestrator(orchestrator) }
                .help("Detach this orchestrator session")
        }
        .font(.callout)
        .controlSize(.small)
    }

    private func legacyAgentRow(_ pipe: ProjectPipe) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(pipe.running > 0 ? Color.blue : (pipe.waiting ? Color.green : Color.secondary.opacity(0.5)))
                .frame(width: 7, height: 7)
            Text("Classic worker").fontWeight(.medium)
            Text(pipe.running > 0 ? "Working" : (pipe.waiting ? "Waiting for work" : "Idle"))
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Detach") { detach(nil, from: pipe) }
                .disabled(pipe.running > 0)
                .help(pipe.running > 0 ? "Resolve the in-progress task before detaching" : "Detach this worker from the pipe")
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.top, 5)
    }

    private func namedAgentRow(_ member: PipeMember, in pipe: ProjectPipe) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Circle()
                    .fill(member.busy ? Color.blue : (member.waiting ? Color.green : Color.secondary.opacity(0.5)))
                    .frame(width: 7, height: 7)
                Text("\(member.vendor) · \(member.sessionName)").fontWeight(.medium)
                Text(member.sessionId).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text(member.busy ? "Working" : (member.waiting ? "Waiting" : "Idle"))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background((member.busy ? Color.blue : (member.waiting ? Color.green : Color.secondary)).opacity(0.15),
                                in: Capsule())
                    .foregroundStyle(member.busy ? .blue : (member.waiting ? .green : .secondary))
                Spacer()
                Button("Detach") { detach(member, from: pipe) }
                    .disabled(member.busy)
                    .help(member.busy ? "Resolve the in-progress task before detaching" : "Detach this session from the pipe")
            }
            if !member.tasks.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(member.tasks) { assigned in
                        let accent = statusColor(assigned.status)
                        Button {
                            model.focusTask(assigned.id)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.turn.down.right")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text("#\(assigned.id)")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(accent)
                                Text(assigned.title)
                                    .font(.caption)
                                    .lineLimit(1)
                                Text(assigned.statusLabel)
                                    .font(.caption2)
                                    .foregroundStyle(accent)
                                Spacer(minLength: 0)
                            }
                            .padding(.leading, 14)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .font(.callout)
        .controlSize(.small)
    }

    private func detach(_ member: PipeMember?, from pipe: ProjectPipe) {
        Task {
            do {
                try await model.detach(member, from: pipe)
                showToast("Worker detached")
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func detachOrchestrator(_ orchestrator: PipeOrchestrator) {
        Task {
            do {
                try await model.detachOrchestrator(orchestrator)
                showToast("Orchestrator detached")
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func tasksColumn(_ pipe: ProjectPipe, detail: PipeDetail) -> some View {
        let isMatching = detail.filter == model.taskFilter && detail.search == model.searchQuery
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("Tasks").font(.headline)
                Spacer()
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.caption)
                    TextField("Search #ID, title, brief…", text: $model.searchQuery)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .focused($searchFocused)
                        .frame(width: 190)
                    if !model.searchQuery.isEmpty {
                        Button {
                            model.searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                if pipe.done > 0 {
                    Button("Clear Done (\(pipe.done))") {
                        pendingDelete = .clearDone(pipe)
                    }
                    .controlSize(.small)
                    .help("Remove completed tasks from this pipe")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    filterChip(.all, title: "All", count: nil, accent: .primary)
                    filterChip(.needsReview, title: "Review", count: pipe.reviewCount, accent: .purple)
                    filterChip(.ready, title: "To Do", count: pipe.queued, accent: .orange)
                    filterChip(.inProgress, title: "Active", count: pipe.activeCount, accent: pipe.blocked > 0 ? .red : .blue)
                    filterChip(.drafts, title: "Drafts", count: pipe.drafts, accent: .secondary)
                    filterChip(.done, title: "Done", count: pipe.done, accent: .green)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            if detail.tasks.isEmpty && isMatching {
                Text(model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                     ? model.taskFilter.emptyLabel : "No tasks match \"\(model.searchQuery)\"")
                    .foregroundStyle(.secondary)
                    .font(.callout)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if !isMatching {
                            ProgressView().controlSize(.small).padding(.vertical, 6)
                        } else {
                            ForEach(detail.tasks) { task in
                                taskCard(task, in: pipe, members: detail.members, content: detail.expanded)
                            }
                            if detail.hasMoreTasks {
                                Button("Show More Tasks") { model.showMoreTasks() }.controlSize(.small)
                            }
                        }
                    }
                    .padding([.horizontal, .bottom], 14)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func filterChip(_ filter: TaskFilter, title: String, count: Int?, accent: Color) -> some View {
        let selected = model.taskFilter == filter
        return Button {
            model.taskFilter = filter
        } label: {
            HStack(spacing: 5) {
                Text(title).font(.caption.weight(selected ? .semibold : .regular))
                if let count, count > 0 {
                    Text("\(count)")
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(selected ? Color.white.opacity(0.22) : accent.opacity(0.16), in: Capsule())
                        .foregroundStyle(selected ? .white : accent)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(selected ? Color.accentColor : Color.secondary.opacity(0.12), in: Capsule())
            .foregroundStyle(selected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "blocked": return .red
        case "waiting_review": return .purple
        case "review": return .indigo
        case "running": return .blue
        case "queued": return .orange
        case "done": return .green
        default: return .secondary
        }
    }

    private func taskCard(_ task: PipeTask, in pipe: ProjectPipe, members: [PipeMember], content: TaskContent?) -> some View {
        let expanded = model.expandedTask == task.id
        let accent = statusColor(task.status)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button {
                    model.toggleTask(task.id)
                } label: {
                    Label(task.title, systemImage: expanded ? "chevron.down" : "chevron.right")
                        .font(.callout.weight(.semibold))
                        .multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                Spacer()
                Text(task.statusLabel)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(accent.opacity(0.16), in: Capsule())
                    .foregroundStyle(accent)
                statusMenu(task, in: pipe, members: members)
            }
            HStack(spacing: 10) {
                Text(task.detailLine).monospacedDigit()
                if let created = task.createdAt {
                    Text("Created \(created.formatted(date: .abbreviated, time: .shortened))")
                }
                if task.reportCount > 0 {
                    Text("Reports (\(task.reportCount))").foregroundStyle(.primary.opacity(0.75))
                }
                if let author = task.createdBy {
                    Text("By \(author)").lineLimit(1)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Text("Agent: \(task.agentLabel)")
                    .font(.caption)
                    .foregroundStyle(task.agent == nil ? .secondary : .primary)
                    .textSelection(.enabled)
                Spacer()
                quickActions(for: task, in: pipe, members: members)
            }

            if expanded {
                if let content, content.id == task.id {
                    Divider()
                    taskContent(content)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2)
                .fill(accent.opacity(0.85))
                .frame(width: 3)
                .padding(.vertical, 6)
        }
        .contextMenu {
            Button("Copy Task ID (#\(task.id))") {
                copy("#\(task.id)", label: "Copied #\(task.id)")
            }
            Button("Copy Brief") { copyBrief(task, in: pipe) }
            if task.reportCount > 0 {
                Button("Copy Latest Report") { copyLatestReport(task, in: pipe) }
            }
            Button("Copy Nudge") {
                copy(model.client.nudgePrompt(pipeName: pipe.name, task: task), label: "Nudge copied")
            }
            if task.isEditable {
                Divider()
                Button("Edit Task…") { openEditor(task, in: pipe) }
            }
            if task.canRequestChanges {
                Button("Request Changes…") {
                    reviewTarget = ReviewTarget(pipe: pipe, task: task, members: members)
                }
            }
            if task.status != "running" {
                Divider()
                Button("Delete Task…", role: .destructive) {
                    pendingDelete = .task(pipe, task)
                }
            }
        }
    }

    @ViewBuilder
    private func quickActions(for task: PipeTask, in pipe: ProjectPipe, members: [PipeMember]) -> some View {
        HStack(spacing: 6) {
            switch task.status {
            case "draft":
                Button("Edit") { openEditor(task, in: pipe) }
                Button("Release to To Do") {
                    changeStatus(.toDo, for: task, in: pipe, toast: "Task #\(task.id) released to To Do")
                }
                .buttonStyle(.borderedProminent)
            case "queued":
                Button("Edit") { openEditor(task, in: pipe) }
            case "waiting_review", "review":
                Button("Request Changes…") {
                    reviewTarget = ReviewTarget(pipe: pipe, task: task, members: members)
                }
                Button("Approve") {
                    changeStatus(.done, for: task, in: pipe, toast: "Task #\(task.id) approved")
                }
                .buttonStyle(.borderedProminent)
            case "blocked":
                Button("Unblock / Feedback…") {
                    reviewTarget = ReviewTarget(pipe: pipe, task: task, members: members)
                }
                .buttonStyle(.borderedProminent)
                Button("Requeue") {
                    changeStatus(.toDo, for: task, in: pipe, toast: "Task #\(task.id) requeued")
                }
            case "done":
                Button("Reopen…") {
                    reviewTarget = ReviewTarget(pipe: pipe, task: task, members: members)
                }
            default:
                EmptyView()
            }
        }
        .controlSize(.small)
    }

    @ViewBuilder
    private func taskContent(_ content: TaskContent) -> some View {
        if !content.body.isEmpty { BoardMarkdown(content.body).equatable() }
        if !content.reports.isEmpty {
            Divider()
            Text("Reports").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if content.hasEarlierReports {
                Button("Show Earlier Reports") { model.showEarlierReports() }.controlSize(.small)
            }
            ForEach(content.reports) { report in
                VStack(alignment: .leading, spacing: 4) {
                    Text(report.statusLine).font(.caption).foregroundStyle(.secondary)
                    BoardMarkdown(report.body).equatable()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 5)
            }
        }
        if content.body.isEmpty && content.reports.isEmpty {
            Text("No instructions yet").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func openEditor(_ task: PipeTask, in pipe: ProjectPipe) {
        Task {
            do {
                let body = try await model.client.taskBody(task.id, in: pipe.id)
                guard model.pipeId == pipe.id else { return }
                form = .editTask(pipe, task, body)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func copyBrief(_ task: PipeTask, in pipe: ProjectPipe) {
        Task {
            do {
                let body = try await model.client.taskBody(task.id, in: pipe.id)
                copy(body, label: "Brief copied")
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func copyLatestReport(_ task: PipeTask, in pipe: ProjectPipe) {
        Task {
            do {
                let body = try await model.client.latestReport(task.id, in: pipe.id)
                copy(body, label: "Latest report copied")
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func statusMenu(_ task: PipeTask, in pipe: ProjectPipe, members: [PipeMember]) -> some View {
        Menu {
            ForEach(TaskStatus.allCases, id: \.rawValue) { status in
                if status == .inProgress && !members.isEmpty {
                    Menu(status.label) {
                        ForEach(members) { member in
                            Button(member.busy ? "\(member.label) (Busy)" : member.label) {
                                changeStatus(status, for: task, in: pipe, agent: member.id,
                                             toast: "Assigned #\(task.id) to \(member.sessionName)")
                            }
                            .disabled(member.busy)
                        }
                    }
                    .disabled(task.status == "running")
                } else {
                    Button(status.label) { changeStatus(status, for: task, in: pipe) }
                        .disabled(status.databaseValue == task.status ||
                                  (status == .inProgress && (pipe.attachedAt == nil || pipe.running > 0)))
                }
            }
            if task.status != "running" {
                Divider()
                Button("Delete Task…", role: .destructive) {
                    pendingDelete = .task(pipe, task)
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Status, \(task.statusLabel)")
        .help("Change status or assign session")
    }

    private func changeStatus(_ status: TaskStatus, for task: PipeTask, in pipe: ProjectPipe,
                              agent: String? = nil, toast: String? = nil) {
        Task {
            do {
                try await model.setStatus(status, for: task, in: pipe, agent: agent)
                if let toast { showToast(toast) }
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func runDelete(_ confirmation: DeleteConfirmation) {
        pendingDelete = nil
        Task {
            do {
                switch confirmation {
                case .pipe(let pipe):
                    try await model.deletePipe(pipe)
                    showToast("Deleted pipe \(pipe.name)")
                case .task(let pipe, let task):
                    try await model.deleteTask(task, in: pipe)
                    showToast("Deleted task #\(task.id)")
                case .clearDone(let pipe):
                    try await model.clearDone(in: pipe)
                    showToast("Cleared completed tasks")
                }
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func copy(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showToast(label)
    }

    private func openDatabasePicker() {
        let panel = NSOpenPanel()
        panel.title = "Choose AI Board Database"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: model.databasePath).deletingLastPathComponent()
        if panel.runModal() == .OK, let url = panel.url {
            Task { await model.selectDatabase(url.path, rememberCustom: true) }
        }
    }

    private func showToast(_ label: String) {
        toastMessage = label
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if toastMessage == label { toastMessage = nil }
        }
    }
}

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

private struct RefreshSelection: Equatable {
    let database: String
    let selection: BoardSelection
    let visible: Bool
}

private struct ProjectPicker: View {
    let projects: [Project]
    let activity: [String: ProjectActivity]
    let selection: String?
    let loading: Bool
    let error: String?
    let select: (Project) -> Void
    let reload: () -> Void
    @State private var search = ""
    @FocusState private var searching: Bool

    private var filtered: [Project] {
        projects.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.scope.localizedCaseInsensitiveContains(search) }
    }

    private var sorted: [Project] {
        filtered.sorted { lhs, rhs in
            let la = activity[lhs.id]
            let ra = activity[rhs.id]
            let lAtt = la?.attentionCount ?? 0
            let rAtt = ra?.attentionCount ?? 0
            if lAtt != rAtt { return lAtt > rAtt }
            let lPipes = la?.pipes ?? 0
            let rPipes = ra?.pipes ?? 0
            if (lPipes > 0) != (rPipes > 0) { return lPipes > 0 }
            if lhs.scope != rhs.scope { return lhs.scope < rhs.scope }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Find a project", text: $search)
                    .focused($searching)
                    .onSubmit { if let first = sorted.first { select(first) } }
                Button(action: reload) { Label("Reload Hop Projects", systemImage: "arrow.clockwise").labelStyle(.iconOnly) }
                    .help("Reload Hop Projects").disabled(loading)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            if loading && projects.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if sorted.isEmpty {
                Text("No matching projects").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(sorted) { project in
                            let summary = activity[project.id]
                            Button { select(project) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(project.name).fontWeight(summary?.hasActivity == true ? .medium : .regular)
                                        Text(subtitle(for: project, summary: summary))
                                            .font(.caption)
                                            .foregroundStyle(summary?.attentionCount ?? 0 > 0 ? .purple : .secondary)
                                    }
                                    Spacer()
                                    if project.id == selection { Image(systemName: "checkmark").foregroundStyle(.tint) }
                                }
                                .padding(7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(project.path ?? "")
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 330, height: 360)
        .onAppear { searching = true }
    }

    private func subtitle(for project: Project, summary: ProjectActivity?) -> String {
        guard project.available else { return "Unavailable" }
        guard let summary, summary.hasActivity else { return project.scope.capitalized }
        var parts = [project.scope.capitalized, "\(summary.pipes) \(summary.pipes == 1 ? "pipe" : "pipes")"]
        if summary.blocked > 0 { parts.append("\(summary.blocked) blocked") }
        if summary.waitingReview > 0 { parts.append("\(summary.waitingReview) review") }
        if summary.running > 0 { parts.append("\(summary.running) running") }
        return parts.joined(separator: " · ")
    }
}

private struct Placeholder: View {
    let title: String
    let icon: String
    let message: String

    var body: some View {
        VStack(spacing: 9) {
            Image(systemName: icon).font(.system(size: 28, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.title3.weight(.semibold))
            Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(24)
    }
}

private struct ReviewTarget: Identifiable {
    let pipe: ProjectPipe
    let task: PipeTask
    let members: [PipeMember]
    var id: Int { task.id }
}

private struct RequestChangesSheet: View {
    let target: ReviewTarget
    let send: (String, String?) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var feedback = ""
    @State private var selectedAgent: String = ""
    @State private var saving = false
    @State private var error: String?
    @FocusState private var editorFocused: Bool

    private var idleMembers: [PipeMember] {
        target.members.filter { !$0.busy }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Request Changes · #\(target.task.id)").font(.headline)
                Text(target.task.title).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Review feedback (appended to brief so the agent sees it immediately)")
                    .font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $feedback)
                    .font(.system(.body, design: .monospaced))
                    .focused($editorFocused)
                    .frame(minHeight: 180)
                    .border(.quaternary)
            }
            if !idleMembers.isEmpty {
                Picker("Route to", selection: $selectedAgent) {
                    Text("To Do queue (any agent)").tag("")
                    ForEach(idleMembers) { member in
                        Text("Assign directly: \(member.vendor) · \(member.sessionName)").tag(member.id)
                    }
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Text("⌘↩ to send").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(selectedAgent.isEmpty ? "Send to To Do" : "Assign with Feedback") { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(saving || feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(minWidth: 540, minHeight: 340)
        .onAppear {
            if let prior = target.task.agentId, idleMembers.contains(where: { $0.id == prior }) {
                selectedAgent = prior
            }
            editorFocused = true
        }
    }

    private func submit() {
        saving = true
        Task {
            do {
                try await send(feedback, selectedAgent.isEmpty ? nil : selectedAgent)
                dismiss()
            } catch {
                self.error = error.localizedDescription
                saving = false
            }
        }
    }
}

private enum DeleteConfirmation {
    case pipe(ProjectPipe)
    case task(ProjectPipe, PipeTask)
    case clearDone(ProjectPipe)

    var title: String {
        switch self {
        case .pipe(let pipe): return "Delete pipe \"\(pipe.name)\"?"
        case .task(_, let task): return "Delete task #\(task.id)?"
        case .clearDone(let pipe): return "Clear \(pipe.done) completed tasks?"
        }
    }

    var message: String {
        switch self {
        case .pipe: return "All tasks and reports in this pipe will be permanently removed."
        case .task(_, let task): return "\"\(task.title)\" and its reports will be permanently removed."
        case .clearDone: return "Completed tasks and their reports in this pipe will be permanently removed."
        }
    }

    var confirmLabel: String {
        switch self {
        case .pipe: return "Delete Pipe"
        case .task: return "Delete Task"
        case .clearDone: return "Clear Done"
        }
    }
}

private enum BoardForm: Identifiable {
    case pipe(Project)
    case renamePipe(ProjectPipe)
    case task(ProjectPipe)
    case editTask(ProjectPipe, PipeTask, String)

    var id: String {
        switch self {
        case .pipe(let project): return "project-" + project.id
        case .renamePipe(let pipe): return "rename-" + pipe.id
        case .task(let pipe): return "pipe-" + pipe.id
        case .editTask(_, let task, _): return "edit-\(task.id)"
        }
    }

    var isTask: Bool {
        switch self {
        case .task, .editTask: return true
        case .pipe, .renamePipe: return false
        }
    }

    var heading: String {
        switch self {
        case .pipe: return "New Pipe"
        case .renamePipe: return "Rename Pipe"
        case .task: return "New Task"
        case .editTask(_, let task, _): return task.status == "draft" ? "Edit Draft #\(task.id)" : "Edit Task #\(task.id)"
        }
    }

    var requiresBody: Bool {
        if case .editTask(_, let task, _) = self { return task.status == "queued" }
        return false
    }
}

private struct EditorSheet: View {
    private enum Field { case title, body }
    let form: BoardForm
    let save: (String, String, Bool) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var details = ""
    @State private var ready = BoardPreferences.defaultTaskReady
    @State private var saving = false
    @State private var error: String?
    @FocusState private var focused: Field?

    private var saveLabel: String {
        switch form {
        case .pipe: return "Create Pipe"
        case .renamePipe: return "Rename Pipe"
        case .task: return ready ? "Add to To Do" : "Save Draft"
        case .editTask: return "Save Changes"
        }
    }

    private var needsInstructions: Bool {
        if case .task = form { return ready }
        return form.requiresBody
    }

    private var canSubmit: Bool {
        !saving
            && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!needsInstructions || !details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(form.heading).font(.headline)
            TextField(form.isTask ? "Task title" : "Pipe name", text: $title)
                .focused($focused, equals: .title)
                .onSubmit {
                    if form.isTask {
                        focused = .body
                    } else if canSubmit {
                        submit()
                    }
                }
            if form.isTask {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Instructions (Markdown)").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Insert Brief Template") {
                            if details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                details = BoardClient.briefTemplate
                            } else {
                                details = details.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + BoardClient.briefTemplate
                            }
                            focused = .body
                        }
                        .controlSize(.small)
                    }
                    TextEditor(text: $details)
                        .font(.system(.body, design: .monospaced))
                        .focused($focused, equals: .body)
                        .frame(minHeight: 240)
                        .border(.quaternary)
                        .accessibilityLabel("Instructions")
                }
            }
            if case .task = form {
                Toggle("Ready for work (To Do)", isOn: $ready)
                    .disabled(saving)
                    .onChange(of: ready) { BoardPreferences.defaultTaskReady = $0 }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                if form.isTask {
                    Text("⌘↩ to save").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                if form.isTask {
                    Button(saveLabel) { submit() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!canSubmit)
                } else {
                    Button(saveLabel) { submit() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSubmit)
                }
            }
        }
        .padding(18)
        .frame(minWidth: form.isTask ? 580 : 400, minHeight: form.isTask ? 440 : 140)
        .onAppear {
            switch form {
            case .renamePipe(let pipe):
                title = pipe.name
            case .editTask(_, let task, let body):
                title = task.title
                details = body
            default:
                break
            }
            focused = .title
        }
    }

    private func submit() {
        saving = true
        Task {
            do {
                try await save(title, details, ready)
                dismiss()
            } catch {
                self.error = error.localizedDescription
                saving = false
            }
        }
    }
}
