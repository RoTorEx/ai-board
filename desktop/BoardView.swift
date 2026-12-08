import AppKit
import SwiftUI

@MainActor
final class BoardModel: ObservableObject {
    private static let taskPageSize = 50
    private static let reportPageSize = 20
    let client = BoardClient()
    @Published private(set) var projects: [Project] = []
    @Published private(set) var project: Project?
    @Published var pipeId: String? {
        didSet {
            if oldValue != pipeId { taskFilter = .all }
        }
    }
    @Published var taskFilter = TaskFilter.all {
        didSet {
            taskLimit = Self.taskPageSize
            expandedTask = nil
            reportLimit = Self.reportPageSize
        }
    }
    @Published private(set) var expandedTask: Int?
    @Published private var taskLimit = taskPageSize
    @Published private var reportLimit = reportPageSize
    @Published private(set) var snapshot: ProjectSnapshot?
    @Published private(set) var catalogError: String?
    @Published private(set) var refreshError: String?
    @Published private(set) var loadingProjects = true

    var pipe: ProjectPipe? { snapshot?.pipes.first { $0.id == pipeId } }
    var detail: PipeDetail? { snapshot?.detail.flatMap { $0.id == pipeId ? $0 : nil } }
    var selection: BoardSelection? {
        project.map {
            BoardSelection(project: $0.id, pipe: pipeId, filter: taskFilter, taskLimit: taskLimit,
                           expandedTask: expandedTask, reportLimit: reportLimit)
        }
    }

    func loadProjects() async {
        loadingProjects = true
        defer { loadingProjects = false }
        do {
            let result = try await client.read(ProjectCatalog.self, ["projects"])
            projects = result.projects
            catalogError = result.hopError
            if let project {
                self.project = projects.first { $0.id == project.id }
                if self.project == nil {
                    snapshot = nil
                    pipeId = nil
                }
            } else if projects.count == 1 {
                select(projects[0])
            }
        } catch {
            catalogError = error.localizedDescription
        }
    }

    func select(_ project: Project) {
        guard self.project?.id != project.id else { return }
        snapshot = nil
        pipeId = nil
        refreshError = nil
        self.project = project
    }

