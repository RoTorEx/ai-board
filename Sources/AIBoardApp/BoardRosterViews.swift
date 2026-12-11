import AIBoardCore
import SwiftUI

@MainActor
struct AgentRosterView: View {
    let pipe: ProjectPipe?
    let orchestrators: [PipeOrchestrator]
    let members: [PipeMember]
    @Binding var isExpanded: Bool
    let statusColor: (String) -> Color
    let onFocusTask: (Int) -> Void
    let onSelectStream: ((String) -> Void)?
    let onDetachWorker: (PipeMember?, String) -> Void
    let onDetachOrchestrator: (PipeOrchestrator) -> Void

    @State private var expandedThoughts: Set<String> = []

    var body: some View {
        let workerCount = members.isEmpty ? (pipe?.attachedAt != nil ? 1 : 0) : members.count
        let activeCount = members.isEmpty ? ((pipe?.running ?? 0) > 0 ? 1 : 0) : members.filter(\.isLiveActive).count
        let waitingCount = members.isEmpty ? ((pipe?.waiting ?? false) ? 1 : 0) : members.filter(\.waiting).count
        let rosterTitle = summaryTitle(orchestrators: orchestrators.count, workers: workerCount,
                                       active: activeCount, waiting: waitingCount)

        DisclosureGroup(rosterTitle, isExpanded: $isExpanded) {
            if orchestrators.isEmpty && workerCount == 0 {
                HStack(spacing: 6) {
                    Text(pipe == nil
                         ? "No orchestrators or workers connected to this project yet. Copy Project ID to attach a project orchestrator, or open a stream to attach workers."
                         : "No orchestrators or workers connected yet. Copy Pipe ID or Project ID to attach.")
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
                            if members.isEmpty, let pipe {
                                legacyWorkerRow(pipe)
                            } else {
                                ForEach(members) { member in
                                    workerRow(member)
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

    private func summaryTitle(orchestrators: Int, workers: Int, active: Int, waiting: Int) -> String {
        var bits: [String] = []
        if orchestrators > 0 { bits.append("\(orchestrators) \(orchestrators == 1 ? "orchestrator" : "orchestrators")") }
        if workers > 0 { bits.append("\(workers) \(workers == 1 ? "worker" : "workers")") }
        if active > 0 { bits.append("\(active) active") }
        if waiting > 0 { bits.append("\(waiting) waiting") }
        return bits.isEmpty ? "Orchestrators & Workers (0)" : "Orchestrators & Workers · \(bits.joined(separator: " · "))"
    }

    private func orchestratorRow(_ orchestrator: PipeOrchestrator) -> some View {
        let scopeLabel = orchestrator.isProjectScoped
            ? "Project"
            : (orchestrator.scopePipeName.map { "Stream: \($0)" } ?? "Stream")
        return HStack(spacing: 8) {
            Image(systemName: "person.2.wave.2")
                .font(.caption)
                .foregroundStyle(.purple)
            Text("\(orchestrator.vendor) · \(orchestrator.sessionName)").fontWeight(.medium)
            Text(orchestrator.sessionId).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Text(scopeLabel)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background((orchestrator.isProjectScoped ? Color.purple : Color.indigo).opacity(0.15), in: Capsule())
                .foregroundStyle(orchestrator.isProjectScoped ? .purple : .indigo)
            if orchestrator.authoredTasks > 0 {
                Text("\(orchestrator.authoredTasks) \(orchestrator.authoredTasks == 1 ? "task" : "tasks")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Detach") { onDetachOrchestrator(orchestrator) }
                .help("Detach this orchestrator session")
        }
        .font(.callout)
        .controlSize(.small)
    }

    private func legacyWorkerRow(_ pipe: ProjectPipe) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(pipe.running > 0 ? Color.blue : (pipe.waiting ? Color.green : Color.secondary.opacity(0.5)))
                .frame(width: 7, height: 7)
            Text("Classic worker").fontWeight(.medium)
            Text(pipe.running > 0 ? "Working" : (pipe.waiting ? "Waiting for work" : "Idle"))
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Detach") { onDetachWorker(nil, pipe.id) }
                .disabled(pipe.running > 0)
                .help(pipe.running > 0 ? "Resolve the in-progress task before detaching" : "Detach this worker from the stream")
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.top, 5)
    }

    private func liveBadgeColor(for member: PipeMember) -> Color {
        switch member.liveState {
        case .runningTool: return .blue
        case .thinking: return .indigo
        case .idle: return member.waiting ? .green : .secondary
        case .unknown:
            if member.busy { return .blue }
            return member.waiting ? .green : .secondary
        }
    }

    private func thoughtColor(for kind: String) -> Color {
        switch kind {
        case "thinking": return .indigo
        case "tool_start": return .blue
        case "tool_done": return .green
        case "assistant_note": return .purple
        default: return .secondary
        }
    }

    private func workerRow(_ member: PipeMember) -> some View {
        let badgeColor = liveBadgeColor(for: member)
        let thoughtsOpen = expandedThoughts.contains(member.id)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Circle()
                    .fill(badgeColor)
                    .frame(width: 7, height: 7)
                Text("\(member.vendor) · \(member.sessionName)").fontWeight(.medium)
                if pipe == nil, let streamName = member.pipeName, let streamId = member.pipeId {
                    Button {
                        onSelectStream?(streamId)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "point.3.connected.trianglepath.dotted").font(.caption2)
                            Text(streamName).font(.caption2.weight(.medium)).lineLimit(1)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Open stream \(streamName)")
                }
                Text(member.sessionId).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text(member.liveBadgeText)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(badgeColor.opacity(0.15), in: Capsule())
                    .foregroundStyle(badgeColor)
                    .help(member.activeTool ?? member.liveBadgeText)
                if let lastActivity = member.lastActivityAt {
                    Text(lastActivity, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                if !member.thoughts.isEmpty {
                    Button {
                        if thoughtsOpen {
                            expandedThoughts.remove(member.id)
                        } else {
                            expandedThoughts.insert(member.id)
                        }
                    } label: {
                        Label("Live Feed (\(member.thoughts.count))",
                              systemImage: thoughtsOpen ? "chevron.down" : "chevron.right")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Show or hide live worker thoughts and tool activity")
                }
                if let targetPipeId = pipe?.id ?? member.pipeId {
                    Button("Detach") { onDetachWorker(member, targetPipeId) }
                        .disabled(member.busy)
                        .help(member.busy ? "Resolve the in-progress task before detaching" : "Detach this session from the stream")
                }
            }

            if !member.tasks.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(member.tasks) { assigned in
                        let accent = statusColor(assigned.status)
                        Button {
                            onFocusTask(assigned.id)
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

            if thoughtsOpen && !member.thoughts.isEmpty {
                liveThoughtFeed(member.thoughts)
            }
        }
        .font(.callout)
        .controlSize(.small)
    }

    private func liveThoughtFeed(_ thoughts: [WorkerThought]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(thoughts) { thought in
                    let accent = thoughtColor(for: thought.kind)
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: thought.iconName)
                            .font(.caption2)
                            .foregroundStyle(accent)
                            .frame(width: 12, alignment: .center)
                            .padding(.top, 2)
                        Text(thought.kindLabel)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(accent)
                            .frame(width: 52, alignment: .leading)
                        Text(thought.summary)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let created = thought.createdAt {
                            Text(created.formatted(date: .omitted, time: .shortened))
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .padding(8)
        }
        .frame(maxHeight: 160)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
        .padding(.leading, 14)
        .padding(.top, 2)
    }
}
