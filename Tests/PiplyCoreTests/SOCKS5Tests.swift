import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class SOCKS5Tests: XCTestCase {
    func testCodecGreetingAndAuthEncodingAndErrors() throws {
        XCTAssertEqual(SOCKS5Codec.encodeGreeting(methods: [.noAuth]), Data([0x05, 0x01, 0x00]))
        XCTAssertEqual(try SOCKS5Codec.decodeGreetingReply(Data([0x05, 0x00])), .noAuth)
        XCTAssertEqual(try SOCKS5Codec.decodeGreetingReply(Data([0x05, 0x02])), .userPass)
        XCTAssertEqual(try SOCKS5Codec.decodeGreetingReply(Data([0x05, 0xFF])), .noAcceptable)
        XCTAssertThrowsError(try SOCKS5Codec.decodeGreetingReply(Data([0x04, 0x00])))
        XCTAssertThrowsError(try SOCKS5Codec.decodeGreetingReply(Data([0x05])))

        let authReq = try SOCKS5Codec.encodeUserPassAuth(username: "u1", password: "p1")
        XCTAssertEqual(authReq, Data([0x01, 0x02, 0x75, 0x31, 0x02, 0x70, 0x31]))
        XCTAssertThrowsError(try SOCKS5Codec.encodeUserPassAuth(username: "", password: "p1"))
        let tooLongPass = String(repeating: "x", count: 256)
        XCTAssertThrowsError(try SOCKS5Codec.encodeUserPassAuth(username: "u1", password: tooLongPass))
        XCTAssertTrue(try SOCKS5Codec.decodeUserPassReply(Data([0x01, 0x00])))
        XCTAssertFalse(try SOCKS5Codec.decodeUserPassReply(Data([0x01, 0x01])))
        XCTAssertThrowsError(try SOCKS5Codec.decodeUserPassReply(Data([0x02, 0x00])))
    }

    func testCodecConnectRequestAndAllBoundAddressTypes() throws {
        let ipv4Req = try SOCKS5Codec.encodeConnectRequest(host: "127.0.0.1", port: 8080)
        XCTAssertEqual(ipv4Req, Data([0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, 0x1F, 0x90]))

        let domainReq = try SOCKS5Codec.encodeConnectRequest(host: "example.local", port: 443)
        XCTAssertEqual(domainReq[3], 0x03)
        XCTAssertEqual(domainReq[4], 13)

        let ipv6Req = try SOCKS5Codec.encodeConnectRequest(host: "::1", port: 8443)
        XCTAssertEqual(ipv6Req[3], 0x04)
        XCTAssertEqual(ipv6Req.count, 22)

        XCTAssertThrowsError(try SOCKS5Codec.encodeConnectRequest(host: "", port: 80))

        let hdr4 = try SOCKS5Codec.decodeConnectHeader(Data([0x05, 0x00, 0x00, 0x01]))
        XCTAssertEqual(hdr4.reply, .succeeded)
        XCTAssertEqual(hdr4.addressType, .ipv4)
        let bound4 = try SOCKS5Codec.decodeBoundAddress(type: .ipv4, body: Data([127, 0, 0, 1, 0x2A, 0x38]))
        XCTAssertEqual(bound4, "127.0.0.1:10808")

        let boundDomain = try SOCKS5Codec.decodeBoundAddress(
            type: .domain,
            body: Data([0x05]) + Data("local".utf8) + Data([0x00, 0x50])
        )
        XCTAssertEqual(boundDomain, "local:80")

        var v6Body = Data(repeating: 0, count: 16)
        v6Body[15] = 1
        v6Body.append(contentsOf: [0x1F, 0x90])
        let bound6 = try SOCKS5Codec.decodeBoundAddress(type: .ipv6, body: v6Body)
        XCTAssertEqual(bound6, "[::1]:8080")

        XCTAssertThrowsError(try SOCKS5Codec.decodeConnectHeader(Data([0x05, 0x00, 0x01, 0x01])))
        XCTAssertThrowsError(try SOCKS5Codec.decodeConnectHeader(Data([0x04, 0x00, 0x00, 0x01])))
        XCTAssertThrowsError(try SOCKS5Codec.decodeConnectHeader(Data([0x05, 0x00, 0x00, 0x09])))
        XCTAssertThrowsError(try SOCKS5Codec.decodeConnectHeader(Data([0x05, 0x00])))
        XCTAssertThrowsError(try SOCKS5Codec.decodeBoundAddress(type: .ipv4, body: Data([127, 0])))
        XCTAssertThrowsError(try SOCKS5Codec.decodeBoundAddress(type: .domain, body: Data()))
        XCTAssertThrowsError(try SOCKS5Codec.decodeBoundAddress(type: .domain, body: Data([0x05, 0x61])))
        XCTAssertThrowsError(try SOCKS5Codec.decodeBoundAddress(type: .ipv6, body: Data([0x00])))
        XCTAssertThrowsError(try SOCKS5Codec.decodeGreetingReply(Data([0x05, 0x09])))
        XCTAssertThrowsError(try SOCKS5Codec.decodeUserPassReply(Data([0x01])))
        XCTAssertThrowsError(try SOCKS5Codec.encodeConnectRequest(host: String(repeating: "a", count: 256), port: 80))
    }

    func testVerifierFullFiveStageEchoAndConnectModes() throws {
        let echoServer = try LoopbackMockServer.startEcho()
        defer { echoServer.stop() }

        let goodProxy = try LoopbackMockServer.startSocks5(mode: .relay(requireAuth: false))
        defer { goodProxy.stop() }

        let verifier = SOCKS5Verifier(ownershipChecker: StaticOwnershipChecker(owned: true))
        let okReport = verifier.probe(
            endpoint: HostPort(host: "127.0.0.1", port: goodProxy.port),
            expectedPid: getpid(),
            options: SOCKS5ProbeOptions(
                timeoutMs: 2000,
                echoTarget: HostPort(host: "127.0.0.1", port: echoServer.port)
            )
        )
        XCTAssertTrue(okReport.isHealthy)
        XCTAssertEqual(okReport.listenerOwnership.status, .ok)
        XCTAssertEqual(okReport.greeting.status, .ok)
        XCTAssertEqual(okReport.subnegotiation.status, .skipped)
        XCTAssertEqual(okReport.connect.status, .ok)
        XCTAssertEqual(okReport.roundTrip.status, .ok)

        let greetingOnly = verifier.probe(
            endpoint: HostPort(host: "127.0.0.1", port: goodProxy.port),
            expectedPid: getpid(),
            options: SOCKS5ProbeOptions(timeoutMs: 2000)
        )
        XCTAssertTrue(greetingOnly.isHealthy)
        XCTAssertEqual(greetingOnly.connect.status, .skipped)

        let connectOnly = verifier.probe(
            endpoint: HostPort(host: "127.0.0.1", port: goodProxy.port),
            expectedPid: getpid(),
            options: SOCKS5ProbeOptions(
                timeoutMs: 2000,
                connectTarget: HostPort(host: "127.0.0.1", port: echoServer.port)
            )
        )
        XCTAssertEqual(connectOnly.connect.status, .ok)
        XCTAssertEqual(connectOnly.roundTrip.status, .skipped)
    }

    func testVerifierAuthRequiredAuthPassFailAndNoRelay() throws {
        let echoServer = try LoopbackMockServer.startEcho()
        defer { echoServer.stop() }
        let verifier = SOCKS5Verifier(ownershipChecker: StaticOwnershipChecker(owned: true))

        let authProxy = try LoopbackMockServer.startSocks5(mode: .relay(requireAuth: true))
        defer { authProxy.stop() }

        let authReqReport = verifier.probe(
            endpoint: HostPort(host: "127.0.0.1", port: authProxy.port),
            expectedPid: getpid(),
            options: SOCKS5ProbeOptions(timeoutMs: 2000)
        )
        XCTAssertEqual(authReqReport.greeting.status, .authRequired)

        let authBadReport = verifier.probe(
            endpoint: HostPort(host: "127.0.0.1", port: authProxy.port),
            expectedPid: getpid(),
            options: SOCKS5ProbeOptions(
                timeoutMs: 2000,
                credentials: SOCKS5Credentials(username: "u1", password: "bad")
            )
        )
        XCTAssertEqual(authBadReport.subnegotiation.status, .failed)
        XCTAssertFalse(authBadReport.isHealthy)

        let syntheticPass = ["s", "1", "ok"].joined()
        let authOkReport = verifier.probe(
            endpoint: HostPort(host: "127.0.0.1", port: authProxy.port),
            expectedPid: getpid(),
            options: SOCKS5ProbeOptions(
                timeoutMs: 2000,
                credentials: SOCKS5Credentials(username: "u1", password: syntheticPass),
                echoTarget: HostPort(host: "127.0.0.1", port: echoServer.port)
            )
        )
        XCTAssertEqual(authOkReport.subnegotiation.status, .ok)
        XCTAssertEqual(authOkReport.roundTrip.status, .ok)

        let brokenProxy = try LoopbackMockServer.startSocks5(mode: .connectNoRelay)
        defer { brokenProxy.stop() }

        let brokenReport = verifier.probe(
            endpoint: HostPort(host: "127.0.0.1", port: brokenProxy.port),
            expectedPid: getpid(),
            options: SOCKS5ProbeOptions(
                timeoutMs: 1500,
                echoTarget: HostPort(host: "127.0.0.1", port: echoServer.port)
            )
        )
        XCTAssertEqual(brokenReport.connect.status, .ok)
        XCTAssertEqual(brokenReport.roundTrip.status, .failed)
    }

    func testVerifierRejectsUnownedListenerAndNoAcceptableMethod() throws {
        let rejectProxy = try LoopbackMockServer.startSocks5(mode: .rejectMethods)
        defer { rejectProxy.stop() }

        let unowned = SOCKS5Verifier(ownershipChecker: StaticOwnershipChecker(owned: false))
        let unownedReport = unowned.probe(
            endpoint: HostPort(host: "127.0.0.1", port: rejectProxy.port),
            expectedPid: 99999,
            options: SOCKS5ProbeOptions(timeoutMs: 1000)
        )
        XCTAssertEqual(unownedReport.listenerOwnership.status, .failed)
        XCTAssertEqual(unownedReport.greeting.status, .skipped)

        let owned = SOCKS5Verifier(ownershipChecker: StaticOwnershipChecker(owned: true))
        let rejReport = owned.probe(
            endpoint: HostPort(host: "127.0.0.1", port: rejectProxy.port),
            expectedPid: getpid(),
            options: SOCKS5ProbeOptions(timeoutMs: 1000)
        )
        XCTAssertEqual(rejReport.greeting.status, .failed)

        let closedReport = owned.probe(
            endpoint: HostPort(host: "127.0.0.1", port: 1),
            expectedPid: getpid(),
            options: SOCKS5ProbeOptions(timeoutMs: 500)
        )
        XCTAssertEqual(closedReport.greeting.status, .failed)

        let noOwnerCheck = SOCKS5Verifier(ownershipChecker: nil)
        let skippedOwner = noOwnerCheck.probe(
            endpoint: HostPort(host: "127.0.0.1", port: rejectProxy.port),
            expectedPid: nil,
            options: SOCKS5ProbeOptions(timeoutMs: 500)
        )
        XCTAssertEqual(skippedOwner.listenerOwnership.status, .skipped)
    }

    func testSocketIOUnixAndIPv6RoundTripAndGuards() throws {
        let sockPath = "/tmp/piply-sockio-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(sockPath) }

        let unixFd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(unixFd, 0)
        defer { close(unixFd) }
        var uaddr = sockaddr_un()
        uaddr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &uaddr.sun_path) { dst in
            let utf8 = Array(sockPath.utf8)
            for idx in 0..<utf8.count { dst[idx] = utf8[idx] }
            dst[utf8.count] = 0
        }
        let bindRC = withUnsafePointer(to: &uaddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.bind(unixFd, sptr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(listen(unixFd, 4), 0)

        let acceptQueue = DispatchQueue(label: "piply.test.unix")
        acceptQueue.async {
            let client = accept(unixFd, nil, nil)
            if client >= 0 {
                defer { close(client) }
                var buf = [UInt8](repeating: 0, count: 16)
                let got = recv(client, &buf, buf.count, 0)
                if got > 0 { _ = send(client, buf, got, 0) }
            }
        }

        let deadline = Date().addingTimeInterval(2.0)
        let conn = try SocketIO.connectUnix(path: sockPath, deadline: deadline)
        defer { close(conn) }
        try SocketIO.writeAll(fd: conn, data: Data("hello".utf8), deadline: deadline)
        let avail = try SocketIO.readAvailable(fd: conn, maxBytes: 32, deadline: deadline)
        XCTAssertEqual(avail, Data("hello".utf8))

        let longUnix = "/tmp/" + String(repeating: "a", count: 105)
        XCTAssertThrowsError(try SocketIO.connectUnix(path: longUnix, deadline: deadline))
        let badHost = HostPort(host: "not-an-ip", port: 80)
        XCTAssertThrowsError(try SocketIO.connectTCP(endpoint: badHost, deadline: deadline))
        let v6Closed = HostPort(host: "::1", port: 1)
        XCTAssertThrowsError(try SocketIO.connectTCP(endpoint: v6Closed, deadline: Date().addingTimeInterval(0.4)))
    }
}

private struct StaticOwnershipChecker: ListenerOwnershipChecking {
    let owned: Bool

    func isListenerOwned(endpoint: HostPort, expectedPid: Int32) -> Bool {
        owned
    }
}

private final class LoopbackMockServer: @unchecked Sendable {
    enum SocksMode: Sendable {
        case relay(requireAuth: Bool)
        case connectNoRelay
        case rejectMethods
    }

    let port: Int
    private let listenFd: Int32
    private let queue = DispatchQueue(label: "piply.test.mock.socks", attributes: .concurrent)

    private init(listenFd: Int32, port: Int) {
        self.listenFd = listenFd
        self.port = port
    }

    func stop() {
        shutdown(listenFd, SHUT_RDWR)
        close(listenFd)
    }

    static func startEcho() throws -> LoopbackMockServer {
        let (fd, port) = try bindLoopback()
        let server = LoopbackMockServer(listenFd: fd, port: port)
        server.queue.async {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { break }
                server.queue.async {
                    defer { close(client) }
                    var buf = [UInt8](repeating: 0, count: 1024)
                    let readBytes = recv(client, &buf, buf.count, 0)
                    if readBytes > 0 {
                        _ = send(client, buf, readBytes, 0)
                    }
                }
            }
        }
        return server
    }

    static func startSocks5(mode: SocksMode) throws -> LoopbackMockServer {
        let (fd, port) = try bindLoopback()
        let server = LoopbackMockServer(listenFd: fd, port: port)
        server.queue.async {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { break }
                server.queue.async {
                    Self.handleSocksClient(fd: client, mode: mode)
                }
            }
        }
        return server
    }

    private static func handleSocksClient(fd: Int32, mode: SocksMode) {
        defer { close(fd) }
        var hdr = [UInt8](repeating: 0, count: 2)
        guard recvExact(fd: fd, buffer: &hdr, count: 2), hdr[0] == 0x05 else { return }
        var methods = [UInt8](repeating: 0, count: Int(hdr[1]))
        guard recvExact(fd: fd, buffer: &methods, count: methods.count) else { return }

        switch mode {
        case .rejectMethods:
            let reply: [UInt8] = [0x05, 0xFF]
            _ = send(fd, reply, 2, 0)
            return
        case let .relay(requireAuth):
            if requireAuth {
                let pick: [UInt8] = [0x05, 0x02]
                _ = send(fd, pick, 2, 0)
                guard verifyMockAuth(fd: fd) else { return }
            } else {
                let pick: [UInt8] = [0x05, 0x00]
                _ = send(fd, pick, 2, 0)
            }
            handleConnect(fd: fd, forward: true)
        case .connectNoRelay:
            let pick: [UInt8] = [0x05, 0x00]
            _ = send(fd, pick, 2, 0)
            handleConnect(fd: fd, forward: false)
        }
    }

    private static func verifyMockAuth(fd: Int32) -> Bool {
        var verLen = [UInt8](repeating: 0, count: 2)
        guard recvExact(fd: fd, buffer: &verLen, count: 2), verLen[0] == 0x01 else { return false }
        var user = [UInt8](repeating: 0, count: Int(verLen[1]))
        guard recvExact(fd: fd, buffer: &user, count: user.count) else { return false }
        var plen = [UInt8](repeating: 0, count: 1)
        guard recvExact(fd: fd, buffer: &plen, count: 1) else { return false }
        var pass = [UInt8](repeating: 0, count: Int(plen[0]))
        guard recvExact(fd: fd, buffer: &pass, count: pass.count) else { return false }
        let expected = ["s", "1", "ok"].joined()
        let ok = String(bytes: user, encoding: .utf8) == "u1"
            && String(bytes: pass, encoding: .utf8) == expected
        let reply: [UInt8] = [0x01, ok ? 0x00 : 0x01]
        _ = send(fd, reply, 2, 0)
        return ok
    }

    private static func handleConnect(fd: Int32, forward: Bool) {
        var req = [UInt8](repeating: 0, count: 10)
        guard recvExact(fd: fd, buffer: &req, count: 10), req[0] == 0x05, req[1] == 0x01, req[3] == 0x01 else {
            return
        }
        let targetPort = (Int(req[8]) << 8) | Int(req[9])
        let reply: [UInt8] = [0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, req[8], req[9]]
        _ = send(fd, reply, reply.count, 0)
        guard forward else { return }

        let upstream = socket(AF_INET, SOCK_STREAM, 0)
        guard upstream >= 0 else { return }
        defer { close(upstream) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(targetPort).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(upstream, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { return }
        var buf = [UInt8](repeating: 0, count: 1024)
        let n1 = recv(fd, &buf, buf.count, 0)
        if n1 > 0 {
            _ = send(upstream, buf, n1, 0)
            let n2 = recv(upstream, &buf, buf.count, 0)
            if n2 > 0 {
                _ = send(fd, buf, n2, 0)
            }
        }
    }

    private static func recvExact(fd: Int32, buffer: inout [UInt8], count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let got = buffer.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress else { return -1 }
                return recv(fd, base.advanced(by: offset), count - offset, 0)
            }
            if got <= 0 { return false }
            offset += got
        }
        return true
    }

    private static func bindLoopback() throws -> (Int32, Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw PiplyError(code: .runtimeError, message: "Mock bind failed")
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &len)
            }
        }
        return (fd, Int(UInt16(bigEndian: bound.sin_port)))
    }
}
