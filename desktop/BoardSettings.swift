import AppKit
import SwiftUI

@MainActor
final class BoardUpdater: ObservableObject {
    static let shared = BoardUpdater()
    @Published private(set) var updating = false
    @Published private(set) var status: String?

    nonisolated static var version: String {
        BoardEnvironment.appVersion
    }

    func update() {
        guard !updating else { return }
        updating = true
        status = "Checking for updates…"
        Task {
            defer { updating = false }
            do {
                status = try await Task.detached { try Self.runInstaller() }.value
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private nonisolated static func runInstaller() throws -> String {
        let bundle = Bundle.main
        guard bundle.bundleURL.lastPathComponent == "AI Board.app",
              let installer = bundle.url(forResource: "install", withExtension: "py") else {
            throw BoardError(message: "Open the installed AI Board.app to update it.")
        }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [installer.path, "--install-dir", bundle.bundleURL.deletingLastPathComponent().path,
                             "--if-newer", version]
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw BoardError(message: message.isEmpty ? "The update failed." : message)
        }
        return message
    }
}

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
                .help("Rescan Toolbelt, public home, legacy paths, and Hop projects")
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
    @ObservedObject var updater: BoardUpdater
    @ObservedObject var model: BoardModel
    @State private var installingCLI = false
    @State private var cliMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DatabaseSwitcherView(
                databases: model.databases,
                currentPath: model.databasePath,
                select: { path in Task { await model.selectDatabase(path) } },
                rescan: { Task { await model.refreshEnvironment() } },
                chooseFile: { openDatabasePanel() }
            )
            HStack {
                Button("Reveal Active DB in Finder") {
                    let url = URL(fileURLWithPath: model.databasePath)
                    if FileManager.default.fileExists(atPath: url.path) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } else {
                        NSWorkspace.shared.open(url.deletingLastPathComponent())
                    }
                }
                .controlSize(.small)
                Spacer()
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Agent CLI").font(.headline)
                    Spacer()
                    if let cli = model.cliStatus {
                        Text(cli.isCurrent ? "Synced" : (cli.installedPath == nil ? "Not Installed" : "Outdated"))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((cli.isCurrent ? Color.green : Color.orange).opacity(0.16), in: Capsule())
                            .foregroundStyle(cli.isCurrent ? .green : .orange)
                    }
                }
                if let cli = model.cliStatus {
                    Text(cli.displayInstalledPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if let installedVersion = cli.installedVersion {
                        Text("CLI \(installedVersion) · App \(cli.appVersion)")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Button(cli.toolbeltAvailable ? "Install / Sync to Toolbelt" : "Install / Sync to ~/.ai-board") {
                            installCLI(toToolbelt: cli.toolbeltAvailable)
                        }
                        .controlSize(.small)
                        .disabled(installingCLI)
                        if installingCLI { ProgressView().controlSize(.small) }
                    }
                }
                if let cliMessage {
                    Text(cliMessage).font(.caption).foregroundStyle(.secondary)
                }
            }

            Divider()

            HStack {
                Button("Update App…") { updater.update() }
                    .controlSize(.small)
                    .disabled(updater.updating)
                if updater.updating {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Text("Version \(BoardUpdater.version)")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if let status = updater.status {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 360, alignment: .leading)
        .task { await model.refreshEnvironment() }
    }

    private func installCLI(toToolbelt: Bool) {
        installingCLI = true
        cliMessage = nil
        Task {
            defer { installingCLI = false }
            do {
                let installed = try await model.installCLI(toToolbelt: toToolbelt)
                cliMessage = "Installed at \(installed)"
            } catch {
                cliMessage = error.localizedDescription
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
