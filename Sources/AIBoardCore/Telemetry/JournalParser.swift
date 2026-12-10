import Darwin
import Foundation

public struct ParsedJournalEvent: Equatable, Sendable {
    public let kind: String
    public let summary: String
    public let sourceHash: String
    public let createdAt: String?

    public init(kind: String, summary: String, sourceHash: String, createdAt: String? = nil) {
        self.kind = kind
        self.summary = summary
        self.sourceHash = sourceHash
        self.createdAt = createdAt
    }
}

public struct JournalParseResult: Equatable, Sendable {
    public let events: [ParsedJournalEvent]
    public let pendingTools: [String]
    public let turnComplete: Bool
    public let liveState: WorkerLiveState?
    public let activeTool: String?
    public let lastTimestamp: String?
}

public struct JournalDelta: Sendable {
    public let lines: [Data]
    public let newOffset: Int
    public let mtime: Date?
    public let readAnything: Bool
}

/// Pure 5-client incremental JSONL journal reader & sanitizer (Claude, Codex, Kimi, Qwen, Antigravity).
/// Strictly strips all raw tool outputs (`tool_result`, `function_call_output`, `GENERIC`, etc.).
public enum JournalParser {
    private static let vendorMap: [String: String] = [
        "claude": "claude",
        "claude code": "claude",
        "anthropic": "claude",
        "codex": "codex",
        "openai": "codex",
        "kimi": "kimi",
        "kimi code": "kimi",
        "qwen": "qwen",
        "qwen code": "qwen",
        "antigravity": "antigravity",
        "antigravity cli": "antigravity",
        "gemini": "antigravity"
    ]

    public static func clientFromVendor(_ vendor: String?) -> String? {
        guard let vendor else { return nil }
        let lower = vendor.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = vendorMap[lower] { return exact }
        for token in ["claude", "codex", "kimi", "qwen", "antigravity"] where lower.contains(token) {
            return token
        }
        return nil
    }

    public static func detectClient(path: URL, vendor: String? = nil) -> String {
        let text = path.path
        if text.contains(".claude/") { return "claude" }
        if text.contains(".codex/") { return "codex" }
        if text.contains(".kimi-code/") || path.lastPathComponent == "wire.jsonl" { return "kimi" }
        if text.contains(".qwen/") { return "qwen" }
        if text.contains("antigravity") || path.lastPathComponent == "transcript.jsonl" { return "antigravity" }
        if let mapped = clientFromVendor(vendor) { return mapped }

        if let handle = try? FileHandle(forReadingFrom: path) {
            defer { try? handle.close() }
            if let head = try? handle.read(upToCount: 65_536),
               let firstLine = head.split(separator: 0x0A, maxSplits: 1).first,
               let obj = try? JSONSerialization.jsonObject(with: Data(firstLine)) as? [String: Any] {
                let type = obj["type"] as? String ?? ""
                if ["session_meta", "response_item", "event_msg"].contains(type) { return "codex" }
                if obj["protocol_version"] != nil || ["metadata", "profile.bind", "turn.prompt"].contains(type) { return "kimi" }
                if ["USER_INPUT", "PLANNER_RESPONSE", "GENERIC"].contains(type) { return "antigravity" }
            }
        }
        return "claude"
    }

