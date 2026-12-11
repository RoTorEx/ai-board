import CryptoKit
import Darwin
import Foundation
import Security

public enum AIBoardMetadata {
    public static let version = "0.3.0"
    public static let displayName = "AI Board"
    public static let bundleIdentifier = "com.rotorex.aiboard.desktop"
}

/// Thread-safe, monotonic RFC 9562 UUIDv7 generator (48-bit Unix ms timestamp + 12-bit monotonic seq + 62-bit CSPRNG).
/// Strictly lowercase canonical strings (`xxxxxxxx-xxxx-7xxx-yxxx-xxxxxxxxxxxx`), lexicographically time-sortable.
public enum UUIDv7 {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var lastMs: UInt64 = 0
        var seq: UInt16 = 0
    }
    private static let state = State()

    public static func generate(now: Date = Date()) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, 16, &bytes) != errSecSuccess {
            for idx in 0..<16 { bytes[idx] = UInt8.random(in: 0...255) }
        }

        let currentMs = UInt64(max(0, floor(now.timeIntervalSince1970 * 1000.0)))
        let ms: UInt64
        let seq: UInt16

        state.lock.lock()
        if currentMs > state.lastMs {
            state.lastMs = currentMs
            state.seq = (UInt16(bytes[6] & 0x0F) << 8) | UInt16(bytes[7])
            // Keep room for monotonic increments within the same millisecond.
            state.seq &= 0x07FF
        } else {
            state.seq &+= 1
            if state.seq > 0x0FFF {
                state.lastMs &+= 1
                state.seq = 0
            }
        }
        ms = state.lastMs
        seq = state.seq
        state.lock.unlock()

        bytes[0] = UInt8((ms >> 40) & 0xFF)
        bytes[1] = UInt8((ms >> 32) & 0xFF)
        bytes[2] = UInt8((ms >> 24) & 0xFF)
        bytes[3] = UInt8((ms >> 16) & 0xFF)
        bytes[4] = UInt8((ms >> 8) & 0xFF)
        bytes[5] = UInt8(ms & 0xFF)

        // Version 7 (0111) + top 4 bits of 12-bit sequence
        bytes[6] = 0x70 | UInt8((seq >> 8) & 0x0F)
        bytes[7] = UInt8(seq & 0xFF)

        // RFC 9562 variant (10xx)
        bytes[8] = (bytes[8] & 0x3F) | 0x80

        return String(
            format: "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5],
            bytes[6], bytes[7],
            bytes[8], bytes[9],
            bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )
    }

    public static func isUUID(_ value: String) -> Bool {
        let s = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count == 36 else { return false }
        return UUID(uuidString: s) != nil
    }
}

/// Distributed notifications keeping `AI Board.app` instantly in sync with `ai-board` CLI and `ai-board mcp`.
public enum AIBoardIPC {
    public static let boardChangedNotificationName = Notification.Name("com.rotorex.aiboard.desktop.ipc.boardChanged")

    public static func postBoardChanged() {
        DistributedNotificationCenter.default().postNotificationName(
            boardChangedNotificationName,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}

/// Thread-safe UTC ISO8601 timestamp helpers matching Python `utcstamp` precision.
public enum AIBoardTime {
    public static func utcStamp(_ date: Date = Date()) -> String {
        let seconds = date.timeIntervalSince1970
        let whole = floor(seconds)
        let micros = Int(((seconds - whole) * 1_000_000.0).rounded())
        var secTime = time_t(whole)
        var adjustedMicros = micros
        if adjustedMicros >= 1_000_000 {
            secTime += 1
            adjustedMicros -= 1_000_000
        } else if adjustedMicros < 0 {
            secTime -= 1
            adjustedMicros += 1_000_000
        }
        var tmVal = tm()
        gmtime_r(&secTime, &tmVal)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%06d+00:00",
            tmVal.tm_year + 1900,
            tmVal.tm_mon + 1,
            tmVal.tm_mday,
            tmVal.tm_hour,
            tmVal.tm_min,
            tmVal.tm_sec,
            adjustedMicros
        )
    }

    public static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fractional.date(from: raw) { return d }
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        return whole.date(from: raw)
    }

    public static func formatWarsaw(_ raw: String) -> String {
        guard let date = parseISO8601(raw) else { return raw }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Europe/Warsaw") ?? .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm zzz"
        return formatter.string(from: date)
    }

    public static func warsawDay(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Europe/Warsaw") ?? .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

/// Leak-free subprocess execution with explicit Pipe closure and SIGTERM -> SIGKILL timeout guard.
public enum SubprocessRunner {
    public struct Output: Sendable {
        public let stdout: Data
        public let stderr: Data
        public let status: Int32
    }

    public static func run(
        executable: URL,
        arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String]? = nil,
        captureStderr: Bool = false,
        timeoutSeconds: TimeInterval = 10
    ) throws -> Output {
        let process = Process()
        let outPipe = Pipe()
        let errPipe = captureStderr ? Pipe() : nil

        process.executableURL = executable
        process.arguments = arguments
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        if let environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe ?? FileHandle.nullDevice

        let outRead = outPipe.fileHandleForReading
        let outWrite = outPipe.fileHandleForWriting
        let errRead = errPipe?.fileHandleForReading
        let errWrite = errPipe?.fileHandleForWriting
        defer {
            try? outRead.close()
            try? errRead?.close()
        }

        try process.run()
        try? outWrite.close()
        try? errWrite?.close()

        let timedOut = LockedFlag()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + timeoutSeconds)
        timer.setEventHandler {
            if process.isRunning {
                timedOut.set()
                process.terminate()
                let pid = process.processIdentifier
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
                    if process.isRunning && pid > 0 {
                        kill(pid, SIGKILL)
                    }
                }
            }
        }
        timer.resume()
        defer { timer.cancel() }

        let stdoutData = outRead.readDataToEndOfFile()
        let stderrData = errRead?.readDataToEndOfFile() ?? Data()
        process.waitUntilExit()

        if timedOut.value {
            throw BoardError(message: "Command timed out after \(Int(timeoutSeconds))s.")
        }
        return Output(stdout: stdoutData, stderr: stderrData, status: process.terminationStatus)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

public enum AIBoardHash {
    public static func sha256Hex(_ parts: [String]) -> String {
        var hasher = SHA256()
        for part in parts {
            hasher.update(data: Data(part.utf8))
            hasher.update(data: Data([0x1F]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
