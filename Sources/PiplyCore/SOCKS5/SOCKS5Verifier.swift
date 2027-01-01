import Darwin
import Foundation

public struct SOCKS5Verifier: Sendable {
    private let ownershipChecker: (any ListenerOwnershipChecking)?

    public init(ownershipChecker: (any ListenerOwnershipChecking)? = nil) {
        self.ownershipChecker = ownershipChecker
    }

    public func probe(
        endpoint: HostPort,
        expectedPid: Int32?,
        options: SOCKS5ProbeOptions = SOCKS5ProbeOptions()
    ) -> SOCKS5ProbeReport {
        let ownerStage = verifyOwnership(endpoint: endpoint, expectedPid: expectedPid)
        if ownerStage.status == .failed {
            return makeFailedReport(endpoint: endpoint, ownership: ownerStage, greeting: .skipped("unowned"))
        }

        let deadline = Date().addingTimeInterval(Double(options.timeoutMs) / 1000.0)
        let sockFd: Int32
        let connectStart = Date()
        do {
            sockFd = try SocketIO.connectTCP(endpoint: endpoint, deadline: deadline)
        } catch {
            let fail = SOCKS5StageResult(status: .failed, latencyMs: elapsedMs(connectStart), detail: "\(error)")
            return makeFailedReport(endpoint: endpoint, ownership: ownerStage, greeting: fail)
        }
        defer { close(sockFd) }

        let ctx = ProbeContext(
            fd: sockFd,
            endpoint: endpoint,
            ownership: ownerStage,
            options: options,
            deadline: deadline
        )
        return runProtocolStages(ctx)
    }

    private struct ProbeContext {
        let fd: Int32
        let endpoint: HostPort
        let ownership: SOCKS5StageResult
        let options: SOCKS5ProbeOptions
        let deadline: Date
    }

    private func verifyOwnership(endpoint: HostPort, expectedPid: Int32?) -> SOCKS5StageResult {
        guard let checker = ownershipChecker, let pid = expectedPid else {
            return .skipped("no expected pid")
        }
        let start = Date()
        if checker.isListenerOwned(endpoint: endpoint, expectedPid: pid) {
            return SOCKS5StageResult(status: .ok, latencyMs: elapsedMs(start), detail: "pid \(pid)")
        }
        return SOCKS5StageResult(
            status: .failed,
            latencyMs: elapsedMs(start),
            detail: "Listener at \(endpoint.displayString) is not owned by pid \(pid)."
        )
    }

    private func runProtocolStages(_ ctx: ProbeContext) -> SOCKS5ProbeReport {
        let greetStart = Date()
        let offered: [SOCKS5Method] = [.noAuth, .userPass]
        let selectedMethod: SOCKS5Method
        do {
            let greetingData = SOCKS5Codec.encodeGreeting(methods: offered)
            try SocketIO.writeAll(fd: ctx.fd, data: greetingData, deadline: ctx.deadline)
            let reply = try SocketIO.readExact(fd: ctx.fd, count: 2, deadline: ctx.deadline)
            selectedMethod = try SOCKS5Codec.decodeGreetingReply(reply)
        } catch {
            let fail = SOCKS5StageResult(status: .failed, latencyMs: elapsedMs(greetStart), detail: "\(error)")
            return makeFailedReport(endpoint: ctx.endpoint, ownership: ctx.ownership, greeting: fail)
        }

        let greetMs = elapsedMs(greetStart)
        if selectedMethod == .noAcceptable {
            let fail = SOCKS5StageResult(status: .failed, latencyMs: greetMs, detail: "Server rejected all methods")
            return makeFailedReport(
                endpoint: ctx.endpoint,
                ownership: ctx.ownership,
                greeting: fail,
                method: selectedMethod.rawValue
            )
        }
        if selectedMethod == .userPass && ctx.options.credentials == nil {
            let req = SOCKS5StageResult(status: .authRequired, latencyMs: greetMs, detail: "RFC 1929 auth required")
            return makeFailedReport(
                endpoint: ctx.endpoint,
                ownership: ctx.ownership,
                greeting: req,
                method: selectedMethod.rawValue
            )
        }

        let detail = "method 0x0\(selectedMethod.rawValue)"
        let greetingOK = SOCKS5StageResult(status: .ok, latencyMs: greetMs, detail: detail)
        return runPostGreeting(ctx, greeting: greetingOK, selectedMethod: selectedMethod)
    }

