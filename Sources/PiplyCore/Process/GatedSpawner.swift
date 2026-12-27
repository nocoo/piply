import Darwin
import Foundation
import PiplySpawnBridge

public struct GatedSpawnRequest: Sendable, Equatable {
    public let executablePath: String
    public let arguments: [String]
    public let workingDirectory: String
    public let environment: [String: String]
    public let logPath: String
    public let discardStdio: Bool

    public init(
        executablePath: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String],
        logPath: String,
        discardStdio: Bool
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.logPath = logPath
        self.discardStdio = discardStdio
    }
}

public final class PendingGatedProcess: @unchecked Sendable {
    public let pid: Int32
    private let lock = NSLock()
    private var goWriteFd: Int32
    private var errReadFd: Int32
    private var consumed = false

    fileprivate init(pid: Int32, goWriteFd: Int32, errReadFd: Int32) {
        self.pid = pid
        self.goWriteFd = goWriteFd
        self.errReadFd = errReadFd
    }

    deinit {
        if let fds = takeHandles() {
            _ = piply_gated_spawn_abort(pid, fds.goFd, fds.errFd)
        }
    }

    fileprivate func takeHandles() -> (goFd: Int32, errFd: Int32)? {
        lock.lock()
        defer { lock.unlock() }
        guard !consumed else { return nil }
        consumed = true
        let fds = (goWriteFd, errReadFd)
        goWriteFd = -1
        errReadFd = -1
        return fds
    }
}

public struct GatedSpawner: Sendable {
    public init() {}

    public func begin(request: GatedSpawnRequest) throws -> PendingGatedProcess {
        if !request.discardStdio && !request.logPath.isEmpty {
            let logDir = URL(fileURLWithPath: request.logPath).deletingLastPathComponent()
            try FileSecurity.createPrivateDirectory(at: logDir)
        }
        let argv = makeCStringArray(request.arguments)
        let envStrings = request.environment.map { "\($0.key)=\($0.value)" }.sorted()
        let envp = makeCStringArray(envStrings)
        let exeC = strdup(request.executablePath)
        let cwdC = strdup(request.workingDirectory)
        let logC = strdup(request.logPath)
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
            free(exeC)
            free(cwdC)
            free(logC)
        }

        var pid: pid_t = 0
        var goFd: Int32 = -1
        var errFd: Int32 = -1
        let rc = argv.withUnsafeBufferPointer { argvBuf in
            envp.withUnsafeBufferPointer { envpBuf in
                var spec = piply_spawn_spec_t(
                    executable: exeC,
                    argv: argvBuf.baseAddress,
                    envp: envpBuf.baseAddress,
                    cwd: cwdC,
                    log_path: logC,
                    discard_stdio: request.discardStdio
                )
                return piply_gated_spawn_begin(&spec, &pid, &goFd, &errFd)
            }
        }
        guard rc == 0 else {
            throw PiplyError(
                code: .runtimeError,
                message: "Gated spawn begin failed for '\(request.executablePath)': \(String(cString: strerror(rc)))"
            )
        }
        return PendingGatedProcess(pid: pid, goWriteFd: goFd, errReadFd: errFd)
    }

    public func commit(pending: PendingGatedProcess) throws {
        guard let fds = pending.takeHandles() else {
            throw PiplyError(code: .runtimeError, message: "Pending gated process was already consumed.")
        }
        var execErrno: Int32 = 0
        let rc = piply_gated_spawn_commit(fds.goFd, fds.errFd, &execErrno)
        guard rc == 0 else {
            let code = execErrno != 0 ? execErrno : rc
            if code == ETIMEDOUT {
                // Indeterminate exec timeout: never block on unbounded waitpid; caller owns bounded rollback (R2-P1-05).
                throw PiplyError(
                    code: .gracefulTimeout,
                    message: "Timed out waiting for execve completion on pid \(pending.pid)."
                )
            }
            reapChildBounded(pid: pending.pid)
            throw PiplyError(
                code: .runtimeError,
                message: "execve failed for pid \(pending.pid): \(String(cString: strerror(code)))"
            )
        }
    }

    @discardableResult
    public func abort(pending: PendingGatedProcess) -> Bool {
        guard let fds = pending.takeHandles() else {
            return false
        }
        return piply_gated_spawn_abort(pending.pid, fds.goFd, fds.errFd)
    }

    private func reapChildBounded(pid: Int32) {
        var status: Int32 = 0
        for attempt in 0..<100 {
            let res = waitpid(pid, &status, WNOHANG)
            if res == pid { return }
            if res < 0 {
                if errno == EINTR { continue }
                return
            }
            if attempt == 20 { _ = kill(pid, SIGKILL) }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    private func makeCStringArray(_ items: [String]) -> [UnsafeMutablePointer<CChar>?] {
        items.map { strdup($0) } + [nil]
    }
}
