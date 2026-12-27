import CryptoKit
import Darwin
import Foundation

public final class ControlSocketServer: @unchecked Sendable {
    public typealias Handler = @Sendable (ControlRPCRequest) -> ControlRPCResponse

    /// Fixed-size 32-byte SHA-256 fingerprint of `(command, arguments)` so large payloads cannot bloat cache (P2-06).
    fileprivate struct RequestFingerprint: Equatable {
        let digest: Data

        static func make(command: String, arguments: [String]) -> RequestFingerprint {
            var hasher = SHA256()
            func feed(_ str: String) {
                var len = UInt64(str.utf8.count).littleEndian
                withUnsafeBytes(of: &len) { hasher.update(bufferPointer: $0) }
                hasher.update(data: Data(str.utf8))
            }
            feed(command)
            for arg in arguments { feed(arg) }
            return RequestFingerprint(digest: Data(hasher.finalize()))
        }
    }

    fileprivate struct CompletedEntry {
        let key: RequestFingerprint
        let replayResponse: ControlRPCResponse
        let originalExitCode: Int32
        let replayAvailable: Bool
        let byteCount: Int
        let completedAtNs: UInt64
    }

    private static let maxCompletedEntries = 128
    private static let maxCompletedBytes = 256 * 1024
    private static let maxSingleCachedEntryBytes = 64 * 1024
    private static let maxCompletedAgeNs: UInt64 = 120 * 1_000_000_000

    private let socketURL: URL
    private let handler: Handler
    private let inspector: any ProcessInspecting
    private let acceptQueue = DispatchQueue(label: "ai.hexly.piply.ipc.accept", qos: .userInitiated)
    private let workerQueue = DispatchQueue(
        label: "ai.hexly.piply.ipc.worker",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let acceptLoopGroup = DispatchGroup()
    private let activeWorkers = DispatchGroup()
    private let concurrencyGate = DispatchSemaphore(value: 8)
    private let stateLock = NSLock()
    private var listenFd: Int32 = -1
    private var running = false
    private var admissionFrozen = false
    /// Non-evictable in-flight reservations prevent duplicate execution under cache rollover (P1-11).
    private var inFlight: [String: RequestFingerprint] = [:]
    private var completedCache: [String: CompletedEntry] = [:]
    private var completedOrder: [String] = []
    private var completedBytes = 0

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

    public var retainedCacheBytes: Int {
        stateLock.lock(); defer { stateLock.unlock() }; return completedBytes
    }

    public func setAdmissionFrozen(_ frozen: Bool) {
        stateLock.lock(); admissionFrozen = frozen; stateLock.unlock()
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
        admissionFrozen = false
        stateLock.unlock()

        acceptLoopGroup.enter()
        acceptQueue.async { [weak self] in
            defer { self?.acceptLoopGroup.leave() }
            self?.acceptLoop(fd: fd)
        }
    }

    /// Synchronizes accept loop exit BEFORE draining active workers so no accepted client escapes accounting (R3-P1-05).
    @discardableResult
    public func beginShutdownAndDrain(timeoutSec: Double = 5.0) -> Bool {
        stateLock.lock()
        let fd = listenFd
        listenFd = -1
        let wasRunning = running
        running = false
        admissionFrozen = true
        stateLock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        let deadline = DispatchTime.now() + max(0.1, timeoutSec)
        let acceptStopped = acceptLoopGroup.wait(timeout: deadline) == .success
        let workersDrained = activeWorkers.wait(timeout: deadline) == .success
        if wasRunning {
            _ = unlink(socketURL.path)
        }
        return acceptStopped && workersDrained
    }

    public func stop() {
        _ = beginShutdownAndDrain(timeoutSec: 2.0)
    }
}

private extension ControlSocketServer {
    func isRunning() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return running
    }