    public static func validRegularFile(_ rawPath: String?) -> URL? {
        guard let rawPath, !rawPath.isEmpty else { return nil }
        let expanded = (rawPath as NSString).expandingTildeInPath
        var st = stat()
        guard lstat(expanded, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
        return URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL
    }

    public static func resolveJournalPath(
        sessionID: String?,
        vendor: String? = nil,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        guard let sessionID else { return nil }
        let needle = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needle.count >= 4 else { return nil }
        let needleLower = needle.lowercased()
        let preferred = clientFromVendor(vendor)

        func search(clientFilter: String?) -> String? {
            var matches: [(Date, String)] = []
            let fm = FileManager.default
            let roots: [(String, URL)] = [
                ("codex", home.appending(path: ".codex/sessions")),
                ("codex", home.appending(path: ".codex/archived_sessions")),
                ("claude", home.appending(path: ".claude/projects")),
                ("kimi", home.appending(path: ".kimi-code/sessions")),
                ("qwen", home.appending(path: ".qwen/projects")),
                ("antigravity", home.appending(path: ".gemini/antigravity-cli/brain"))
            ]
            for (kind, root) in roots {
                if let clientFilter, clientFilter != kind { continue }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { continue }
                guard let enumerator = fm.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
                    options: [.skipsPackageDescendants]
                ) else { continue }
                while let url = enumerator.nextObject() as? URL {
                    guard url.pathExtension == "jsonl" else { continue }
                    if kind == "kimi" && url.lastPathComponent != "wire.jsonl" { continue }
                    if kind == "antigravity" && url.lastPathComponent != "transcript.jsonl" { continue }
                    guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                          vals.isRegularFile == true, vals.isSymbolicLink != true else { continue }
                    if url.path.lowercased().contains(needleLower) {
                        matches.append((vals.contentModificationDate ?? .distantPast, url.path))
                    }
                }
            }
            return matches.sorted { $0.0 > $1.0 }.first?.1
        }

        if let preferred, let found = search(clientFilter: preferred) { return found }
        return search(clientFilter: nil)
    }

