import Foundation
import SQLite3

@main
struct BoardReaderChecks {
    static func main() throws {
        let args = CommandLine.arguments
        let path = args[1], pipe = args[2], legacyPath = args[3], legacyPipe = args[4]
        let active = Int(args[5])!
        let reader = try open(path)
        let selection = BoardSelection(project: "personal/reader-test", pipe: pipe, filter: .all,
                                       taskLimit: 2, expandedTask: nil, reportLimit: 2)
        let now = Date(timeIntervalSince1970: 1_767_225_600)
        let initial = try reader.snapshot(selection, now: now)
        precondition(initial.pipes[0].drafts == 1 && initial.pipes[0].running == 1 && initial.pipes[0].done == 1)
        precondition(initial.pipes[0].waiting && initial.pipes[0].activeAgents == 1 && initial.pipes[0].waitingAgents == 1)
        precondition(initial.activity["personal/reader-test"]?.pipes == 1)
        precondition(initial.detail?.tasks.map(\.title) == ["Active", "Draft"])
        precondition(initial.detail?.tasks.first?.reportCount == 3)
        precondition(initial.detail?.tasks.first?.agent == "Codex (Reader) | fixture")
        precondition(initial.detail?.members.first?.waiting == true)
        precondition(initial.detail?.members.first?.currentTaskId == active)
        precondition(initial.detail?.members.first?.tasks.map(\.id) == [active])
        precondition(initial.detail?.members.first?.liveState == .runningTool)
        precondition(initial.detail?.members.first?.activeTool == "Bash(make check)")
        precondition(initial.detail?.members.first?.liveBadgeText == "Running: Bash(make check)")
        precondition((initial.detail?.members.first?.thoughts.count ?? 0) == 3)
        precondition(initial.detail?.members.first?.thoughts.first?.kind == "tool_start")
        precondition(initial.detail?.members.first?.thoughts.first?.summary == "Bash(make check)")
        precondition(initial.detail?.orchestrators.first?.vendor == "Claude")
        precondition(initial.detail?.orchestrators.first?.sessionName == "Lead")
        precondition(initial.detail?.orchestrators.first?.scopePipeId == pipe)
        precondition(initial.detail?.hasMoreTasks == true && initial.detail?.expanded == nil)
        let expired = try reader.snapshot(selection, now: now.addingTimeInterval(400_000_000))
        precondition(!expired.pipes[0].waiting && expired.pipes[0].waitingAgents == 0)

        let expanded = BoardSelection(project: selection.project, pipe: pipe, filter: .all,
                                      taskLimit: 2, expandedTask: active, reportLimit: 2)
        let detail = try reader.snapshot(expanded, now: now).detail
        precondition(detail?.expanded?.body == "## Active brief")
        precondition(detail?.expanded?.reports.map(\.body) == ["Report 2", "Report 3"])
        precondition(detail?.expanded?.hasEarlierReports == true)
        let latest = try reader.latestReport(active, in: pipe)
        precondition(latest == "Report 3")

        var writer: OpaquePointer?
        precondition(sqlite3_open_v2(path, &writer, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(writer) }
        let insert = """
            INSERT INTO pipe_reports(task_id,attempt,kind,body,at)
            VALUES (\(active),1,'progress','New report','2030-01-01T00:00:00.000000+00:00')
            """
        precondition(sqlite3_exec(writer, insert, nil, nil, nil) == SQLITE_OK)
        let updated = try reader.snapshot(expanded, now: now).detail
        precondition(updated?.tasks.first?.reportCount == 4)
        precondition(updated?.expanded?.reports.map(\.body) == ["Report 3", "New report"])

        let reviewUpdate = "UPDATE pipe_tasks SET status='waiting_review' WHERE id=\(active)"
        precondition(sqlite3_exec(writer, reviewUpdate, nil, nil, nil) == SQLITE_OK)
        let reviewed = try reader.snapshot(BoardSelection(project: selection.project, pipe: pipe, filter: .needsReview,
                                                          taskLimit: 5, expandedTask: nil, reportLimit: 2), now: now)
        precondition(reviewed.pipes[0].waitingReview == 1 && reviewed.pipes[0].attentionKind == .review)
        precondition(reviewed.attention.first?.id == active && reviewed.activity["personal/reader-test"]?.waitingReview == 1)
        precondition(reviewed.detail?.tasks.map(\.id) == [active])

        let searched = try reader.snapshot(BoardSelection(project: selection.project, pipe: pipe, filter: .all,
                                                          search: "Archived", taskLimit: 5, expandedTask: nil,
                                                          reportLimit: 2), now: now).detail
        precondition(searched?.tasks.map(\.title) == ["Newer archive"])

        let drafts = try reader.snapshot(BoardSelection(project: selection.project, pipe: pipe, filter: .drafts,
                                                        taskLimit: 2, expandedTask: nil, reportLimit: 2)).detail
        precondition(drafts?.tasks.map(\.title) == ["Draft"])
        let legacy = try open(legacyPath).snapshot(BoardSelection(project: selection.project, pipe: legacyPipe,
                                                                  filter: .all, taskLimit: 2, expandedTask: 1,
                                                                  reportLimit: 2)).detail
        precondition(legacy?.tasks.first?.title == "Legacy")
        precondition(legacy?.tasks.first?.agent == nil && legacy?.tasks.first?.createdAt == nil)
        precondition(legacy?.expanded?.body == "Original brief")

        let probe = BoardReader.probeDatabase(at: path)
        precondition(probe == DatabaseProbe(pipes: 1, tasks: 3, attention: 1))
        precondition(BoardReader.probeDatabase(at: path + ".missing") == nil)
        let home = try reader.snapshot(BoardSelection(project: nil, pipe: nil, filter: .all,
                                                      taskLimit: 5, expandedTask: nil, reportLimit: 2), now: now)
        precondition(home.pipes.isEmpty && home.detail == nil)
        precondition(home.activity["personal/reader-test"]?.pipes == 1)
        precondition(home.attention.first?.id == active)
        let discovered = BoardEnvironment.discoverDatabases(projects: [], currentDB: path, savedCustom: [legacyPath])
        precondition(discovered.contains { $0.path == BoardEnvironment.standardized(path) && $0.tasks == 3 })
        precondition(discovered.contains { $0.path == BoardEnvironment.standardized(legacyPath) && $0.pipes == 1 })
    }

    private static func open(_ path: String) throws -> BoardReader {
        try BoardReader(path: path, identity: BoardReader.fileIdentity(at: path))
    }
}