    func acceptLoop(fd: Int32) {
        while isRunning() {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            configureAcceptedSocket(client)
            // Account for every accepted client BEFORE waiting on concurrency capacity so shutdown drains it (R2-P1-06).
            activeWorkers.enter()
            concurrencyGate.wait()
            workerQueue.async { [weak self] in
                defer {
                    Darwin.close(client)
                    self?.concurrencyGate.signal()
                    self?.activeWorkers.leave()
                }
                self?.handleClient(fd: client)
            }
        }
    }

    func configureAcceptedSocket(_ client: Int32) {
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(client, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(client, F_SETFL, flags | O_NONBLOCK)
        }
        var noSigPipe: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    }

    func handleClient(fd: Int32) {
        guard let creds = inspector.unixPeerCredentials(fd: fd), creds.uid == getuid() else { return }
        let deadline = Date().addingTimeInterval(15.0)
        guard let line = try? ControlSocketFraming.readFrame(fd: fd, deadline: deadline),
              let req = try? JSONDecoder().decode(ControlRPCRequest.self, from: line) else {
            return
        }
        let frame = dispatchEncodedFrame(request: req)
        guard !frame.isEmpty else { return }
        try? SocketIO.writeAll(fd: fd, data: frame, deadline: deadline)
    }

    func finalizeWireResponse(
        request: ControlRPCRequest,
        raw: ControlRPCResponse
    ) -> (response: ControlRPCResponse, frame: Data) {
        if let encoded = try? ControlSocketFraming.encodeFrame(raw) {
            return (raw, encoded)
        }
        let wantsJSON = request.arguments.contains("--json")
        let err = PiplyError(
            code: .runtimeError,
            message: "IPC response exceeded 512 KiB frame limit; narrow the query or use -n."
        )
        let formatted = CLIFormatter.errorResult(command: request.command, error: err, jsonOutput: wantsJSON)
        let fallback = ControlRPCResponse(
            requestId: request.requestId,
            exitCode: formatted.exitCode,
            stdout: formatted.stdout,
            stderr: formatted.stderr,
            status: .completed
        )
        let fallbackFrame = (try? ControlSocketFraming.encodeFrame(fallback)) ?? Data()
        return (fallback, fallbackFrame)
    }

    func dispatchEncodedFrame(request: ControlRPCRequest) -> Data {
        if request.protocolVersion != ControlRPCRequest.currentProtocolVersion {
            let resp = makeConflictResponse(
                request: request,
                message: "Unsupported control protocol version \(request.protocolVersion)."
            )
            return finalizeWireResponse(request: request, raw: resp).frame
        }
        if request.command == "ping" {
            let resp = ControlRPCResponse(
                requestId: request.requestId, exitCode: 0, stdout: "pong", stderr: "", status: .completed
            )
            return finalizeWireResponse(request: request, raw: resp).frame
        }
        if request.command == "request.status" {
            return finalizeWireResponse(request: request, raw: lookupRequestStatus(request: request)).frame
        }
        return executeIdempotentEncoded(request: request)
    }

    func lookupRequestStatus(request: ControlRPCRequest) -> ControlRPCResponse {
        let wantsJSON = request.arguments.contains("--json")
        guard let targetId = request.arguments.first(where: { !$0.hasPrefix("-") }), !targetId.isEmpty else {
            return makeErrorRPC(
                request: request,
                error: PiplyError(code: .invalidArgs, message: "request-status requires <request-id>."),
                jsonOutput: wantsJSON
            )
        }
        stateLock.lock()
        evictExpiredLocked(nowNs: DispatchTime.now().uptimeNanoseconds)
        let pendingNow = inFlight[targetId] != nil
        let completed = completedCache[targetId]
        stateLock.unlock()

        if pendingNow {
            return formatStatusRPC(
                request: request, targetId: targetId, status: "pending", entry: nil, json: wantsJSON
            )
        }
        if let completed {
            return formatStatusRPC(
                request: request, targetId: targetId, status: "completed", entry: completed, json: wantsJSON
            )
        }
        return formatStatusRPC(
            request: request, targetId: targetId, status: "not_found", entry: nil, json: wantsJSON
        )
    }

