import Darwin
import Foundation

public enum FileSecurity {
    public static let allowedPrivateInputModes: Set<mode_t> = [0o400, 0o600]

    public static func createPrivateDirectory(at url: URL) throws {
        let path = url.standardizedFileURL.path
        var info = stat()
        if lstat(path, &info) == 0 {
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFDIR else {
                throw PiplyError(
                    code: .permissionDenied,
                    message: "Expected directory at '\(path)', found non-directory."
                )
            }
            guard info.st_uid == getuid() else {
                throw PiplyError(
                    code: .permissionDenied,
                    message: "Directory '\(path)' is not owned by current user."
                )
            }
            if (info.st_mode & 0o7777) != 0o700 {
                guard chmod(path, 0o700) == 0 else {
                    throw PiplyError(
                        code: .permissionDenied,
                        message: "Failed to set mode 0700 on '\(path)': \(String(cString: strerror(errno)))"
                    )
                }
            }
            return
        }
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard chmod(path, 0o700) == 0 else {
            throw PiplyError(
                code: .permissionDenied,
                message: "Failed to enforce mode 0700 on '\(path)': \(String(cString: strerror(errno)))"
            )
        }
    }

    /// Strictly validates an external private file: regular, non-symlink, current UID, mode in {0400, 0600}.
    public static func validatePrivateRegularFile(at url: URL) throws {
        let path = url.standardizedFileURL.path
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw PiplyError(
                code: .notFound,
                message: "Private file not found at '\(path)'."
            )
        }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG else {
            throw PiplyError(
                code: .permissionDenied,
                message: "Private file '\(path)' must be a regular non-symlink file."
            )
        }
        guard info.st_uid == getuid() else {
            throw PiplyError(
                code: .permissionDenied,
                message: "Private file '\(path)' must be owned by current user."
            )
        }
        let perms = info.st_mode & 0o7777
        guard allowedPrivateInputModes.contains(perms) else {
            let octal = String(perms, radix: 8)
            throw PiplyError(
                code: .permissionDenied,
                message: "Private file '\(path)' has mode 0\(octal); only 0400 or 0600 is permitted."
            )
        }
    }

    public static func validateContainedPath(_ target: URL, inside root: URL) throws -> URL {
        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedTarget = target.standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        guard resolvedTarget.path == resolvedRoot.path || resolvedTarget.path.hasPrefix(rootPrefix) else {
            throw PiplyError(
                code: .permissionDenied,
                message: "Path '\(resolvedTarget.path)' escapes root '\(resolvedRoot.path)'."
            )
        }
        return resolvedTarget
    }
}

public enum AtomicFileWriter {
    public static func writePrivate(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileSecurity.createPrivateDirectory(at: dir)
        let tmpName = ".\(url.lastPathComponent).tmp.\(UUID().uuidString.lowercased())"
        let tmpURL = dir.appendingPathComponent(tmpName)

        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw PiplyError(
                code: .runtimeError,
                message: "Failed to open temporary file '\(tmpURL.path)': \(String(cString: strerror(errno)))"
            )
        }

        var writtenOK = false
        defer {
            close(fd)
            if !writtenOK {
                unlink(tmpURL.path)
            }
        }

        guard fchmod(fd, 0o600) == 0 else {
            throw PiplyError(
                code: .permissionDenied,
                message: "Failed to set mode 0600 on '\(tmpURL.path)': \(String(cString: strerror(errno)))"
            )
        }

        try writeAll(data, fd: fd, path: tmpURL.path)

        guard fsync(fd) == 0 else {
            throw PiplyError(
                code: .runtimeError,
                message: "fsync failed for '\(tmpURL.path)': \(String(cString: strerror(errno)))"
            )
        }
        guard rename(tmpURL.path, url.path) == 0 else {
            throw PiplyError(
                code: .runtimeError,
                message: "Atomic rename to '\(url.path)' failed: \(String(cString: strerror(errno)))"
            )
        }
        writtenOK = true
    }

    private static func writeAll(_ data: Data, fd: Int32, path: String) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw PiplyError(
                        code: .runtimeError,
                        message: "Write failed for '\(path)': \(String(cString: strerror(errno)))"
                    )
                }
                offset += written
                remaining -= written
            }
        }
    }
}