    private func runPostGreeting(
        _ ctx: ProbeContext,
        greeting: SOCKS5StageResult,
        selectedMethod: SOCKS5Method
    ) -> SOCKS5ProbeReport {
        var authStage = SOCKS5StageResult.skipped("no auth required")
        if selectedMethod == .userPass, let creds = ctx.options.credentials {
            authStage = runAuth(fd: ctx.fd, credentials: creds, deadline: ctx.deadline)
            if authStage.status != .ok {
                return SOCKS5ProbeReport(
                    endpoint: ctx.endpoint.displayString,
                    listenerOwnership: ctx.ownership,
                    greeting: greeting,
                    subnegotiation: authStage,
                    connect: .skipped("auth failed"),
                    roundTrip: .skipped("auth failed"),
                    selectedMethod: selectedMethod.rawValue,
                    boundAddress: nil
                )
            }
        }

        guard let target = ctx.options.echoTarget ?? ctx.options.connectTarget else {
            return SOCKS5ProbeReport(
                endpoint: ctx.endpoint.displayString,
                listenerOwnership: ctx.ownership,
                greeting: greeting,
                subnegotiation: authStage,
                connect: .skipped("no target"),
                roundTrip: .skipped("no echo target"),
                selectedMethod: selectedMethod.rawValue,
                boundAddress: nil
            )
        }

        let (connectStage, boundAddr) = runConnect(fd: ctx.fd, target: target, deadline: ctx.deadline)
        let roundTripStage: SOCKS5StageResult
        if connectStage.status == .ok, ctx.options.echoTarget != nil {
            roundTripStage = runEchoNonce(fd: ctx.fd, deadline: ctx.deadline)
        } else if connectStage.status == .ok, let httpPath = ctx.options.httpPath {
            roundTripStage = runHTTPProbe(fd: ctx.fd, target: target, path: httpPath, deadline: ctx.deadline)
        } else {
            let reason = connectStage.status == .ok ? "no round-trip probe" : "connect failed"
            roundTripStage = .skipped(reason)
        }

        return SOCKS5ProbeReport(
            endpoint: ctx.endpoint.displayString,
            listenerOwnership: ctx.ownership,
            greeting: greeting,
            subnegotiation: authStage,
            connect: connectStage,
            roundTrip: roundTripStage,
            selectedMethod: selectedMethod.rawValue,
            boundAddress: boundAddr
        )
    }

    private func runAuth(fd: Int32, credentials: SOCKS5Credentials, deadline: Date) -> SOCKS5StageResult {
        let start = Date()
        do {
            let req = try SOCKS5Codec.encodeUserPassAuth(
                username: credentials.username,
                password: credentials.password
            )
            try SocketIO.writeAll(fd: fd, data: req, deadline: deadline)
            let rep = try SocketIO.readExact(fd: fd, count: 2, deadline: deadline)
            let passed = try SOCKS5Codec.decodeUserPassReply(rep)
            return SOCKS5StageResult(
                status: passed ? .ok : .failed,
                latencyMs: elapsedMs(start),
                detail: passed ? "authenticated" : "auth rejected"
            )
        } catch {
            return SOCKS5StageResult(status: .failed, latencyMs: elapsedMs(start), detail: "\(error)")
        }
    }

    private func runConnect(fd: Int32, target: HostPort, deadline: Date) -> (SOCKS5StageResult, String?) {
        let start = Date()
        do {
            let req = try SOCKS5Codec.encodeConnectRequest(host: target.host, port: target.port)
            try SocketIO.writeAll(fd: fd, data: req, deadline: deadline)
            let hdrBytes = try SocketIO.readExact(fd: fd, count: 4, deadline: deadline)
            let header = try SOCKS5Codec.decodeConnectHeader(hdrBytes)
            let bodyBytes = try readBoundBody(fd: fd, type: header.addressType, deadline: deadline)
            let bound = try SOCKS5Codec.decodeBoundAddress(type: header.addressType, body: bodyBytes)
            if header.reply == .succeeded {
                return (SOCKS5StageResult(status: .ok, latencyMs: elapsedMs(start), detail: bound), bound)
            }
            return (
                SOCKS5StageResult(
                    status: .failed,
                    latencyMs: elapsedMs(start),
                    detail: "SOCKS5 reply \(header.reply)"
                ),
                bound
            )
        } catch {
            return (SOCKS5StageResult(status: .failed, latencyMs: elapsedMs(start), detail: "\(error)"), nil)
        }
    }

