import AIBoardCore
import SwiftUI

struct ProjectPicker: View {
    let projects: [Project]
    let activity: [String: ProjectActivity]
    let selection: String?
    let error: String?
    let select: (Project) -> Void
    let create: () -> Void
    @State private var search = ""
    @FocusState private var searching: Bool

    private var filtered: [Project] {
        projects.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.scope.localizedCaseInsensitiveContains(search) }
    }

    private var sorted: [Project] {
        filtered.sorted { lhs, rhs in
            let la = activity[lhs.key], ra = activity[rhs.key]
            let lAtt = la?.attentionCount ?? 0, rAtt = ra?.attentionCount ?? 0
            if lAtt != rAtt { return lAtt > rAtt }
            let lPipes = la?.pipes ?? 0, rPipes = ra?.pipes ?? 0
            if (lPipes > 0) != (rPipes > 0) { return lPipes > 0 }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Find a project", text: $search)
                    .focused($searching)
                    .onSubmit { if let first = sorted.first { select(first) } }
                Button(action: create) { Label("New Project", systemImage: "plus") }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            if sorted.isEmpty {
                Text("No matching projects").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(sorted) { project in
                            let summary = activity[project.key]
                            Button { select(project) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(project.name).fontWeight(summary?.hasActivity == true ? .medium : .regular)
                                        Text(subtitle(for: project, summary: summary))
                                            .font(.caption)
                                            .foregroundStyle(summary?.attentionCount ?? 0 > 0 ? .purple : .secondary)
                                    }
                                    Spacer()
                                    if project.key == selection { Image(systemName: "checkmark").foregroundStyle(.tint) }
                                }
                                .padding(7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(project.id)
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
        guard let summary, summary.hasActivity else { return project.scope == "local" ? "No tasks yet" : project.scope }
        var parts = ["\(summary.pipes) \(summary.pipes == 1 ? "stream" : "streams")"]
        if project.scope != "local" { parts.insert(project.scope, at: 0) }
        if summary.unassigned > 0 { parts.append("\(summary.unassigned) inbox") }
        if summary.blocked > 0 { parts.append("\(summary.blocked) blocked") }
        if summary.waitingReview > 0 { parts.append("\(summary.waitingReview) review") }
        if summary.running > 0 { parts.append("\(summary.running) running") }
        return parts.joined(separator: " · ")
    }
}

struct Placeholder: View {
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

struct ReviewTarget: Identifiable {
    let pipeId: String?
    let task: PipeTask
    let members: [PipeMember]
    var id: String { task.id }
}

struct RequestChangesSheet: View {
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
                Text("Request Changes · \(target.task.taskKey)").font(.headline)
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

enum DeleteConfirmation {
    case pipe(ProjectPipe)
    case task(PipeTask)
    case clearDone(ProjectPipe)

    var title: String {
        switch self {
        case .pipe(let pipe): return "Delete stream \"\(pipe.name)\"?"
        case .task(let task): return "Delete task \(task.taskKey)?"
        case .clearDone(let pipe): return "Clear \(pipe.done) completed tasks?"
        }
    }

    var message: String {
        switch self {
        case .pipe: return "All tasks and reports in this stream will be permanently removed."
        case .task(let task): return "\"\(task.title)\" and its reports will be permanently removed."
        case .clearDone: return "Completed tasks and their reports in this stream will be permanently removed."
        }
    }

    var confirmLabel: String {
        switch self {
        case .pipe: return "Delete Stream"
        case .task: return "Delete Task"
        case .clearDone: return "Clear Done"
        }
    }
}

enum BoardForm: Identifiable {
    case project
    case taskPrefix(Project)
    case pipe(Project)
    case renamePipe(ProjectPipe)
    case task(Project, [ProjectPipe], String?)
    case editTask(PipeTask, String)

    var id: String {
        switch self {
        case .project: return "new-project"
        case .taskPrefix(let project): return "prefix-" + project.id
        case .pipe(let project): return "project-" + project.key
        case .renamePipe(let pipe): return "rename-" + pipe.id
        case .task(let project, _, let pipeId): return "task-\(project.key)-\(pipeId ?? "inbox")"
        case .editTask(let task, _): return "edit-\(task.id)"
        }
    }

    var isTask: Bool {
        switch self {
        case .task, .editTask: return true
        case .project, .taskPrefix, .pipe, .renamePipe: return false
        }
    }

    var heading: String {
        switch self {
        case .project: return "New Project"
        case .taskPrefix(let project): return "Task Prefix · " + project.name
        case .pipe: return "New Stream"
        case .renamePipe: return "Rename Stream"
        case .task: return "New Task"
        case .editTask(let task, _): return task.status == "draft" ? "Edit Draft \(task.taskKey)" : "Edit Task \(task.taskKey)"
        }
    }

    var titlePlaceholder: String {
        if case .project = self { return "Project name" }
        return isTask ? "Task title" : "Stream name"
    }

    var requiresBody: Bool {
        if case .editTask(let task, _) = self { return task.status == "queued" }
        return false
    }
}

struct EditorSheet: View {
    private enum Field { case title, prefix, body }
    let form: BoardForm
    let save: (String, String, Bool, String?, String?) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var prefixOverride: String?
    @State private var details = ""
    @State private var selectedPipeId = ""
    @State private var ready = BoardPreferences.defaultTaskReady
    @State private var saving = false
    @State private var error: String?
    @FocusState private var focused: Field?

    private var saveLabel: String {
        switch form {
        case .project: return "Create Project"
        case .taskPrefix: return "Save Prefix"
        case .pipe: return "Create Stream"
        case .renamePipe: return "Rename Stream"
        case .task: return ready ? "Add to To Do" : "Save Draft"
        case .editTask: return "Save Changes"
        }
    }

    private var needsInstructions: Bool {
        if case .task = form { return ready }
        return form.requiresBody
    }

    private var suggestedPrefix: String? {
        switch form {
        case .project: return title.isEmpty ? "" : TaskPrefix.suggested(for: title)
        case .taskPrefix(let project): return project.taskPrefix
        default: return nil
        }
    }

    private var prefix: String? {
        guard let suggestedPrefix else { return nil }
        return try? TaskPrefix.normalized(prefixOverride ?? suggestedPrefix)
    }

    private var canSubmit: Bool {
        guard !saving, suggestedPrefix == nil || prefix != nil else { return false }
        if case .taskPrefix(let project) = form { return prefix != project.taskPrefix }
        return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!needsInstructions || !details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(form.heading).font(.headline)
            if case .taskPrefix = form {
                Text("Only new tasks will use this prefix. The project keeps its current numbering.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360, alignment: .leading)
            } else {
                TextField(form.titlePlaceholder, text: $title)
                    .focused($focused, equals: .title)
                    .onSubmit {
                        if form.isTask {
                            focused = .body
                        } else if canSubmit {
                            submit()
                        }
                    }
            }
            if let suggestedPrefix {
                HStack {
                    Text("Task prefix")
                    TextField("Prefix", text: Binding(
                        get: { prefixOverride ?? suggestedPrefix },
                        set: { prefixOverride = $0 }
                    ))
                    .accessibilityLabel("Task prefix")
                    .focused($focused, equals: .prefix)
                    .frame(width: 100)
                    .onSubmit { submit() }
                    if let prefix {
                        Text("e.g. \(prefix)-1").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reset") {
                        if case .taskPrefix(let project) = form {
                            prefixOverride = TaskPrefix.suggested(for: project.name)
                        } else {
                            prefixOverride = nil
                        }
                    }
                    .controlSize(.small)
                }
                if prefix == nil && prefixOverride != nil {
                    Text("Start with a letter. Use only letters and numbers.")
                        .font(.caption).foregroundStyle(.red)
                }
            }
            if case .task(let project, let pipes, _) = form {
                HStack(spacing: 8) {
                    Text("Stream").font(.caption).foregroundStyle(.secondary)
                    Picker("Stream", selection: $selectedPipeId) {
                        Text("Project Inbox (Unassigned)").tag("")
                        ForEach(pipes) { pipe in
                            Text(pipe.name).tag(pipe.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    Spacer()
                    Text("Task prefix · \(project.taskPrefix)").font(.caption).foregroundStyle(.secondary)
                }
            }
            if form.isTask {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Instructions (Markdown)").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Insert Brief Template") {
                            if details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                details = BoardService.briefTemplate
                            } else {
                                details = details.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + BoardService.briefTemplate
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
        .frame(minWidth: form.isTask ? 580 : 400, minHeight: form.isTask ? 460 : 140)
        .onAppear {
            switch form {
            case .renamePipe(let pipe): title = pipe.name
            case .task(_, _, let defaultPipeId): selectedPipeId = defaultPipeId ?? ""
            case .editTask(let task, let body): title = task.title; details = body
            default: break
            }
            if case .taskPrefix = form { focused = .prefix } else { focused = .title }
        }
    }

    private func submit() {
        guard canSubmit else { return }
        saving = true
        Task {
            do {
                let targetPipe = selectedPipeId.isEmpty ? nil : selectedPipeId
                try await save(title, details, ready, targetPipe, prefix)
                dismiss()
            } catch {
                self.error = error.localizedDescription
                saving = false
            }
        }
    }
}