    func formatStatusRPC(
        request: ControlRPCRequest,
        targetId: String,
        status: String,
        entry: CompletedEntry?,
        json: Bool
    ) -> ControlRPCResponse {
        let code: Int32 = status == "not_found" ? 1 : 0
        let rpcStatus: ControlRPCStatus = status == "pending" ? .pending : .completed
        if json {
            var data: [String: JSONValue] = ["requestId": .string(targetId), "status": .string(status)]
            if let entry {
                data["exitCode"] = .int(Int64(entry.originalExitCode))
                data["replayAvailable"] = .bool(entry.replayAvailable)
            }
            let env = CLIEnvelope(ok: status != "not_found", command: "request-status", data: data)
            return ControlRPCResponse(
                requestId: request.requestId,
                exitCode: code,
                stdout: CLIFormatter.encodeJSON(env) + "\n",
                stderr: "",
                status: rpcStatus
            )
        }
        let suffix = entry.map { " exitCode=\($0.originalExitCode) replayAvailable=\($0.replayAvailable)" } ?? ""
        return ControlRPCResponse(
            requestId: request.requestId,
            exitCode: code,
            stdout: "\(targetId): \(status)\(suffix)\n",
            stderr: "",
            status: rpcStatus
        )
    }

    func executeIdempotentEncoded(request: ControlRPCRequest) -> Data {
        let key = RequestFingerprint.make(command: request.command, arguments: request.arguments)
        let shouldCache = Self.shouldCacheResponse(request)
        stateLock.lock()
        let nowNs = DispatchTime.now().uptimeNanoseconds
        evictExpiredLocked(nowNs: nowNs)
        if admissionFrozen && Self.isMutatingRequest(request) {
            stateLock.unlock()
            let msg = "Piply owner is shutting down; writes frozen."
            let conflict = makeConflictResponse(request: request, message: msg)
            return finalizeWireResponse(request: request, raw: conflict).frame
        }
        if let activeKey = inFlight[request.requestId] {
            stateLock.unlock()
            if activeKey != key {
                let conflict = makeConflictResponse(
                    request: request,
                    message: "Request ID '\(request.requestId)' used with different payload."
                )
                return finalizeWireResponse(request: request, raw: conflict).frame
            }
            let pending = ControlRPCResponse(
                requestId: request.requestId, exitCode: 1, stdout: "", stderr: "", status: .pending
            )
            return finalizeWireResponse(request: request, raw: pending).frame
        }
        if let existing = completedCache[request.requestId] {
            stateLock.unlock()
            if existing.key != key {
                let conflict = makeConflictResponse(
                    request: request,
                    message: "Request ID '\(request.requestId)' used with different payload."
                )
                return finalizeWireResponse(request: request, raw: conflict).frame
            }
            return finalizeWireResponse(request: request, raw: existing.replayResponse).frame
        }
        inFlight[request.requestId] = key
        stateLock.unlock()

        let rawResult = handler(request)
        // Encode fresh response ONCE and reuse exact finalized frame for first delivery.
        let (finalized, frame) = finalizeWireResponse(request: request, raw: rawResult)

        stateLock.lock()
        inFlight.removeValue(forKey: request.requestId)
        if shouldCache {
            storeCompletedLocked(request: request, key: key, finalized: finalized)
        }
        stateLock.unlock()
        return frame
    }

    func storeCompletedLocked(
        request: ControlRPCRequest,
        key: RequestFingerprint,
        finalized: ControlRPCResponse
    ) {
        let rawBytes = finalized.stdout.utf8.count + finalized.stderr.utf8.count
        let replay: ControlRPCResponse
        let replayAvailable: Bool
        if rawBytes > Self.maxSingleCachedEntryBytes {
            replay = makeUnavailableReplayResponse(request: request, originalExitCode: finalized.exitCode)
            replayAvailable = false
        } else {
            replay = finalized
            replayAvailable = true
        }
        let storedBytes = replay.stdout.utf8.count + replay.stderr.utf8.count
            + request.requestId.utf8.count + key.digest.count
        if let prev = completedCache.removeValue(forKey: request.requestId) {
            completedBytes = max(0, completedBytes - prev.byteCount)
            completedOrder.removeAll { $0 == request.requestId }
        }
        completedCache[request.requestId] = CompletedEntry(
            key: key,
            replayResponse: replay,
            originalExitCode: finalized.exitCode,
            replayAvailable: replayAvailable,
            byteCount: storedBytes,
            completedAtNs: DispatchTime.now().uptimeNanoseconds
        )
        completedOrder.append(request.requestId)
        completedBytes += storedBytes
        enforceCompletedLimitsLocked()
    }

