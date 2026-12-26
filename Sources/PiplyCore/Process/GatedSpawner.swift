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

public struct PendingGatedProcess: Sendable, Equatable {
    public let pid: Int32
    fileprivate let goWriteFd: Int32
    fileprivate let errReadFd: Int32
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
        var execErrno: Int32 = 0
        let rc = piply_gated_spawn_commit(pending.goWriteFd, pending.errReadFd, &execErrno)
        guard rc == 0 else {
            let code = execErrno != 0 ? execErrno : rc
            var status: Int32 = 0
            _ = waitpid(pending.pid, &status, 0)
            throw PiplyError(
                code: .runtimeError,
                message: "execve failed for pid \(pending.pid): \(String(cString: strerror(code)))"
            )
        }
    }

    @discardableResult
    public func abort(pending: PendingGatedProcess) -> Bool {
        piply_gated_spawn_abort(pending.pid, pending.goWriteFd, pending.errReadFd)
    }

    private func makeCStringArray(_ items: [String]) -> [UnsafeMutablePointer<CChar>?] {
        items.map { strdup($0) } + [nil]
    }
}