public final class FileLock: @unchecked Sendable {
    private let fd: Int32
    private var released = false

    private init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        release()
    }

    public func release() {
        guard !released else { return }
        released = true
        flock(fd, LOCK_UN)
        close(fd)
    }

    public static func acquire(at url: URL, nonBlocking: Bool = false) throws -> FileLock? {
        try FileSecurity.createPrivateDirectory(at: url.deletingLastPathComponent())
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw PiplyError(
                code: .permissionDenied,
                message: "Unable to open lock '\(url.path)': \(String(cString: strerror(errno)))"
            )
        }
        _ = fchmod(fd, 0o600)
        let flags = nonBlocking ? (LOCK_EX | LOCK_NB) : LOCK_EX
        while flock(fd, flags) != 0 {
            if errno == EINTR { continue }
            if nonBlocking && errno == EWOULDBLOCK {
                close(fd)
                return nil
            }
            let err = errno
            close(fd)
            throw PiplyError(
                code: .runtimeError,
                message: "Failed to acquire lock '\(url.path)': \(String(cString: strerror(err)))"
            )
        }
        return FileLock(fd: fd)
    }

    public static func withLock<T>(at url: URL, body: () throws -> T) throws -> T {
        guard let lock = try acquire(at: url, nonBlocking: false) else {
            throw PiplyError(code: .runtimeError, message: "Lock unavailable at '\(url.path)'.")
        }
        defer { lock.release() }
        return try body()
    }

    public static func withLock<T>(at url: URL, timeoutSec: Double, body: () throws -> T) throws -> T {
        let deadline = Date().addingTimeInterval(max(0.0, timeoutSec))
        while true {
            if let lock = try acquire(at: url, nonBlocking: true) {
                defer { lock.release() }
                return try body()
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                throw PiplyError(
                    code: .requestConflict,
                    message: "Timed out acquiring lock '\(url.lastPathComponent)'."
                )
            }
            Thread.sleep(forTimeInterval: min(0.02, remaining))
        }
    }
}

/// Owner-scoped commit barrier synchronizing shutdown revocation with in-flight irreversible writes (R4-P1-03).
public final class OwnerWriteLease: @unchecked Sendable {
    private let condition = NSCondition()
    private var revoked = false
    private var activeWriters = 0

    public init() {}

    public var isRevoked: Bool {
        condition.lock()
        defer { condition.unlock() }
        return revoked
    }

    public func revoke() {
        condition.lock()
        revoked = true
        condition.broadcast()
        condition.unlock()
    }

    @discardableResult
    public func revokeAndDrain(timeoutSec: Double = 4.0) -> Bool {
        let deadline = Date().addingTimeInterval(max(0.05, timeoutSec))
        condition.lock()
        revoked = true
        while activeWriters > 0 {
            if !condition.wait(until: deadline) {
                break
            }
        }
        let drained = activeWriters == 0
        condition.unlock()
        return drained
    }

    public func requireActive() throws {
        guard !isRevoked else {
            throw PiplyError(
                code: .requestConflict,
                message: "Owner write authority was revoked during shutdown."
            )
        }
    }

    public func withWriteAuthority<T>(_ body: () throws -> T) throws -> T {
        condition.lock()
        guard !revoked else {
            condition.unlock()
            throw PiplyError(
                code: .requestConflict,
                message: "Owner write authority was revoked during shutdown."
            )
        }
        activeWriters += 1
        condition.unlock()
        defer {
            condition.lock()
            activeWriters -= 1
            if activeWriters == 0 {
                condition.broadcast()
            }
            condition.unlock()
        }
        return try body()
    }

    public static func run<T>(_ lease: OwnerWriteLease?, _ body: () throws -> T) throws -> T {
        guard let lease else { return try body() }
        return try lease.withWriteAuthority(body)
    }
}
