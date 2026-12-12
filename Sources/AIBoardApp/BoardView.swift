import AIBoardCore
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
                .accessibilityLabel("Browse Projects")
                .help("Browse all projects (⌘P)")
                .popover(isPresented: $choosingProject, arrowEdge: .bottom) {
                    ProjectPicker(projects: model.projects,
                                  activity: model.snapshot?.activity ?? [:],
                                  selection: model.project?.key,
                                  error: model.refreshError) { project in
                        model.select(project)
                        choosingProject = false
                    } create: {
                        choosingProject = false
                        form = .project
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                if let uuid = model.projectUUID {
                    idCopyAndDragControl(
                        label: "Copy Project ID",
                        uuid: uuid,
                        entityTitle: "Project ID",
                        toastLabel: "Copied Project ID: \(uuid)"
                    )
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
            await model.refreshEnvironment()
        }
        .task(id: RefreshSelection(database: model.databasePath, selection: model.selection, visible: scenePhase != .background)) {
            guard scenePhase != .background else { return }
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .sheet(item: $form) { form in
            EditorSheet(form: form) { title, body, ready, selectedPipeId, prefix in
                switch form {
                case .project:
                    try await model.createProject(title, taskPrefix: prefix)
                    showToast("Created project \(title)")
                case .taskPrefix(let project):
                    guard let prefix else { return }
                    try await model.setTaskPrefix(prefix, in: project)
                    showToast("New tasks will use \(prefix)")
                case .pipe(let project):
                    try await model.create(title, in: project)
                    showToast("Created stream \(title)")
                case .renamePipe(let pipe):
                    try await model.renamePipe(pipe, to: title)
                    showToast("Renamed stream to \(title)")
                case .task(let project, _, _):
                    try await model.addTask(title, body: body, ready: ready, in: project, pipeID: selectedPipeId)
                    if model.taskFilter != .all && !(selectedPipeId == nil && model.taskFilter == .unassigned) {
                        model.taskFilter = .all
                    }
                    let dest = selectedPipeId == nil ? "Project Inbox" : (model.snapshot?.pipes.first(where: { $0.id == selectedPipeId })?.name ?? "stream")
                    showToast(ready ? "Task added to \(dest)" : "Draft saved to \(dest)")
                case .editTask(let task, _):
                    try await model.editTask(task, title: title, body: body)
                    showToast("Updated task \(task.taskKey)")
                }
            }
        }
        .sheet(item: $reviewTarget) { target in
            RequestChangesSheet(target: target) { feedback, agentId in
                try await model.requestChanges(target.task, feedback: feedback, agent: agentId)
                showToast(agentId == nil ? "Sent \(target.task.taskKey) back to To Do" : "Reassigned \(target.task.taskKey) with feedback")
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

    /// Reusable Copy ID button + adjacent Drag & Drop handle that transfers pure UUIDv7 text to any client.
    private func idCopyAndDragControl(label: String, uuid: String, entityTitle: String, toastLabel: String) -> some View {
        HStack(spacing: 4) {
            Button {
                copy(uuid, label: toastLabel)
            } label: {
                Label(label, systemImage: "doc.on.doc")
            }
            .help("Copy \(entityTitle) (\(uuid))")

            VStack(spacing: 2) {
                ForEach(0..<3) { _ in
                    HStack(spacing: 3) {
                        Circle().frame(width: 3, height: 3)
                        Circle().frame(width: 3, height: 3)
                    }
                }
            }
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 22)
            .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary))
            .contentShape(Rectangle())
            .draggable(uuid) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.on.doc")
                    Text("\(entityTitle): \(String(uuid.prefix(13)))…")
                        .font(.caption.monospaced())
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.quaternary))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(Text("Drag \(entityTitle)"))
            .help("Drag \(entityTitle) (\(uuid)) directly into any agent chat or terminal")
        }
        .accessibilityElement(children: .contain)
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
                    if let cli = model.cliStatus, !cli.isLinked {
                        Circle().fill(.orange).frame(width: 6, height: 6)
                            .help("CLI not linked to ~/.local/bin/ai-board")
                    }
                }
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(",", modifiers: .command)
            .popover(isPresented: $showingSettings, arrowEdge: .trailing) {
                BoardSettings(model: model)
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
                    form = .project
                } label: {
                    Label("New Project", systemImage: "plus").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("New Project")
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            if model.sortedProjects.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No projects yet.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("New Project") { form = .project }
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                List {
                    ForEach(model.sortedProjects) { project in
                        let summary = model.snapshot?.activity[project.key]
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
        let otherAttention = (model.snapshot?.attention ?? []).filter { $0.project != project.key }.count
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
                    Text(project.scope == "local" ? "Project" : project.scope)
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    form = .taskPrefix(project)
                } label: {
                    Text(project.taskPrefix).font(.caption.monospaced().weight(.semibold))
                        .lineLimit(1).frame(maxWidth: 64)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Edit task prefix, \(project.taskPrefix)")
                .help("Edit task prefix for new tasks")
                Button {
                    form = .pipe(project)
                } label: {
                    Label("New Stream", systemImage: "plus").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .help("New Stream (⇧⌘N)")
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
            Divider()

            let projectActivity = model.snapshot?.activity[project.key]
            let inboxSelected = model.pipeId == nil
            Button {
                model.selectProjectInbox()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "tray.full")
                        .foregroundStyle(inboxSelected ? Color.white : Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Project Tasks")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(inboxSelected ? .white : .primary)
                        Text(projectTasksSidebarSubtitle(projectActivity))
                            .font(.caption2)
                            .foregroundStyle(inboxSelected ? Color.white.opacity(0.85) : .secondary)
                    }
                    Spacer(minLength: 4)
                    if let unassigned = projectActivity?.unassigned, unassigned > 0 {
                        Text("\(unassigned)")
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(inboxSelected ? Color.white.opacity(0.24) : Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(inboxSelected ? .white : .orange)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(inboxSelected ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            HStack {
                Text("Streams")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(model.snapshot?.pipes.count ?? 0)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 4)

            List(selection: $model.pipeId) {
                ForEach(model.snapshot?.pipes ?? []) { pipe in
                    sidebarPipeRow(pipe)
                        .tag(pipe.id)
                        .contextMenu {
                            Button("Copy Stream ID") { copy(pipe.id, label: "Copied Stream ID: \(pipe.id)") }
                            Button("Rename Stream…") { form = .renamePipe(pipe) }
                            if pipe.done > 0 {
                                Divider()
                                Button("Clear Done Tasks (\(pipe.done))…", role: .destructive) {
                                    pendingDelete = .clearDone(pipe)
                                }
                            }
                            Divider()
                            Button("Delete Stream…", role: .destructive) {
                                pendingDelete = .pipe(pipe)
                            }
                            .disabled(pipe.running > 0)
                        }
                }
            }
            .listStyle(.sidebar)
        }
    }

    private func projectTasksSidebarSubtitle(_ summary: ProjectActivity?) -> String {
        guard let summary else { return "Inbox & all streams" }
        var parts: [String] = []
        if summary.unassigned > 0 { parts.append("\(summary.unassigned) inbox") }
        if summary.totalTasks > 0 { parts.append("\(summary.totalTasks) total") }
        return parts.isEmpty ? "Inbox & all streams" : parts.joined(separator: " · ")
    }

    private func sidebarProjectRow(_ project: Project, summary: ProjectActivity?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle().fill(projectIndicatorColor(summary)).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(project.name).fontWeight(.medium).lineLimit(1)
                if project.scope != "local" { Text(project.scope).font(.caption).foregroundStyle(.secondary) }
                Spacer(minLength: 4)
                if let rev = summary?.waitingReview, rev > 0 { miniCountBadge("\(rev)", color: .purple) }
                if let blk = summary?.blocked, blk > 0 { miniCountBadge("\(blk)", color: .red) }
            }
            Text(projectSummaryLine(summary)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
        guard let summary else { return "0 streams" }
        var parts = ["\(summary.pipes) \(summary.pipes == 1 ? "stream" : "streams")"]
        if summary.unassigned > 0 { parts.append("\(summary.unassigned) inbox") }
        if summary.running > 0 { parts.append("\(summary.running) running") }
        if summary.queued > 0 { parts.append("\(summary.queued) to do") }
        if summary.drafts > 0 && summary.running == 0 && summary.queued == 0 { parts.append("\(summary.drafts) drafts") }
        return parts.joined(separator: " · ")
    }

    private func sidebarPipeRow(_ pipe: ProjectPipe) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle().fill(pipeIndicatorColor(pipe)).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(pipe.name).fontWeight(.medium).lineLimit(1)
                Spacer(minLength: 4)
                if pipe.waitingReview > 0 { miniCountBadge("\(pipe.waitingReview)", color: .purple) }
                if pipe.blocked > 0 { miniCountBadge("\(pipe.blocked)", color: .red) }
            }
            Text(pipe.sidebarSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
                    onSelectStream: nil,
                    onDetachWorker: { detach($0, from: $1) },
                    onDetachOrchestrator: { detachOrchestrator($0) }
                )
                tasksColumn(pipe, detail: detail, project: project)
            }
        } else if let project = model.project, let projectTasks = model.projectTasks {
            projectTasksBoard(project, detail: projectTasks)
        } else if model.project == nil {
            projectsHomeBoard
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func projectTasksBoard(_ project: Project, detail: ProjectTaskDetail) -> some View {
        let pipes = model.snapshot?.pipes ?? []
        let isMatching = detail.filter == model.taskFilter && detail.search == model.searchQuery
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(project.name).font(.title2.weight(.semibold))
                        if let uuid = model.projectUUID {
                            Text(uuid)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                                .textSelection(.enabled)
                        }
                    }
                    Text("\(pipes.count) \(pipes.count == 1 ? "stream" : "streams") · \(detail.totalCount) \(detail.totalCount == 1 ? "task" : "tasks") · \(detail.unassignedCount) in Project Inbox")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button { form = .pipe(project) } label: {
                    Label("New Stream", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .help("Create a new stream in \(project.name) (⇧⌘N)")
                Button { form = .task(project, pipes, nil) } label: {
                    Label("New Task", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("n", modifiers: .command)
                .help("Create a task in \(project.name) (⌘N)")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            Divider()

            AgentRosterView(
                pipe: nil,
                orchestrators: model.snapshot?.projectOrchestrators ?? [],
                members: model.snapshot?.projectMembers ?? [],
                isExpanded: $agentsExpanded,
                statusColor: statusColor,
                onFocusTask: { model.focusTask($0) },
                onSelectStream: { model.pipeId = $0 },
                onDetachWorker: { detach($0, from: $1) },
                onDetachOrchestrator: { detachOrchestrator($0) }
            )

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Text("Project Tasks").font(.headline)
                    Spacer()
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.caption)
                        TextField("Search key, #number, UUID, title, stream…", text: $model.searchQuery)
                            .textFieldStyle(.plain).font(.callout).focused($searchFocused).frame(width: 220)
                        if !model.searchQuery.isEmpty {
                            Button { model.searchQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }.buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                }
                .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 8)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        filterChip(.all, title: "All", count: detail.totalCount, accent: .primary)
                        filterChip(.unassigned, title: "Inbox", count: detail.unassignedCount, accent: .orange)
                        filterChip(.needsReview, title: "Review", count: detail.reviewCount, accent: .purple)
                        filterChip(.ready, title: "To Do", count: detail.queuedCount, accent: .orange)
                        filterChip(.inProgress, title: "Active", count: detail.activeCount, accent: .blue)
                        filterChip(.drafts, title: "Drafts", count: detail.draftsCount, accent: .secondary)
                        filterChip(.done, title: "Done", count: detail.doneCount, accent: .green)
                    }
                    .padding(.horizontal, 14).padding(.bottom, 10)
                }

                if detail.tasks.isEmpty && isMatching {
                    VStack(spacing: 10) {
                        Placeholder(
                            title: model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? model.taskFilter.emptyLabel
                                : "No tasks match \"\(model.searchQuery)\"",
                            icon: "tray",
                            message: detail.totalCount == 0
                                ? "Create tasks at the project level first, then distribute them across streams whenever you're ready."
                                : "Switch filters or clear search to see other tasks in this project."
                        )
                        if detail.totalCount == 0 {
                            Button("New Task") { form = .task(project, pipes, nil) }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.large)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            if !isMatching {
                                ProgressView().controlSize(.small).padding(.vertical, 6)
                            } else {
                                ForEach(detail.tasks) { task in
                                    let taskPipe = task.pipeId.flatMap { id in pipes.first(where: { $0.id == id }) }
                                    taskCard(task, in: taskPipe, project: project, pipes: pipes, members: [], content: detail.expanded)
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
    }

    private var projectsHomeBoard: some View {
        let activities = Array((model.snapshot?.activity ?? [:]).values)
        let attention = model.snapshot?.attention ?? []
        let totalProjects = model.projects.count
        let totalPipes = activities.reduce(0) { $0 + $1.pipes }
        let totalInbox = activities.reduce(0) { $0 + $1.unassigned }
        let totalRunning = activities.reduce(0) { $0 + $1.running }
        let totalQueued = activities.reduce(0) { $0 + $1.queued }
        let totalReview = activities.reduce(0) { $0 + $1.waitingReview }
        let totalBlocked = activities.reduce(0) { $0 + $1.blocked }

        return VStack(spacing: 0) {
            HStack(spacing: 14) {
                overviewStat("Projects", value: totalProjects, accent: .primary)
                overviewStat("Streams", value: totalPipes, accent: .secondary)
                overviewStat("Inbox", value: totalInbox, accent: .orange)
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
                                Button { model.jumpTo(item) } label: {
                                    HStack(spacing: 10) {
                                        Text(isBlocked ? "Blocked" : "Review")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 7).padding(.vertical, 2)
                                            .background(accent.opacity(0.16), in: Capsule())
                                            .foregroundStyle(accent)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("\(item.taskKey) \(item.title)").font(.callout.weight(.semibold)).lineLimit(1)
                                            Text("\(model.projects.first(where: { $0.key == item.project })?.name ?? item.project) · \(item.pipeName)")
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                    }
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                                    .overlay(alignment: .leading) {
                                        RoundedRectangle(cornerRadius: 2).fill(accent.opacity(0.85)).frame(width: 3).padding(.vertical, 5)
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
                    Placeholder(title: "No Projects Yet", icon: "square.grid.2x2",
                                message: model.refreshError ?? "Create a project to start adding tasks.")
                    Button("New Project") { form = .project }.controlSize(.large)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Placeholder(title: "All Clear", icon: "checkmark.circle",
                            message: "Nothing is blocked or waiting for review.\nSelect a project on the left to open its streams.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func overviewStat(_ label: String, value: Int, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(value)").font(.title3.weight(.semibold)).monospacedDigit().foregroundStyle(value > 0 ? accent : .secondary)
            Text(label).font(.caption).foregroundStyle(.secondary)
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
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                        .textSelection(.enabled)
                }
                Text(pipe.status).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            idCopyAndDragControl(
                label: "Copy Stream ID",
                uuid: pipe.id,
                entityTitle: "Stream ID",
                toastLabel: "Copied Stream ID: \(pipe.id)"
            )
            Button { form = .task(project, model.snapshot?.pipes ?? [], pipe.id) } label: {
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

    private func tasksColumn(_ pipe: ProjectPipe, detail: PipeDetail, project: Project) -> some View {
        let pipes = model.snapshot?.pipes ?? []
        let isMatching = detail.filter == model.taskFilter && detail.search == model.searchQuery
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("Tasks").font(.headline)
                Spacer()
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.caption)
                    TextField("Search key, #number, UUID, title…", text: $model.searchQuery)
                        .textFieldStyle(.plain).font(.callout).focused($searchFocused).frame(width: 200)
                    if !model.searchQuery.isEmpty {
                        Button { model.searchQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                if pipe.done > 0 {
                    Button("Clear Done (\(pipe.done))") { pendingDelete = .clearDone(pipe) }
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 8)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    filterChip(.all, title: "All", count: nil, accent: .primary)
                    filterChip(.needsReview, title: "Review", count: pipe.reviewCount, accent: .purple)
                    filterChip(.ready, title: "To Do", count: pipe.queued, accent: .orange)
                    filterChip(.inProgress, title: "Active", count: pipe.activeCount, accent: pipe.blocked > 0 ? .red : .blue)
                    filterChip(.drafts, title: "Drafts", count: pipe.drafts, accent: .secondary)
                    filterChip(.done, title: "Done", count: pipe.done, accent: .green)
                }
                .padding(.horizontal, 14).padding(.bottom, 10)
            }

            if detail.tasks.isEmpty && isMatching {
                Text(model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                     ? model.taskFilter.emptyLabel : "No tasks match \"\(model.searchQuery)\"")
                    .foregroundStyle(.secondary).font(.callout)
                    .padding(.horizontal, 14).padding(.top, 8)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if !isMatching {
                            ProgressView().controlSize(.small).padding(.vertical, 6)
                        } else {
                            ForEach(detail.tasks) { task in
                                taskCard(task, in: pipe, project: project, pipes: pipes, members: detail.members, content: detail.expanded)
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
        return Button { model.taskFilter = filter } label: {
            HStack(spacing: 5) {
                Text(title).font(.caption.weight(selected ? .semibold : .regular))
                if let count, count > 0 {
                    Text("\(count)").font(.caption2.weight(.semibold)).monospacedDigit()
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(selected ? Color.white.opacity(0.22) : accent.opacity(0.16), in: Capsule())
                        .foregroundStyle(selected ? .white : accent)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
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

    private func streamPicker(_ task: PipeTask, project: Project, pipes: [ProjectPipe]) -> some View {
        let isInbox = task.pipeId == nil
        let labelText = task.pipeName ?? "Inbox"
        return Menu {
            Button {
                moveTask(task, to: nil, streamName: "Project Inbox", in: project)
            } label: {
                Label("Project Inbox (Unassigned)", systemImage: isInbox ? "checkmark" : "tray")
            }
            .disabled(isInbox)
            if !pipes.isEmpty {
                Divider()
                ForEach(pipes) { target in
                    let isCurrent = task.pipeId == target.id
                    Button {
                        moveTask(task, to: target.id, streamName: target.name, in: project)
                    } label: {
                        Label(target.name, systemImage: isCurrent ? "checkmark" : "point.3.connected.trianglepath.dotted")
                    }
                    .disabled(isCurrent)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isInbox ? "tray" : "point.3.connected.trianglepath.dotted")
                    .font(.caption2)
                Text(labelText)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(isInbox ? Color.orange.opacity(0.14) : Color.secondary.opacity(0.14), in: Capsule())
            .foregroundStyle(isInbox ? Color.orange : Color.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(task.status == "running")
        .help(task.status == "running" ? "Pause or finish task before moving to another stream" : "Move task to another stream or Project Inbox")
    }

    private func taskCard(_ task: PipeTask, in pipe: ProjectPipe?, project: Project, pipes: [ProjectPipe], members: [PipeMember], content: TaskContent?) -> some View {
        let expanded = model.expandedTask == task.id
        let accent = statusColor(task.status)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button { model.toggleTask(task.id) } label: {
                    Label(task.title, systemImage: expanded ? "chevron.down" : "chevron.right")
                        .font(.callout.weight(.semibold)).multilineTextAlignment(.leading)
                }.buttonStyle(.plain)
                Spacer()
                streamPicker(task, project: project, pipes: pipes)
                Text(task.statusLabel)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(accent.opacity(0.16), in: Capsule()).foregroundStyle(accent)
                statusMenu(task, in: pipe, members: members)
            }
            HStack(spacing: 10) {
                Text(task.detailLine).monospacedDigit()
                if let created = task.createdAt { Text("Created \(created.formatted(date: .abbreviated, time: .shortened))") }
                if task.reportCount > 0 { Text("Reports (\(task.reportCount))").foregroundStyle(.primary.opacity(0.75)) }
                if let author = task.createdBy { Text("By \(author)").lineLimit(1) }
            }
            .font(.caption).foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Text("Agent: \(task.agentLabel)").font(.caption)
                    .foregroundStyle(task.agent == nil ? .secondary : .primary).textSelection(.enabled)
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
            RoundedRectangle(cornerRadius: 2).fill(accent.opacity(0.85)).frame(width: 3).padding(.vertical, 6)
        }
        .contextMenu {
            Button("Copy Task \(task.taskKey)") { copy(task.taskKey, label: "Copied \(task.taskKey)") }
            Button("Copy Task UUID") { copy(task.id, label: "Copied Task UUID: \(task.id)") }
            Button("Copy Brief") { copyBrief(task) }
            if task.reportCount > 0 { Button("Copy Latest Report") { copyLatestReport(task) } }
            if let pipe {
                Button("Copy Nudge") { copy(model.service.nudgePrompt(streamName: pipe.name, task: task), label: "Nudge copied") }
            }
            if task.isEditable { Divider(); Button("Edit Task…") { openEditor(task) } }
            if task.canRequestChanges {
                Button("Request Changes…") { reviewTarget = ReviewTarget(pipeId: task.pipeId, task: task, members: members) }
            }
            if task.status != "running" {
                Divider()
                Menu("Move to Stream") {
                    Button("Project Inbox (Unassigned)") { moveTask(task, to: nil, streamName: "Project Inbox", in: project) }
                        .disabled(task.pipeId == nil)
                    if !pipes.isEmpty { Divider() }
                    ForEach(pipes) { target in
                        Button(target.name) { moveTask(task, to: target.id, streamName: target.name, in: project) }
                            .disabled(task.pipeId == target.id)
                    }
                }
                Divider()
                Button("Delete Task…", role: .destructive) { pendingDelete = .task(task) }
            }
        }
    }

    @ViewBuilder
    private func quickActions(for task: PipeTask, in pipe: ProjectPipe?, members: [PipeMember]) -> some View {
        HStack(spacing: 6) {
            switch task.status {
            case "draft":
                Button("Edit") { openEditor(task) }
                Button("Release to To Do") {
                    changeStatus(.toDo, for: task, toast: "Task \(task.taskKey) released to To Do")
                }.buttonStyle(.borderedProminent)
            case "queued":
                Button("Edit") { openEditor(task) }
            case "waiting_review", "review":
                Button("Request Changes…") { reviewTarget = ReviewTarget(pipeId: task.pipeId, task: task, members: members) }
                Button("Approve") {
                    changeStatus(.done, for: task, toast: "Task \(task.taskKey) approved")
                }.buttonStyle(.borderedProminent)
            case "blocked":
                Button("Unblock / Feedback…") {
                    reviewTarget = ReviewTarget(pipeId: task.pipeId, task: task, members: members)
                }.buttonStyle(.borderedProminent)
                Button("Requeue") { changeStatus(.toDo, for: task, toast: "Task \(task.taskKey) requeued") }
            case "done":
                Button("Reopen…") { reviewTarget = ReviewTarget(pipeId: task.pipeId, task: task, members: members) }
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

    private func detach(_ member: PipeMember, from pipeId: String) {
        Task {
            do { try await model.detach(member, from: pipeId); showToast("Worker detached") }
            catch { actionError = error.localizedDescription }
        }
    }

    private func detachOrchestrator(_ orchestrator: PipeOrchestrator) {
        Task {
            do { try await model.detachOrchestrator(orchestrator); showToast("Orchestrator detached") }
            catch { actionError = error.localizedDescription }
        }
    }

    private func moveTask(_ task: PipeTask, to pipeID: String?, streamName: String, in project: Project) {
        Task {
            do {
                try await model.moveTask(task, to: pipeID, in: project)
                showToast("Moved \(task.taskKey) to \(streamName)")
            } catch { actionError = error.localizedDescription }
        }
    }

    private func openEditor(_ task: PipeTask) {
        Task {
            do {
                let body = try await model.service.taskBody(task.id)
                form = .editTask(task, body)
            } catch { actionError = error.localizedDescription }
        }
    }

    private func copyBrief(_ task: PipeTask) {
        Task {
            do {
                let body = try await model.service.taskBody(task.id)
                copy(body, label: "Brief copied")
            } catch { actionError = error.localizedDescription }
        }
    }

    private func copyLatestReport(_ task: PipeTask) {
        Task {
            do {
                let body = try await model.service.latestReport(task.id)
                copy(body, label: "Latest report copied")
            } catch { actionError = error.localizedDescription }
        }
    }

    private func statusMenu(_ task: PipeTask, in pipe: ProjectPipe?, members: [PipeMember]) -> some View {
        Menu {
            ForEach(TaskStatus.allCases, id: \.rawValue) { status in
                if status == .inProgress && !members.isEmpty {
                    Menu(status.label) {
                        ForEach(members) { member in
                            Button(member.busy ? "\(member.label) (Busy)" : member.label) {
                                changeStatus(status, for: task, agent: member.id,
                                             toast: "Assigned \(task.taskKey) to \(member.sessionName)")
                            }.disabled(member.busy)
                        }
                    }.disabled(task.status == "running")
                } else {
                    let cannotStart = status == .inProgress && (pipe == nil || members.isEmpty || members.allSatisfy(\.busy))
                    Button(status.label) { changeStatus(status, for: task) }
                        .disabled(status.databaseValue == task.status || cannotStart)
                }
            }
            if task.status != "running" {
                Divider()
                Button("Delete Task…", role: .destructive) { pendingDelete = .task(task) }
            }
        } label: {
            Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func changeStatus(_ status: TaskStatus, for task: PipeTask, agent: String? = nil, toast: String? = nil) {
        Task {
            do {
                try await model.setStatus(status, for: task, agent: agent)
                if let toast { showToast(toast) }
            } catch { actionError = error.localizedDescription }
        }
    }

    private func runDelete(_ confirmation: DeleteConfirmation) {
        pendingDelete = nil
        Task {
            do {
                switch confirmation {
                case .pipe(let pipe): try await model.deletePipe(pipe); showToast("Deleted stream \(pipe.name)")
                case .task(let task): try await model.deleteTask(task); showToast("Deleted task \(task.taskKey)")
                case .clearDone(let pipe): try await model.clearDone(in: pipe); showToast("Cleared completed tasks")
                }
            } catch { actionError = error.localizedDescription }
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