    func refresh() async {
        guard let selection else { return }
        do {
            let result = try await client.snapshot(selection)
            guard !Task.isCancelled, self.selection == selection else { return }
            if snapshot != result { snapshot = result }
            if pipe == nil, pipeId != result.pipes.first?.id { pipeId = result.pipes.first?.id }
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
    }

    func addTask(_ title: String, body: String, ready: Bool, to pipe: ProjectPipe) async throws {
        var args = ["enqueue", "--file", "-"]
        if !ready { args.append("--draft") }
        _ = try await client.run(args + ["--", pipe.id, title], input: body)
        await refresh()
    }

    func editDraft(_ task: PipeTask, title: String, body: String, in pipe: ProjectPipe) async throws {
        _ = try await client.run(["edit-draft", "--file", "-", "--", pipe.id, String(task.id), title], input: body)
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
}

@MainActor
struct BoardView: View {
    @StateObject private var model = BoardModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var choosingProject = false
    @State private var showingSettings = false
    @State private var attaching = false
    @State private var form: BoardForm?
    @State private var copyLabel: String?
    @State private var actionError: String?

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 212)
            Divider()
            board.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 735, minHeight: 420)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    choosingProject.toggle()
                } label: {
                    Label(model.project?.name ?? "Choose Project", systemImage: "square.grid.2x2")
                        .labelStyle(.titleAndIcon)
                }
                .keyboardShortcut("p", modifiers: .command)
                .accessibilityLabel("Choose Project")
                .help("Choose a Hop project")
                .popover(isPresented: $choosingProject, arrowEdge: .bottom) {
                    ProjectPicker(projects: model.projects, selection: model.project?.id,
                                  loading: model.loadingProjects, error: model.catalogError) { project in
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
                        copy(model.client.coordinatorPrompt(project.id), label: "Orchestrator prompt copied")
                    } label: {
                        Label("Copy Orchestrator Prompt", systemImage: "person.2")
                    }
                    .help("Copy instructions for the session that assigns tasks and reads reports")
                }
            }
        }
        .task { await model.loadProjects() }
        .task(id: RefreshSelection(selection: model.selection, visible: scenePhase != .background)) {
            guard model.selection != nil, scenePhase != .background else { return }
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .sheet(item: $form) { form in
            EditorSheet(form: form) { title, body, ready in
                switch form {
                case .pipe(let project): try await model.create(title, in: project)
                case .task(let pipe):
                    try await model.addTask(title, body: body, ready: ready, to: pipe)
                    model.taskFilter = .all
                case .draft(let pipe, let task, _):
                    try await model.editDraft(task, title: title, body: body, in: pipe)
                }
            }
        }
        .sheet(isPresented: $attaching) {
            if let project = model.project, let detail = model.detail {
                AgentConnectionSheet { vendor, name, sessionID in
                    copy(model.client.workerPrompt(detail.worker, project: project, vendor: vendor, name: name,
                                                   sessionID: sessionID), label: "Agent prompt copied")
                }
            }
        }
        .alert("AI Board", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK") { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Pipes").font(.headline)
                Spacer()
                Button {
                    if let project = model.project { form = .pipe(project) }
                } label: {
                    Label("New Pipe", systemImage: "plus").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("New Pipe")
                .disabled(model.project?.available != true)
            }
            .padding(.horizontal, 15)
            .frame(height: 48)
            List(selection: $model.pipeId) {
                ForEach(model.snapshot?.pipes ?? []) { pipe in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            if pipe.hasAttention {
                                Circle().fill(.orange).frame(width: 6, height: 6).accessibilityHidden(true)
                            }
                            Text(pipe.name).fontWeight(.medium).lineLimit(1)
                        }
                        Text(pipe.queued > 0 ? "\(pipe.queued) ready · \(pipe.status)" : pipe.status)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .padding(.vertical, 4)
                    .tag(pipe.id)
                }
            }
            .listStyle(.sidebar)
            Divider()
            Button {
                showingSettings.toggle()
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(",", modifiers: .command)
            .popover(isPresented: $showingSettings, arrowEdge: .trailing) {
                BoardSettings(updater: .shared)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 15)
            .padding(.vertical, 11)
        }
        .background(.regularMaterial)
    }

    @ViewBuilder
    private var board: some View {
        if let error = model.refreshError {
            Placeholder(title: "Board Unavailable", icon: "exclamationmark.triangle", message: error)
        } else if let project = model.project, let pipe = model.pipe, let detail = model.detail {
            VStack(spacing: 0) {
                pipeHeader(pipe, detail: detail, project: project)
                Divider()
                agentRoster(pipe, members: detail.members)
                tasksColumn(pipe, detail: detail)
            }
        } else if model.project == nil {
            VStack(spacing: 0) {
                Placeholder(title: "Choose a Project", icon: "square.grid.2x2",
                            message: model.catalogError ?? "Open a Hop project to see its pipes.")
                Button("Choose Project") { choosingProject = true }
                    .controlSize(.large)
            }
        } else if model.snapshot?.pipes.isEmpty == true {
            VStack(spacing: 0) {
                Placeholder(title: "No Pipes Yet", icon: "tray",
                            message: model.project?.available == true ? "Create a pipe for the first worker." : "This Hop project is unavailable.")
                if let project = model.project, project.available {
                    Button("New Pipe") { form = .pipe(project) }
                        .controlSize(.large)
                }
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func pipeHeader(_ pipe: ProjectPipe, detail: PipeDetail, project: Project) -> some View {
        let prompt = model.client.workerPrompt(detail.worker, project: project)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(pipe.name).font(.title2.weight(.semibold))
                Text(copyLabel ?? pipe.status).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                attaching = true
            } label: {
                Label("Attach Agent", systemImage: "link")
            }
            .onDrag { NSItemProvider(object: prompt as NSString) }
            .disabled(!project.available)
            .help(project.available ? "Click to name a session or drag to give the agent connection instructions"
                  : "Restore the project in Hop to connect a worker")
            Button {
                form = .task(pipe)
            } label: {
                Label("New Task", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        .padding(16)
    }

    @ViewBuilder
    private func agentRoster(_ pipe: ProjectPipe, members: [PipeMember]) -> some View {
        if !members.isEmpty || pipe.attachedAt != nil {
            DisclosureGroup("Agents (\(members.isEmpty ? 1 : members.count))") {
                if members.isEmpty {
                    agentRow("Classic worker", busy: pipe.running > 0) { detach(nil, from: pipe) }
                } else {
                    ForEach(members) { member in
                        agentRow(member.label, busy: member.busy) { detach(member, from: pipe) }
                    }
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 9)
            Divider()
        }
    }

    private func agentRow(_ label: String, busy: Bool, disconnect: @escaping () -> Void) -> some View {
        HStack {
            Text(label).textSelection(.enabled)
            Spacer()
            Button("Open in iTerm2") {}.disabled(true)
            Button("Detach", action: disconnect)
                .disabled(busy)
                .help(busy ? "Resolve the in-progress task before detaching" : "Detach this session from the pipe")
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.top, 5)
    }

    private func detach(_ member: PipeMember?, from pipe: ProjectPipe) {
        Task {
            do { try await model.detach(member, from: pipe) }
            catch { actionError = error.localizedDescription }
        }
    }

    private func tasksColumn(_ pipe: ProjectPipe, detail: PipeDetail) -> some View {
        PipeColumn(title: "Tasks", empty: detail.tasks.isEmpty && detail.filter == model.taskFilter,
                   emptyLabel: model.taskFilter.emptyLabel) {
            Picker("Filter tasks", selection: $model.taskFilter) {
                Text("All").tag(TaskFilter.all)
                Text("Drafts \(pipe.drafts)").tag(TaskFilter.drafts)
                Text("To Do \(pipe.queued)").tag(TaskFilter.ready)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding([.horizontal, .bottom], 12)
        } content: {
            if detail.filter != model.taskFilter {
                ProgressView().controlSize(.small)
            } else {
                ForEach(detail.tasks) { task in
                    taskCard(task, in: pipe, members: detail.members, content: detail.expanded)
                }
                if detail.hasMoreTasks {
                    Button("Show More Tasks") { model.showMoreTasks() }.controlSize(.small)
                }
            }
        }
    }

    private func taskCard(_ task: PipeTask, in pipe: ProjectPipe, members: [PipeMember], content: TaskContent?) -> some View {
        let expanded = model.expandedTask == task.id
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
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
                statusMenu(task, in: pipe, members: members)
            }
            HStack(spacing: 8) {
                Text(task.detailLine)
                if let created = task.createdAt {
                    Text("Created \(created.formatted(date: .abbreviated, time: .shortened))")
                }
                if task.reportCount > 0 {
                    Text("Reports (\(task.reportCount))")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            if let author = task.createdBy {
                Text("By \(author)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("Agent  \(task.agentLabel)")
                .font(.caption).textSelection(.enabled)
            if task.status == "draft" {
                Button("Edit Draft") { openDraft(task, in: pipe) }.controlSize(.small)
            }
            if expanded {
                if let content, content.id == task.id {
                    taskContent(content)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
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

    private func openDraft(_ task: PipeTask, in pipe: ProjectPipe) {
        Task {
            do {
                let body = try await model.client.taskBody(task.id, in: pipe.id)
                guard model.pipeId == pipe.id else { return }
                form = .draft(pipe, task, body)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func statusMenu(_ task: PipeTask, in pipe: ProjectPipe, members: [PipeMember]) -> some View {
        Menu(task.statusLabel) {
            ForEach(TaskStatus.allCases, id: \.rawValue) { status in
                if status == .inProgress && !members.isEmpty {
                    Menu(status.label) {
                        ForEach(members) { member in
                            Button(member.label) { changeStatus(status, for: task, in: pipe, agent: member.id) }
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
        }
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("Status, \(task.statusLabel)")
    }

    private func changeStatus(_ status: TaskStatus, for task: PipeTask, in pipe: ProjectPipe, agent: String? = nil) {
        Task {
            do { try await model.setStatus(status, for: task, in: pipe, agent: agent) }
            catch { actionError = error.localizedDescription }
        }
    }

    private func copy(_ prompt: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        copyLabel = label
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if copyLabel == label { copyLabel = nil }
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
    let selection: BoardSelection?
    let visible: Bool
}

private struct ProjectPicker: View {
    let projects: [Project]
    let selection: String?
    let loading: Bool
    let error: String?
    let select: (Project) -> Void
    let reload: () -> Void
    @State private var search = ""
    @FocusState private var searching: Bool

    var filtered: [Project] {
        projects.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.scope.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Find a project", text: $search)
                    .focused($searching)
                    .onSubmit { if let first = filtered.first { select(first) } }
                Button(action: reload) { Label("Reload Hop Projects", systemImage: "arrow.clockwise").labelStyle(.iconOnly) }
                    .help("Reload Hop Projects").disabled(loading)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            if loading && projects.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filtered.isEmpty {
                Text("No matching projects").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered) { project in
                            Button { select(project) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(project.name)
                                        Text(project.available ? project.scope.capitalized : "Unavailable")
                                            .font(.caption).foregroundStyle(.secondary)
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
        .frame(width: 300, height: 310)
        .onAppear { searching = true }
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

private struct PipeColumn<Controls: View, Content: View>: View {
    let title: String
    let empty: Bool
    let emptyLabel: String
    @ViewBuilder let controls: () -> Controls
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.headline).padding(14)
            controls()
            if empty {
                Text(emptyLabel).foregroundStyle(.secondary).font(.callout).padding(.horizontal, 14)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8, content: content).padding([.horizontal, .bottom], 12)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct AgentConnectionSheet: View {
    let copy: (String, String, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var vendor = ""
    @State private var name = ""
    @State private var sessionID = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Attach Agent").font(.headline)
            TextField("Vendor", text: $vendor)
            TextField("Session name", text: $name)
            TextField("Session ID (optional)", text: $sessionID)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Copy Connection Prompt") {
                    copy(vendor.trimmingCharacters(in: .whitespacesAndNewlines),
                         name.trimmingCharacters(in: .whitespacesAndNewlines),
                         sessionID.trimmingCharacters(in: .whitespacesAndNewlines))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(vendor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 395)
    }
}

private enum BoardForm: Identifiable {
    case pipe(Project)
    case task(ProjectPipe)
    case draft(ProjectPipe, PipeTask, String)

    var id: String {
        switch self {
        case .pipe(let project): return "project-" + project.id
        case .task(let pipe): return "pipe-" + pipe.id
        case .draft(_, let task, _): return "draft-\(task.id)"
        }
    }

    var isTask: Bool {
        if case .pipe = self { return false }
        return true
    }

    var heading: String {
        switch self {
        case .pipe: return "New Pipe"
        case .task: return "New Task"
        case .draft: return "Edit Draft"
        }
    }
}

private struct EditorSheet: View {
    let form: BoardForm
    let save: (String, String, Bool) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var details = ""
    @State private var ready = false
    @State private var saving = false
    @State private var error: String?
    @FocusState private var titleFocused: Bool

    private var saveLabel: String {
        switch form {
        case .pipe: return "Create Pipe"
        case .task: return ready ? "Queue Task" : "Save Draft"
        case .draft: return "Save Changes"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(form.heading).font(.headline)
            TextField(form.isTask ? "Task title" : "Pipe name", text: $title)
                .focused($titleFocused)
            if form.isTask {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Instructions").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $details).font(.body).frame(height: 130)
                        .border(.quaternary).accessibilityLabel("Instructions")
                }
            }
            if case .task = form {
                Toggle("Ready for work", isOn: $ready).disabled(saving)
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(saveLabel) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              (ready && details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding(18)
        .frame(width: 395)
        .onAppear {
            if case .draft(_, let task, let body) = form {
                title = task.title
                details = body
            }
            titleFocused = true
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
