import AppKit
import SwiftUI

@MainActor
final class BoardModel: ObservableObject {
    let client = BoardClient()
    @Published private(set) var projects: [Project] = []
    @Published private(set) var project: Project?
    @Published var pipeId: String?
    @Published private(set) var snapshot: ProjectSnapshot?
    @Published private(set) var catalogError: String?
    @Published private(set) var refreshError: String?
    @Published private(set) var loadingProjects = true

    var pipe: ProjectPipe? { snapshot?.pipes.first { $0.id == pipeId } }
    var detail: PipeDetail? { snapshot?.detail.flatMap { $0.id == pipeId ? $0 : nil } }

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
        guard let project else { return }
        let selection = pipeId
        let cachedDetail = detail
        let cachedRevision = cachedDetail == nil ? nil : snapshot?.detailRevision
        var args = ["list", "--project", project.id]
        if let selection { args += ["--selected", selection] }
        if let cachedRevision { args += ["--known-detail", cachedRevision] }
        do {
            var result = try await client.read(ProjectSnapshot.self, args)
            guard !Task.isCancelled, self.project?.id == project.id, pipeId == selection else { return }
            if result.detailRevision == cachedRevision, result.detail == nil { result.detail = cachedDetail }
            if snapshot != result { snapshot = result }
            if selection == nil || pipe == nil { pipeId = result.pipes.first?.id }
            refreshError = nil
        } catch {
            guard !Task.isCancelled, self.project?.id == project.id, pipeId == selection else { return }
            refreshError = error.localizedDescription
        }
    }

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
    @State private var choosingProject = false
    @State private var showingSettings = false
    @State private var attaching = false
    @State private var form: BoardForm?
    @State private var taskFilter: TaskFilter = .all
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
        .task(id: RefreshSelection(project: model.project?.id, pipe: model.pipeId)) {
            guard model.project != nil else { return }
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .onChange(of: model.pipeId) { _ in taskFilter = .all }
        .sheet(item: $form) { form in
            EditorSheet(form: form) { title, body, ready in
                switch form {
                case .pipe(let project): try await model.create(title, in: project)
                case .task(let pipe):
                    try await model.addTask(title, body: body, ready: ready, to: pipe)
                    taskFilter = .all
                case .draft(let pipe, let task):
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
        let visible = detail.tasks.filter(taskFilter.includes)
        let reports = Dictionary(grouping: detail.reports, by: \.taskId)
        return PipeColumn(title: "Tasks", empty: visible.isEmpty, emptyLabel: taskFilter.emptyLabel) {
            Picker("Filter tasks", selection: $taskFilter) {
                Text("All").tag(TaskFilter.all)
                Text("Drafts \(pipe.drafts)").tag(TaskFilter.drafts)
                Text("To Do \(pipe.queued)").tag(TaskFilter.ready)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding([.horizontal, .bottom], 12)
        } content: {
            ForEach(visible) { task in
                taskCard(task, in: pipe, members: detail.members, reports: reports[task.id] ?? [])
            }
        }
    }

    private func taskCard(_ task: PipeTask, in pipe: ProjectPipe, members: [PipeMember], reports: [PipeReport]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(task.title).font(.callout.weight(.semibold))
                Spacer()
                statusMenu(task, in: pipe, members: members)
            }
            HStack(spacing: 8) {
                Text(task.detailLine)
                if let created = task.createdAt {
                    Text("Created \(created.formatted(date: .abbreviated, time: .shortened))")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            if let author = task.createdBy {
                Text("By \(author)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("Agent  \(task.agentLabel)")
                .font(.caption).textSelection(.enabled)
            if !task.body.isEmpty {
                Text(task.body).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if task.status == "draft" {
                Button("Edit Draft") { form = .draft(pipe, task) }.controlSize(.small)
            }
            if !reports.isEmpty {
                DisclosureGroup("Reports (\(reports.count))") {
                    ForEach(reports) { report in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(report.statusLine).font(.caption).foregroundStyle(.secondary)
                            Text(report.body).font(.callout).textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 5)
                    }
                }
                .padding(.top, 3)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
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

private enum TaskFilter: Hashable {
    case all, drafts, ready

    func includes(_ task: PipeTask) -> Bool {
        switch self {
        case .all: return true
        case .drafts: return task.status == "draft"
        case .ready: return task.status == "queued"
        }
    }

    var emptyLabel: String {
        switch self {
        case .all: return "No tasks yet"
        case .drafts: return "No drafts"
        case .ready: return "No tasks ready for work"
        }
    }
}

private struct RefreshSelection: Equatable {
    let project: String?
    let pipe: String?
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
    case draft(ProjectPipe, PipeTask)

    var id: String {
        switch self {
        case .pipe(let project): return "project-" + project.id
        case .task(let pipe): return "pipe-" + pipe.id
        case .draft(_, let task): return "draft-\(task.id)"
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
            if case .draft(_, let task) = form {
                title = task.title
                details = task.body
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