    public static func readDelta(
        path: URL,
        offset: Int,
        maxBytes: Int = TelemetryLimits.journalTailBytes
    ) -> JournalDelta {
        let currentOffset = max(0, offset)
        let fd = open(path.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            return JournalDelta(lines: [], newOffset: currentOffset, mtime: nil, readAnything: false)
        }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            return JournalDelta(lines: [], newOffset: currentOffset, mtime: nil, readAnything: false)
        }
        let size = Int(info.st_size)
        let mtime = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)

        if size == 0 {
            return JournalDelta(lines: [], newOffset: 0, mtime: mtime, readAnything: false)
        }
        if size == currentOffset {
            return JournalDelta(lines: [], newOffset: currentOffset, mtime: mtime, readAnything: false)
        }

        let start: Int
        let jumped: Bool
        if currentOffset > size {
            start = max(size - maxBytes, 0)
            jumped = start > 0
        } else if size - currentOffset > maxBytes {
            start = size - maxBytes
            jumped = start > 0
        } else {
            start = currentOffset
            jumped = false
        }

        guard lseek(fd, off_t(start), SEEK_SET) >= 0 else {
            return JournalDelta(lines: [], newOffset: currentOffset, mtime: mtime, readAnything: false)
        }
        let toRead = size - start
        var buffer = Data(count: toRead)
        var totalRead = 0
        let ok: Bool = buffer.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress else { return false }
            while totalRead < toRead {
                let n = Darwin.read(fd, base.advanced(by: totalRead), toRead - totalRead)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { break }
                totalRead += n
            }
            return true
        }
        guard ok, totalRead > 0 else {
            return JournalDelta(lines: [], newOffset: currentOffset, mtime: mtime, readAnything: false)
        }
        buffer.count = totalRead

        let complete: Data
        let newOffset: Int
        if let lastNL = buffer.lastIndex(of: 0x0A) {
            let len = lastNL - buffer.startIndex + 1
            complete = buffer.prefix(len)
            newOffset = start + len
        } else {
            if buffer.count < maxBytes {
                return JournalDelta(lines: [], newOffset: jumped ? start : currentOffset, mtime: mtime, readAnything: false)
            }
            complete = buffer
            newOffset = start + buffer.count
        }

        var lines = complete.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
        if jumped && !lines.isEmpty {
            lines.removeFirst()
        }
        return JournalDelta(lines: lines, newOffset: newOffset, mtime: mtime, readAnything: true)
    }

    public static func formatToolSummary(name: Any?, input: Any?) -> String {
        let toolName = (name as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
        let cleanName = toolName.isEmpty ? "?" : toolName
        let arg = shortToolArg(input)
        let raw = arg.isEmpty ? cleanName : "\(cleanName)(\(arg))"
        return DomainValidation.clipText(raw, maxChars: TelemetryLimits.maxActiveToolChars)
    }

    private static func shortToolArg(_ raw: Any?) -> String {
        var dict = raw as? [String: Any]
        if dict == nil, let str = raw as? String {
            if let data = str.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                dict = parsed
            } else {
                return DomainValidation.clipText(str, maxChars: 80)
            }
        }
        guard let dict else { return "" }
        for key in ["command", "CommandLine", "cmd", "file_path", "path", "Path", "filePath", "query", "pattern"] {
            if let val = dict[key] as? String, !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return DomainValidation.clipText(val, maxChars: 80)
            }
        }
        return ""
    }

    public static func parseLines(
        _ lines: [Data],
        client: String,
        maxChars: Int = TelemetryLimits.maxThoughtSummaryChars
    ) -> JournalParseResult {
        var events: [ParsedJournalEvent] = []
        var pendingOrder: [String] = []
        var pendingMap: [String: String] = [:]
        var toolNames: [String: String] = [:]
        var turnComplete = false
        var liveState: WorkerLiveState?
        var activeTool: String?
        var lastTimestamp: String?
        var toolSeq = 0

        func addEvent(kind: String, summary: String, anchor: String, ts: String?) {
            let clipped = DomainValidation.clipText(summary, maxChars: maxChars)
            guard !clipped.isEmpty else { return }
            let hash = AIBoardHash.sha256Hex(["journal", client, kind, anchor, clipped])
            events.append(ParsedJournalEvent(kind: kind, summary: clipped, sourceHash: hash, createdAt: ts))
        }

        func startTool(id: String, summary: String, ts: String?) {
            if pendingMap[id] == nil { pendingOrder.append(id) }
            pendingMap[id] = summary
            toolNames[id] = summary
            addEvent(kind: "tool_start", summary: summary, anchor: id, ts: ts)
            liveState = .runningTool
            activeTool = summary
            turnComplete = false
        }

        func finishTool(id: String, isError: Bool, ts: String?) {
            let label = pendingMap.removeValue(forKey: id) ?? toolNames[id] ?? "tool"
            pendingOrder.removeAll { $0 == id }
            let statusLabel = isError ? "error" : "ok"
            addEvent(kind: "tool_done", summary: "\(label) (\(statusLabel))", anchor: id.isEmpty ? (ts ?? statusLabel) : id, ts: ts)
            activeTool = pendingOrder.last.flatMap { pendingMap[$0] }
            liveState = pendingOrder.isEmpty ? .thinking : .runningTool
            turnComplete = false
        }

        func finishTurn() {
            pendingOrder.removeAll()
            pendingMap.removeAll()
            activeTool = nil
            liveState = .idle
            turnComplete = true
        }

        for rawLine in lines {
            guard let item = try? JSONSerialization.jsonObject(with: rawLine) as? [String: Any] else { continue }
            let rawTS = (item["timestamp"] as? String) ?? (item["created_at"] as? String)
            let ts = (rawTS?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? rawTS : nil
            if let ts { lastTimestamp = ts }

            switch client {
            case "claude":
                let kind = item["type"] as? String ?? ""
                guard (kind == "user" || kind == "assistant"), let msg = item["message"] as? [String: Any] else { continue }
                if let content = msg["content"] as? [[String: Any]] {
                    for part in content {
                        let ptype = part["type"] as? String ?? ""
                        if ptype == "thinking", let text = part["thinking"] as? String {
                            let clipped = DomainValidation.clipText(text, maxChars: maxChars)
                            if !clipped.isEmpty {
                                addEvent(kind: "thinking", summary: clipped, anchor: ts ?? "", ts: ts)
                                liveState = .thinking
                                turnComplete = false
                            }
                        } else if ptype == "text", kind == "assistant", let text = part["text"] as? String {
                            let clipped = DomainValidation.clipText(text, maxChars: maxChars)
                            if !clipped.isEmpty {
                                addEvent(kind: "assistant_note", summary: clipped, anchor: ts ?? "", ts: ts)
                                liveState = .thinking
                            }
                        } else if ptype == "tool_use" {
                            toolSeq += 1
                            let tid = (part["id"] as? String) ?? "claude-\(toolSeq)"
                            startTool(id: tid, summary: formatToolSummary(name: part["name"], input: part["input"]), ts: ts)
                        } else if ptype == "tool_result" {
                            // Strictly ignore tool_result content/stdout.
                            let tid = (part["tool_use_id"] as? String) ?? ""
                            let isErr = (part["is_error"] as? Bool) == true
                            finishTool(id: tid, isError: isErr, ts: ts)
                        }
                    }
                }
                if kind == "assistant", (msg["stop_reason"] as? String) == "end_turn" {
                    finishTurn()
                }

            case "codex":
                let itype = item["type"] as? String ?? ""
                guard let body = item["payload"] as? [String: Any] else { continue }
                if itype == "event_msg" {
                    let ev = body["type"] as? String ?? ""
                    if ev == "task_started" {
                        turnComplete = false
                        liveState = .thinking
                    } else if ev == "task_complete" || ev == "turn_aborted" {
                        finishTurn()
                    }
                } else if itype == "response_item" {
                    let btype = body["type"] as? String ?? ""
                    if btype == "reasoning", let summaries = body["summary"] as? [[String: Any]] {
                        for s in summaries {
                            if let text = s["text"] as? String {
                                let clipped = DomainValidation.clipText(text, maxChars: maxChars)
                                if !clipped.isEmpty {
                                    addEvent(kind: "thinking", summary: clipped, anchor: ts ?? "", ts: ts)
                                    liveState = .thinking
                                    turnComplete = false
                                }
                            }
                        }
                    } else if btype == "message", (body["role"] as? String) == "assistant",
                              let content = body["content"] as? [[String: Any]] {
                        for part in content {
                            if let text = part["text"] as? String {
                                let clipped = DomainValidation.clipText(text, maxChars: maxChars)
                                if !clipped.isEmpty {
                                    addEvent(kind: "assistant_note", summary: clipped, anchor: ts ?? "", ts: ts)
                                    liveState = .thinking
                                }
                            }
                        }
                    } else if btype == "function_call" || btype == "custom_tool_call" {
                        toolSeq += 1
                        let cid = (body["call_id"] as? String) ?? "codex-\(toolSeq)"
                        startTool(id: cid, summary: formatToolSummary(name: body["name"], input: body["arguments"]), ts: ts)
                    } else if btype == "function_call_output" || btype == "custom_tool_call_output" {
                        // Strictly ignore raw tool output body.
                        let cid = (body["call_id"] as? String) ?? ""
                        finishTool(id: cid, isError: false, ts: ts)
                    }
                }

            case "kimi":
                let itype = item["type"] as? String ?? ""
                if itype == "turn.prompt" {
                    turnComplete = false
                    liveState = .thinking
                } else if itype == "turn.ended" || itype == "prompt.completed" {
                    finishTurn()
                } else if itype == "context.append_loop_event", let ev = item["event"] as? [String: Any] {
                    let evType = ev["type"] as? String ?? ""
                    if evType == "content.part", let part = ev["part"] as? [String: Any] {
                        let pt = part["type"] as? String ?? ""
                        if pt == "think", let text = part["think"] as? String {
                            let clipped = DomainValidation.clipText(text, maxChars: maxChars)
                            if !clipped.isEmpty {
                                addEvent(kind: "thinking", summary: clipped, anchor: ts ?? "", ts: ts)
                                liveState = .thinking
                                turnComplete = false
                            }
                        } else if pt == "text", let text = part["text"] as? String {
                            let clipped = DomainValidation.clipText(text, maxChars: maxChars)
                            if !clipped.isEmpty {
                                addEvent(kind: "assistant_note", summary: clipped, anchor: ts ?? "", ts: ts)
                            }
                        }
                    } else if evType == "tool.call" {
                        toolSeq += 1
                        let tid = (ev["id"] as? String) ?? "kimi-\(toolSeq)"
                        startTool(id: tid, summary: formatToolSummary(name: ev["name"], input: ev["arguments"]), ts: ts)
                    } else if evType == "tool.result" {
                        let tid = (ev["toolCallId"] as? String) ?? (ev["id"] as? String) ?? ""
                        let isErr = (ev["isError"] as? Bool) == true || (ev["is_error"] as? Bool) == true
                        finishTool(id: tid, isError: isErr, ts: ts)
                    }
                }

            case "antigravity":
                let itype = item["type"] as? String ?? ""
                if itype == "USER_INPUT" {
                    turnComplete = false
                    liveState = .thinking
                } else if itype == "PLANNER_RESPONSE" {
                    let stepIdx = (item["step_index"] as? Int) ?? toolSeq
                    if let thinking = item["thinking"] as? String, !thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        addEvent(kind: "thinking", summary: thinking, anchor: "step:\(stepIdx):\(ts ?? "")", ts: ts)
                        liveState = .thinking
                        turnComplete = false
                    }
                    let tc = (item["tool_calls"] as? [[String: Any]]) ?? []
                    if !tc.isEmpty {
                        for (idx, call) in tc.enumerated() {
                            toolSeq += 1
                            let tid = "\(stepIdx):\(idx)"
                            startTool(id: tid, summary: formatToolSummary(name: call["name"], input: call["args"]), ts: ts)
                        }
                    }
                    if let text = item["content"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        addEvent(kind: "assistant_note", summary: text, anchor: "step:\(stepIdx):\(ts ?? "")", ts: ts)
                        liveState = .thinking
                        if tc.isEmpty && (item["status"] as? String) == "DONE" {
                            finishTurn()
                        }
                    }
                } else if itype == "GENERIC" {
                    // Strictly ignore GENERIC raw tool output.
                    let oldestID = pendingOrder.first ?? ""
                    finishTool(id: oldestID, isError: false, ts: ts)
                }

            default:
                // Qwen / generic JSONL format
                let msg = item["message"] as? [String: Any]
                let role = (item["role"] as? String) ?? (msg?["role"] as? String) ?? (item["type"] as? String) ?? ""
                let rawContent = item["content"] ?? msg?["content"]
                if let content = rawContent as? [[String: Any]] {
                    for part in content {
                        let ptype = part["type"] as? String ?? ""
                        if ptype == "thinking" || ptype == "thought" {
                            let text = (part["thinking"] as? String) ?? (part["text"] as? String) ?? ""
                            let clipped = DomainValidation.clipText(text, maxChars: maxChars)
                            if !clipped.isEmpty {
                                addEvent(kind: "thinking", summary: clipped, anchor: ts ?? "", ts: ts)
                                liveState = .thinking
                                turnComplete = false
                            }
                        } else if ptype == "text", role == "assistant", let text = part["text"] as? String {
                            let clipped = DomainValidation.clipText(text, maxChars: maxChars)
                            if !clipped.isEmpty {
                                addEvent(kind: "assistant_note", summary: clipped, anchor: ts ?? "", ts: ts)
                            }
                        } else if ptype == "tool_use" || ptype == "function_call" {
                            toolSeq += 1
                            let tid = (part["id"] as? String) ?? (part["call_id"] as? String) ?? "qwen-\(toolSeq)"
                            startTool(id: tid, summary: formatToolSummary(name: part["name"], input: part["input"] ?? part["arguments"]), ts: ts)
                        } else if ptype == "tool_result" || ptype == "function_call_output" {
                            let tid = (part["tool_use_id"] as? String) ?? (part["call_id"] as? String) ?? ""
                            let isErr = (part["is_error"] as? Bool) == true || (part["isError"] as? Bool) == true
                            finishTool(id: tid, isError: isErr, ts: ts)
                        }
                    }
                    if role == "assistant", (msg?["stop_reason"] as? String) == "end_turn" {
                        finishTurn()
                    }
                } else if let text = rawContent as? String, role == "assistant" {
                    let clipped = DomainValidation.clipText(text, maxChars: maxChars)
                    if !clipped.isEmpty {
                        addEvent(kind: "assistant_note", summary: clipped, anchor: ts ?? "", ts: ts)
                        finishTurn()
                    }
                }
            }
        }

        return JournalParseResult(
            events: events,
            pendingTools: pendingOrder.compactMap { pendingMap[$0] },
            turnComplete: turnComplete,
            liveState: liveState,
            activeTool: activeTool,
            lastTimestamp: lastTimestamp
        )
    }
}