    private func readBoundBody(fd: Int32, type: SOCKS5AddressType, deadline: Date) throws -> Data {
        switch type {
        case .ipv4:
            return try SocketIO.readExact(fd: fd, count: 6, deadline: deadline)
        case .ipv6:
            return try SocketIO.readExact(fd: fd, count: 18, deadline: deadline)
        case .domain:
            let lenByte = try SocketIO.readExact(fd: fd, count: 1, deadline: deadline)
            let domainLen = Int(lenByte[lenByte.startIndex])
            let rest = try SocketIO.readExact(fd: fd, count: domainLen + 2, deadline: deadline)
            return lenByte + rest
        }
    }

    private func runHTTPProbe(fd: Int32, target: HostPort, path: String, deadline: Date) -> SOCKS5StageResult {
        let start = Date()
        let hostHeader = target.port == 80 ? target.host : target.displayString
        let req = "GET \(path) HTTP/1.1\r\nHost: \(hostHeader)\r\nUser-Agent: Piply/1\r\nConnection: close\r\n\r\n"
        do {
            try SocketIO.writeAll(fd: fd, data: Data(req.utf8), deadline: deadline)
            var response = Data()
            while response.count < 512 {
                let chunk = try SocketIO.readAvailable(fd: fd, maxBytes: 512 - response.count, deadline: deadline)
                if chunk.isEmpty { break }
                response.append(chunk)
                if response.range(of: Data("\r\n".utf8)) != nil { break }
            }
            guard let statusLine = String(bytes: response, encoding: .utf8)?
                .components(separatedBy: "\r\n").first,
                  statusLine.hasPrefix("HTTP/1.") else {
                return SOCKS5StageResult(
                    status: .failed,
                    latencyMs: elapsedMs(start),
                    detail: "invalid HTTP status line"
                )
            }
            let parts = statusLine.split(separator: " ", maxSplits: 2)
            guard parts.count >= 2, let code = Int(parts[1]) else {
                return SOCKS5StageResult(
                    status: .failed,
                    latencyMs: elapsedMs(start),
                    detail: "malformed HTTP status"
                )
            }
            if (200...399).contains(code) {
                return SOCKS5StageResult(status: .ok, latencyMs: elapsedMs(start), detail: "HTTP \(code)")
            }
            return SOCKS5StageResult(status: .failed, latencyMs: elapsedMs(start), detail: "HTTP \(code)")
        } catch {
            return SOCKS5StageResult(status: .failed, latencyMs: elapsedMs(start), detail: "\(error)")
        }
    }

    private func runEchoNonce(fd: Int32, deadline: Date) -> SOCKS5StageResult {
        let start = Date()
        var nonce = [UInt8](repeating: 0, count: 16)
        for idx in nonce.indices {
            nonce[idx] = UInt8.random(in: 0...255)
        }
        let payload = Data(nonce)
        do {
            try SocketIO.writeAll(fd: fd, data: payload, deadline: deadline)
            let echoed = try SocketIO.readExact(fd: fd, count: payload.count, deadline: deadline)
            if echoed == payload {
                return SOCKS5StageResult(status: .ok, latencyMs: elapsedMs(start), detail: "16B nonce echoed")
            }
            return SOCKS5StageResult(status: .failed, latencyMs: elapsedMs(start), detail: "echo nonce mismatch")
        } catch {
            return SOCKS5StageResult(status: .failed, latencyMs: elapsedMs(start), detail: "\(error)")
        }
    }

    private func makeFailedReport(
        endpoint: HostPort,
        ownership: SOCKS5StageResult,
        greeting: SOCKS5StageResult,
        method: UInt8? = nil
    ) -> SOCKS5ProbeReport {
        SOCKS5ProbeReport(
            endpoint: endpoint.displayString,
            listenerOwnership: ownership,
            greeting: greeting,
            subnegotiation: .skipped(),
            connect: .skipped(),
            roundTrip: .skipped(),
            selectedMethod: method,
            boundAddress: nil
        )
    }

    private func elapsedMs(_ start: Date) -> Double {
        (Date().timeIntervalSince(start) * 1000.0).rounded() / 1.0
    }
}