    func makeUnavailableReplayResponse(
        request: ControlRPCRequest,
        originalExitCode: Int32
    ) -> ControlRPCResponse {
        let mutating = Self.isMutatingRequest(request)
        let msg = "Original response (exitCode=\(originalExitCode)) exceeded 64 KiB cache cap; "
            + "exact replay unavailable and request was not re-executed."
        if request.arguments.contains("--json") {
            let data: [String: JSONValue] = [
                "requestId": .string(request.requestId),
                "originalExitCode": .int(Int64(originalExitCode)),
                "replayAvailable": .bool(false),
                "mutating": .bool(mutating)
            ]
            let err = CLIErrorPayload(code: "RESULT_UNAVAILABLE", message: msg)
            let env = CLIEnvelope(ok: false, command: request.command, data: data, error: err)
            return ControlRPCResponse(
                requestId: request.requestId,
                exitCode: 1,
                stdout: CLIFormatter.encodeJSON(env) + "\n",
                stderr: "",
                status: .completed
            )
        }
        return ControlRPCResponse(
            requestId: request.requestId,
            exitCode: 1,
            stdout: "",
            stderr: "[RESULT_UNAVAILABLE] \(msg)\n",
            status: .completed
        )
    }

    func evictExpiredLocked(nowNs: UInt64) {
        while let oldest = completedOrder.first, let entry = completedCache[oldest] {
            guard nowNs &- entry.completedAtNs > Self.maxCompletedAgeNs else { break }
            completedOrder.removeFirst()
            completedCache.removeValue(forKey: oldest)
            completedBytes = max(0, completedBytes - entry.byteCount)
        }
    }

    func enforceCompletedLimitsLocked() {
        while completedOrder.count > Self.maxCompletedEntries || completedBytes > Self.maxCompletedBytes {
            guard let oldest = completedOrder.first else { break }
            completedOrder.removeFirst()
            if let removed = completedCache.removeValue(forKey: oldest) {
                completedBytes = max(0, completedBytes - removed.byteCount)
            }
        }
    }

    func makeConflictResponse(request: ControlRPCRequest, message: String) -> ControlRPCResponse {
        let wantsJSON = request.arguments.contains("--json")
        let err = PiplyError(code: .requestConflict, message: message)
        let formatted = CLIFormatter.errorResult(command: request.command, error: err, jsonOutput: wantsJSON)
        return ControlRPCResponse(
            requestId: request.requestId,
            exitCode: formatted.exitCode,
            stdout: formatted.stdout,
            stderr: formatted.stderr,
            status: .conflict
        )
    }

    func makeErrorRPC(request: ControlRPCRequest, error: PiplyError, jsonOutput: Bool) -> ControlRPCResponse {
        let formatted = CLIFormatter.errorResult(command: request.command, error: error, jsonOutput: jsonOutput)
        return ControlRPCResponse(
            requestId: request.requestId,
            exitCode: formatted.exitCode,
            stdout: formatted.stdout,
            stderr: formatted.stderr,
            status: .completed
        )
    }

    static func isMutatingRequest(_ request: ControlRPCRequest) -> Bool {
        CLICommandClassifier.isMutatingRPC(command: request.command, arguments: request.arguments)
    }

    static func shouldCacheResponse(_ request: ControlRPCRequest) -> Bool {
        request.explicitRequestId == true || isMutatingRequest(request)
    }
}
