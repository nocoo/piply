import Darwin
import Foundation

public final class ControlSocketServer: @unchecked Sendable {
    public typealias Handler = @Sendable (ControlRPCRequest) -> ControlRPCResponse

    private struct RequestKey: Equatable {
        let command: String
        let arguments: [String]
    }

    private struct CacheEntry {
        let key: RequestKey
        var response: ControlRPCResponse?
    }

    private let socketURL: URL
    private let handler: Handler
    private let inspector: any ProcessInspecting
    private let acceptQueue = DispatchQueue(label: "ai.hexly.piply.ipc.accept", qos: .userInitiated)
    private let workerQueue = DispatchQueue(
        label: "ai.hexly.piply.ipc.worker",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let concurrencyGate = DispatchSemaphore(value: 8)
    private let stateLock = NSLock()
    private var listenFd: Int32 = -1
    private var running = false
    private var requestCache: [String: CacheEntry] = [:]
    private var cacheOrder: [String] = []
    private static let maxCacheEntries = 256

    public init(
        socketURL: URL,
        inspector: any ProcessInspecting = DarwinProcessInspector(),
        handler: @escaping Handler
    ) throws {
        try ControlSocketSecurity.validateSocketPath(socketURL)
        self.socketURL = socketURL.standardizedFileURL
        self.inspector = inspector
        self.handler = handler
    }

    deinit {
        stop()
    }

    public func start() throws {
        try ControlSocketSecurity.cleanStaleSocketIfSafe(at: socketURL)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw PiplyError(code: .runtimeError, message: "socket(AF_UNIX) failed for control server.")
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketURL.path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            for idx in 0..<bytes.count { dst[idx] = bytes[idx] }
            dst[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let msg = String(cString: strerror(errno))
            Darwin.close(fd)
            throw PiplyError(code: .runtimeError, message: "bind failed on '\(socketURL.path)': \(msg)")
        }
        guard chmod(socketURL.path, 0o600) == 0 else {
            Darwin.close(fd)
            _ = unlink(socketURL.path)
            throw PiplyError(code: .permissionDenied, message: "chmod 0600 failed on '\(socketURL.path)'.")
        }
        guard listen(fd, 16) == 0 else {
            Darwin.close(fd)
            _ = unlink(socketURL.path)
            throw PiplyError(code: .runtimeError, message: "listen failed on control socket.")
        }

        stateLock.lock()
        listenFd = fd
        running = true
        stateLock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
    }

    public func stop() {
        stateLock.lock()
        let fd = listenFd
        listenFd = -1
        let wasRunning = running
        running = false
        stateLock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        if wasRunning {
            _ = unlink(socketURL.path)
        }
    }
}

private extension ControlSocketServer {
    func isRunning() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    func acceptLoop(fd: Int32) {
        while isRunning() {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            var noSigPipe: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            concurrencyGate.wait()
            workerQueue.async { [weak self] in
                defer {
                    Darwin.close(client)
                    self?.concurrencyGate.signal()
                }
                self?.handleClient(fd: client)
            }
        }
    }

    func handleClient(fd: Int32) {
        guard let creds = inspector.unixPeerCredentials(fd: fd), creds.uid == getuid() else {
            return
        }
        let deadline = Date().addingTimeInterval(15.0)
        guard let line = try? ControlSocketFraming.readFrame(fd: fd, deadline: deadline),
              let req = try? JSONDecoder().decode(ControlRPCRequest.self, from: line) else {
            return
        }
        let response = dispatch(request: req)
        if let encoded = try? ControlSocketFraming.encodeFrame(response) {
            try? SocketIO.writeAll(fd: fd, data: encoded, deadline: deadline)
        }
    }

    func dispatch(request: ControlRPCRequest) -> ControlRPCResponse {
        if request.protocolVersion != ControlRPCRequest.currentProtocolVersion {
            return ControlRPCResponse(
                requestId: request.requestId,
                exitCode: 2,
                stdout: "",
                stderr: "Unsupported control protocol version \(request.protocolVersion).",
                status: .conflict
            )
        }
        if request.command == "ping" {
            return ControlRPCResponse(
                requestId: request.requestId,
                exitCode: 0,
                stdout: "pong",
                stderr: "",
                status: .completed
            )
        }
        if request.command == "request.status" {
            return lookupRequestStatus(request: request)
        }
        return executeIdempotent(request: request)
    }

    func lookupRequestStatus(request: ControlRPCRequest) -> ControlRPCResponse {
        guard let targetId = request.arguments.first, !targetId.isEmpty else {
            return ControlRPCResponse(
                requestId: request.requestId,
                exitCode: 2,
                stdout: "",
                stderr: "request.status requires a requestId.",
                status: .completed
            )
        }
        stateLock.lock()
        let entry = requestCache[targetId]
        stateLock.unlock()
        guard let entry else {
            return ControlRPCResponse(
                requestId: request.requestId,
                exitCode: 1,
                stdout: "{\"status\":\"not_found\"}",
                stderr: "",
                status: .completed
            )
        }
        if let completed = entry.response {
            return ControlRPCResponse(
                requestId: request.requestId,
                exitCode: 0,
                stdout: "{\"status\":\"completed\",\"exitCode\":\(completed.exitCode)}",
                stderr: "",
                status: .completed
            )
        }
        return ControlRPCResponse(
            requestId: request.requestId,
            exitCode: 0,
            stdout: "{\"status\":\"pending\"}",
            stderr: "",
            status: .pending
        )
    }

    func executeIdempotent(request: ControlRPCRequest) -> ControlRPCResponse {
        let key = RequestKey(command: request.command, arguments: request.arguments)
        stateLock.lock()
        if let existing = requestCache[request.requestId] {
            stateLock.unlock()
            if existing.key != key {
                return ControlRPCResponse(
                    requestId: request.requestId,
                    exitCode: 2,
                    stdout: "",
                    stderr: "[REQUEST_CONFLICT] Request ID '\(request.requestId)' used with different payload.",
                    status: .conflict
                )
            }
            if let done = existing.response {
                return done
            }
            return ControlRPCResponse(
                requestId: request.requestId,
                exitCode: 0,
                stdout: "",
                stderr: "",
                status: .pending
            )
        }
        requestCache[request.requestId] = CacheEntry(key: key, response: nil)
        cacheOrder.append(request.requestId)
        if cacheOrder.count > Self.maxCacheEntries, let oldest = cacheOrder.first {
            cacheOrder.removeFirst()
            requestCache.removeValue(forKey: oldest)
        }
        stateLock.unlock()

        let result = handler(request)
        stateLock.lock()
        requestCache[request.requestId]?.response = result
        stateLock.unlock()
        return result
    }
}