public enum SocketIO {
    public static func connectTCP(endpoint: HostPort, deadline: Date) throws -> Int32 {
        let cleanHost = endpoint.host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let host = cleanHost == "localhost" ? "127.0.0.1" : cleanHost
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return try connectIPv4(addr: v4, port: endpoint.port, deadline: deadline)
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            return try connectIPv6(addr: v6, port: endpoint.port, deadline: deadline)
        }
        throw PiplyError(code: .invalidArgs, message: "Only numeric IP or localhost supported for direct connect.")
    }

    public static func connectUnix(path: String, deadline: Date) throws -> Int32 {
        guard path.utf8.count <= 103, !path.contains("\0") else {
            throw PiplyError(code: .socketPathTooLong, message: "Unix path invalid or exceeds 103 bytes.")
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw PiplyError(code: .runtimeError, message: "socket(AF_UNIX) failed.")
        }
        configureNonBlocking(fd)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            let utf8 = Array(path.utf8)
            for idx in 0..<utf8.count {
                dst[idx] = utf8[idx]
            }
            dst[utf8.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, len)
            }
        }
        do {
            try finishConnect(fd: fd, initialResult: rc, deadline: deadline)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    public static func writeAll(fd: Int32, data: Data, deadline: Date) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                try waitPoll(fd: fd, events: Int16(POLLOUT), deadline: deadline)
                let sent = Darwin.send(fd, base.advanced(by: offset), rawBuf.count - offset, 0)
                if sent < 0 {
                    if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                    let msg = String(cString: strerror(errno))
                    throw PiplyError(code: .runtimeError, message: "Socket write error: \(msg)")
                }
                offset += sent
            }
        }
    }

    public static func readExact(fd: Int32, count: Int, deadline: Date) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            try waitPoll(fd: fd, events: Int16(POLLIN), deadline: deadline)
            let got = buffer.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.recv(fd, base.advanced(by: offset), count - offset, 0)
            }
            if got < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                let msg = String(cString: strerror(errno))
                throw PiplyError(code: .runtimeError, message: "Socket read error: \(msg)")
            }
            if got == 0 {
                throw PiplyError(code: .runtimeError, message: "Unexpected EOF after \(offset)/\(count) bytes.")
            }
            offset += got
        }
        return Data(buffer)
    }

    public static func readAvailable(fd: Int32, maxBytes: Int, deadline: Date) throws -> Data {
        try waitPoll(fd: fd, events: Int16(POLLIN), deadline: deadline)
        var buffer = [UInt8](repeating: 0, count: maxBytes)
        while true {
            let got = buffer.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.recv(fd, base, maxBytes, 0)
            }
            if got < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    try waitPoll(fd: fd, events: Int16(POLLIN), deadline: deadline)
                    continue
                }
                throw PiplyError(code: .runtimeError, message: "Socket recv error: \(String(cString: strerror(errno)))")
            }
            return Data(buffer[0..<got])
        }
    }

    private static func connectIPv4(addr: in_addr, port: Int, deadline: Date) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw PiplyError(code: .runtimeError, message: "socket(AF_INET) failed.")
        }
        configureNonBlocking(fd)
        var sockAddr = sockaddr_in()
        sockAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sockAddr.sin_family = sa_family_t(AF_INET)
        sockAddr.sin_port = UInt16(port).bigEndian
        sockAddr.sin_addr = addr
        let rc = withUnsafePointer(to: &sockAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        do {
            try finishConnect(fd: fd, initialResult: rc, deadline: deadline)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func connectIPv6(addr: in6_addr, port: Int, deadline: Date) throws -> Int32 {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw PiplyError(code: .runtimeError, message: "socket(AF_INET6) failed.")
        }
        configureNonBlocking(fd)
        var sockAddr = sockaddr_in6()
        sockAddr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sockAddr.sin6_family = sa_family_t(AF_INET6)
        sockAddr.sin6_port = UInt16(port).bigEndian
        sockAddr.sin6_addr = addr
        let rc = withUnsafePointer(to: &sockAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        do {
            try finishConnect(fd: fd, initialResult: rc, deadline: deadline)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func configureNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func finishConnect(fd: Int32, initialResult: Int32, deadline: Date) throws {
        if initialResult == 0 { return }
        guard errno == EINPROGRESS else {
            throw PiplyError(code: .runtimeError, message: "connect failed: \(String(cString: strerror(errno)))")
        }
        try waitPoll(fd: fd, events: Int16(POLLOUT), deadline: deadline)
        var soErr: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0, soErr == 0 else {
            let msg = soErr != 0 ? String(cString: strerror(soErr)) : "connect check failed"
            throw PiplyError(code: .runtimeError, message: "connect failed: \(msg)")
        }
    }

    private static func waitPoll(fd: Int32, events: Int16, deadline: Date) throws {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw PiplyError(code: .runtimeError, message: "Socket operation timed out.")
            }
            let timeoutMs = max(1, Int32(min(remaining * 1000.0, 30_000.0)))
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let rc = poll(&pfd, 1, timeoutMs)
            if rc > 0 { return }
            if rc == 0 {
                throw PiplyError(code: .runtimeError, message: "Socket operation timed out.")
            }
            if errno == EINTR { continue }
            throw PiplyError(code: .runtimeError, message: "poll failed: \(String(cString: strerror(errno)))")
        }
    }
}
