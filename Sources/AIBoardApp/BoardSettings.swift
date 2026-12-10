import AIBoardCore
import AppKit
import SwiftUI

@MainActor
struct DatabaseSwitcherView: View {
    let databases: [DiscoveredDatabase]
    let currentPath: String
    let select: (String) -> Void
    let rescan: () -> Void
    let chooseFile: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Databases").font(.headline)
                Spacer()
                Button(action: rescan) {
                    Label("Rescan", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Rescan ~/.ai-board, legacy paths, and Hop projects")
                Button("Open File…", action: chooseFile)
                    .controlSize(.small)
            }
            if databases.isEmpty {
                Text("No databases found yet.").font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(databases) { entry in
                            let active = entry.path == currentPath
                            Button {
                                select(entry.path)
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(entry.label).font(.callout.weight(active ? .semibold : .medium))
                                            Text(entry.source)
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(.quaternary, in: Capsule())
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(entry.displayPath)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text(entry.summary)
                                            .font(.caption2)
                                            .foregroundStyle(entry.attention > 0 ? .purple : .secondary)
                                    }
                                    Spacer(minLength: 4)
                                    if active {
                                        Image(systemName: "checkmark").foregroundStyle(.tint)
                                    }
                                }
                                .padding(7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(active ? Color.accentColor.opacity(0.10) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
    }
}

@MainActor
struct BoardSettings: View {
    @ObservedObject var model: BoardModel
    @State private var cliMessage: String?
    @State private var importMessage: String?
    @State private var working = false

    private var hasLegacyToolbeltDB: Bool {
        FileManager.default.fileExists(atPath: AIBoardPaths.legacyToolbeltHome.appending(path: "tasks.db").path)
            || FileManager.default.fileExists(atPath: AIBoardPaths.legacyToolbeltHome.appending(path: "board.db").path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DatabaseSwitcherView(
                databases: model.databases,
                currentPath: model.databasePath,
                select: { path in Task { await model.selectDatabase(path) } },
                rescan: { Task { await model.refreshEnvironment() } },
                chooseFile: { openDatabasePanel() }
            )
            HStack(spacing: 8) {
                Button("Reveal Active DB") {
                    let url = URL(fileURLWithPath: model.databasePath)
                    if FileManager.default.fileExists(atPath: url.path) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } else {
                        NSWorkspace.shared.open(url.deletingLastPathComponent())
                    }
                }
                .controlSize(.small)
                if hasLegacyToolbeltDB {
                    Button("Import ~/.toolbelt DBs") { importLegacy() }
                        .controlSize(.small)
                        .disabled(working)
                }
                Spacer()
            }
            if let importMessage {
                Text(importMessage).font(.caption).foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Bundled CLI & MCP").font(.headline)
                    Spacer()
                    if let cli = model.cliStatus {
                        Text(cli.isLinked ? "Linked" : "Not Linked")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((cli.isLinked ? Color.green : Color.orange).opacity(0.16), in: Capsule())
                            .foregroundStyle(cli.isLinked ? .green : .orange)
                    }
                }
                if let cli = model.cliStatus {
                    Text(cli.displayLinkPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text("Native Swift CLI bundled inside AI Board.app (v\(cli.appVersion))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Button(cli.isLinked ? "Re-link ~/.local/bin/ai-board" : "Link ~/.local/bin/ai-board") {
                        linkCLI()
                    }
                    .controlSize(.small)
                    .disabled(working || cli.bundledPath == nil)
                }
                if let cliMessage {
                    Text(cliMessage).font(.caption).foregroundStyle(.secondary)
                }
            }

            Divider()

            HStack {
                Text("Home: ~/.ai-board")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Version \(AIBoardMetadata.version)")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 360, alignment: .leading)
        .task { await model.refreshEnvironment() }
    }

    private func linkCLI() {
        working = true
        cliMessage = nil
        Task {
            defer { working = false }
            do {
                let path = try await model.linkCLI()
                cliMessage = "Linked at \(path)"
            } catch {
                cliMessage = error.localizedDescription
            }
        }
    }

    private func importLegacy() {
        working = true
        importMessage = nil
        Task {
            defer { working = false }
            do {
                importMessage = try await model.importLegacyDatabases()
            } catch {
                importMessage = error.localizedDescription
            }
        }
    }

    private func openDatabasePanel() {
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
}
