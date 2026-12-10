import Darwin
import Foundation

/// Crash-safe POSIX/APFS atomic file durability primitives (Voxray standard).
public enum FileSync {
    public static func fullSync(fileDescriptor fd: Int32, path: String = "") throws {
        while fcntl(fd, F_FULLFSYNC) == -1 {
            let code = errno
            if code == EINTR { continue }
            if code == ENOTSUP || code == EINVAL || code == ENOSYS {
                while fsync(fd) == -1 {
                    let fsyncErr = errno
                    if fsyncErr == EINTR { continue }
                    throw BoardError(message: "Failed to synchronize \(path): \(String(cString: strerror(fsyncErr)))")
                }
                return
            }
            throw BoardError(message: "Failed to synchronize \(path): \(String(cString: strerror(code)))")
        }
    }

    public static func syncDirectory(_ directory: URL) throws {
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        try? fullSync(fileDescriptor: fd, path: directory.path)
    }

    public static func atomicWrite(_ data: Data, to destination: URL, permissions: Int = 0o600) throws {
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let temp = parent.appending(path: ".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temp) }

        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(permissions))
        guard fd >= 0 else {
            throw BoardError(message: "Failed to create temporary file: \(String(cString: strerror(errno)))")
        }
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let count = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw BoardError(message: "Failed writing \(destination.path): \(String(cString: strerror(errno)))")
                    }
                    written += count
                }
            }
            try fullSync(fileDescriptor: fd, path: temp.path)
            close(fd)
        } catch {
            close(fd)
            throw error
        }

        if Darwin.rename(temp.path, destination.path) != 0 {
            throw BoardError(message: "Failed to replace \(destination.path): \(String(cString: strerror(errno)))")
        }
        try syncDirectory(parent)
    }
}
