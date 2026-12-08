import SwiftUI

@MainActor
final class BoardUpdater: ObservableObject {
    static let shared = BoardUpdater()
    @Published private(set) var updating = false
    @Published private(set) var status: String?

    nonisolated static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "AIBoardReleaseVersion") as? String ?? "0.0.0"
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
struct BoardSettings: View {
    @ObservedObject var updater: BoardUpdater

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("Update…") { updater.update() }
                    .disabled(updater.updating)
                if updater.updating {
                    ProgressView().controlSize(.small)
                }
            }
            if let status = updater.status {
                Text(status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Divider()
            Text("Version \(BoardUpdater.version)")
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 255, alignment: .leading)
    }
}
