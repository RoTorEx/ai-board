import Foundation

/// Central path resolution shared identically by `AI Board.app`, `ai-board` CLI, and `ai-board mcp`.
/// Mirrors the Voxray single-home standard (`~/.ai-board/`, overridable via `AI_BOARD_HOME`).
public struct AIBoardPaths: Sendable, Equatable {
    public let home: URL
    public let boardDBOverride: URL?
    public let tacticalDBOverride: URL?

    public init(
        home: URL? = nil,
        boardDBOverride: URL? = nil,
        tasksDBOverride: URL? = nil,
        tacticalDBOverride: URL? = nil
    ) {
        if let home {
            self.home = home.standardizedFileURL
        } else if let envHome = ProcessInfo.processInfo.environment["AI_BOARD_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !envHome.isEmpty {
            self.home = URL(fileURLWithPath: (envHome as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        } else {
            self.home = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: ".ai-board", directoryHint: .isDirectory).standardizedFileURL
        }
        self.boardDBOverride = (boardDBOverride ?? tasksDBOverride)?.standardizedFileURL
        self.tacticalDBOverride = tacticalDBOverride?.standardizedFileURL
    }

    /// Primary AI Board database (`~/.ai-board/board.db`).
    public var boardDB: URL {
        if let boardDBOverride { return boardDBOverride }
        let env = ProcessInfo.processInfo.environment
        for key in ["AI_BOARD_DB", "AI_BOARD_FLOW_DB", "AI_BOARD_TASKS_DB", "AI_BOARD_PIPE_DB"] {
            if let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return Self.standardize(raw)
            }
        }
        return home.appending(path: "board.db")
    }

    /// Backwards-compatible property alias pointing to `boardDB`.
    public var tasksDB: URL { boardDB }

    /// Legacy terminal tactical board database (`~/.ai-board/tactical.db`).
    public var tacticalDB: URL {
        if let tacticalDBOverride { return tacticalDBOverride }
        if let raw = ProcessInfo.processInfo.environment["AI_BOARD_TACTICAL_DB"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return Self.standardize(raw)
        }
        return home.appending(path: "tactical.db")
    }

    public var configFile: URL { home.appending(path: "config.json") }

    public static var defaultHome: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".ai-board", directoryHint: .isDirectory).standardizedFileURL
    }

    public static var legacyToolbeltHome: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".toolbelt/ai-board", directoryHint: .isDirectory).standardizedFileURL
    }

    public static var legacyXDGHome: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".local/state/ai-board", directoryHint: .isDirectory).standardizedFileURL
    }

    public static var defaultHopBinary: URL {
        if let envHop = ProcessInfo.processInfo.environment["AI_BOARD_HOP"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !envHop.isEmpty {
            return standardize(envHop)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".toolbelt/hop/bin/hop").standardizedFileURL
    }

    public static func standardize(_ rawPath: String) -> URL {
        URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath).standardizedFileURL
    }

    public static func explicitTasksDBFromArguments(_ arguments: [String] = CommandLine.arguments) -> URL? {
        if let idx = arguments.firstIndex(of: "--db"), idx + 1 < arguments.count {
            return standardize(arguments[idx + 1])
        }
        if let idx = arguments.firstIndex(of: "--board-db"), idx + 1 < arguments.count {
            return standardize(arguments[idx + 1])
        }
        let env = ProcessInfo.processInfo.environment
        for key in ["AI_BOARD_DB", "AI_BOARD_FLOW_DB", "AI_BOARD_TASKS_DB", "AI_BOARD_PIPE_DB"] {
            if let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return standardize(raw)
            }
        }
        return nil
    }

    /// Resolves the canonical bundled `ai-board` executable path inside `AI Board.app`.
    public static func bundledCLIExecutable() -> URL? {
        let fm = FileManager.default
        if let bundleExec = Bundle.main.bundleURL
            .appending(path: "Contents/MacOS/ai-board").standardizedFileURL as URL?,
           Bundle.main.bundleURL.pathExtension == "app",
           fm.isExecutableFile(atPath: bundleExec.path) {
            return bundleExec
        }
        for appDir in ["/Applications/AI Board.app", "\(NSHomeDirectory())/Applications/AI Board.app"] {
            let candidate = URL(fileURLWithPath: appDir).appending(path: "Contents/MacOS/ai-board")
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    /// Standard CLI symlink target on PATH (`~/.local/bin/ai-board`).
    public static var standardCLILinkURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".local/bin/ai-board").standardizedFileURL
    }
}
