import AppKit
import SwiftUI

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
    @State private var toastTask: Task<Void, Never>?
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

    // MARK: - Sidebar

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

    // MARK: - Main Content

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
                AgentRosterView(
                    pipe: pipe,
                    orchestrators: detail.orchestrators,
                    members: detail.members,
                    isExpanded: $agentsExpanded,
                    statusColor: statusColor,
                    onFocusTask: { model.focusTask($0) },
                    onDetachWorker: { detach($0, from: $1) },
                    onDetachOrchestrator: { detachOrchestrator($0) }
                )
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

    // MARK: - Tasks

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

    // MARK: - Actions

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
        toastTask?.cancel()
        toastMessage = label
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            if toastMessage == label { toastMessage = nil }
        }
    }
}

private struct RefreshSelection: Equatable {
    let database: String
    let selection: BoardSelection
    let visible: Bool
}
