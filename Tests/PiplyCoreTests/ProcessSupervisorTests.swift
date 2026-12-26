import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class ProcessSupervisorTests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-ps-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testDarwinInspectorReadsSelfIdentityListeningAndEstablishedTuples() throws {
        let inspector = DarwinProcessInspector()
        let selfPid = getpid()
        let identity = try XCTUnwrap(inspector.liveIdentity(pid: selfPid))
        XCTAssertEqual(identity.pid, selfPid)
        XCTAssertEqual(identity.uid, getuid())
        XCTAssertGreaterThan(identity.startTimeEpochUs, 0)
        XCTAssertFalse(identity.executablePath.isEmpty)

        let listenFd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFd, 0)
        defer { close(listenFd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.bind(listenFd, sptr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(listen(listenFd, 4), 0)

        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                getsockname(listenFd, sptr, &boundLen)
            }
        }
        let port = Int(UInt16(bigEndian: bound.sin_port))
        let listeners = inspector.listeningSockets(pid: selfPid)
        XCTAssertTrue(listeners.contains { $0.port == port && $0.isLoopback && !$0.isWildcard })
        let hostPort = HostPort(host: "127.0.0.1", port: port)
        XCTAssertTrue(inspector.isListenerOwned(endpoint: hostPort, expectedPid: selfPid))

        let clientFd = try SocketIO.connectTCP(
            endpoint: HostPort(host: "127.0.0.1", port: port),
            deadline: Date().addingTimeInterval(2.0)
        )
        defer { close(clientFd) }
        let acceptedFd = accept(listenFd, nil, nil)
        XCTAssertGreaterThanOrEqual(acceptedFd, 0)
        defer { close(acceptedFd) }

        let reversed = try XCTUnwrap(inspector.reversedPeerTCPTuple(clientFd: clientFd))
        XCTAssertTrue(inspector.hasEstablishedTCPPeer(pid: selfPid, expectedTuple: reversed))
        XCTAssertFalse(inspector.hasEstablishedTCPPeer(pid: 1, expectedTuple: reversed))
    }

    func testDarwinInspectorReadsUnixPeerCredentials() throws {
        let inspector = DarwinProcessInspector()
        let sockPath = "/tmp/piply-peer-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(sockPath) }

        let serverFd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFd, 0)
        defer { close(serverFd) }
        var uaddr = sockaddr_un()
        uaddr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &uaddr.sun_path) { dst in
            let utf8 = Array(sockPath.utf8)
            for idx in 0..<utf8.count { dst[idx] = utf8[idx] }
            dst[utf8.count] = 0
        }
        let rc = withUnsafePointer(to: &uaddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.bind(serverFd, sptr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(rc, 0)
        XCTAssertEqual(listen(serverFd, 4), 0)

        let clientFd = try SocketIO.connectUnix(path: sockPath, deadline: Date().addingTimeInterval(2.0))
        defer { close(clientFd) }
        let accepted = accept(serverFd, nil, nil)
        XCTAssertGreaterThanOrEqual(accepted, 0)
        defer { close(accepted) }

        let creds = try XCTUnwrap(inspector.unixPeerCredentials(fd: clientFd))
        XCTAssertEqual(creds.uid, getuid())
        XCTAssertEqual(creds.pid, getpid())
    }

    func testGatedSpawnerCreatesOwnSessionAndAbortsBeforeExec() throws {
        let logURL = root.appendingPathComponent("spawn.log")
        let spawner = GatedSpawner()
        let pending = try spawner.begin(request: GatedSpawnRequest(
            executablePath: "/bin/sleep",
            arguments: ["/bin/sleep", "10"],
            workingDirectory: root.path,
            environment: ["PATH": "/usr/bin:/bin"],
            logPath: logURL.path,
            discardStdio: false
        ))
        XCTAssertGreaterThan(pending.pid, 0)
        XCTAssertEqual(getpgid(pending.pid), pending.pid)
        XCTAssertEqual(getsid(pending.pid), pending.pid)

        let aborted = spawner.abort(pending: pending)
        XCTAssertTrue(aborted)
        XCTAssertNotEqual(kill(pending.pid, 0), 0)

        let pending2 = try spawner.begin(request: GatedSpawnRequest(
            executablePath: "/bin/sleep",
            arguments: ["/bin/sleep", "10"],
            workingDirectory: root.path,
            environment: ["PATH": "/usr/bin:/bin"],
            logPath: logURL.path,
            discardStdio: true
        ))
        try spawner.commit(pending: pending2)
        defer {
            kill(pending2.pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pending2.pid, &status, 0)
        }
        let inspector = DarwinProcessInspector()
        let live = try XCTUnwrap(inspector.liveIdentity(pid: pending2.pid))
        XCTAssertEqual(live.sid, pending2.pid)
        XCTAssertEqual(live.pgid, pending2.pid)
    }

    func testLogSinkRotationAndRedactedBoundedTail() throws {
        let logURL = root.appendingPathComponent("noisy.log")
        let big = String(repeating: "line token=secret123\n", count: 100)
        try AtomicFileWriter.writePrivate(Data(big.utf8), to: logURL)
        try LogSinkManager.rotateBeforeStart(logURL: logURL, maxBytes: 512)
        XCTAssertFalse(FileManager.default.fileExists(atPath: logURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path + ".1"))

        let fresh = "boot\npassword=hidden\nyamabiko: the exit takes streams\n"
        try AtomicFileWriter.writePrivate(Data(fresh.utf8), to: logURL)
        let redactor = LogRedactor(
            patterns: ["(?i)password=\\S+"],
            signals: [LogSignalRule(pattern: "the exit takes streams", badge: "Streams", severity: .ok)]
        )
        let tail = try LogSinkManager.readTail(
            logURL: logURL,
            maxLines: 10,
            maxBytes: 4096,
            redactor: redactor
        )
        XCTAssertEqual(tail.lines.count, 3)
        XCTAssertFalse(tail.lines.joined().contains("hidden"))
        XCTAssertEqual(tail.latestSignal?.badge, "Streams")
    }

    func testBackoffPolicyCapsAndResetsAfterStableWindow() {
        var policy = BackoffPolicy(baseDelaySec: 1.0, maxDelaySec: 8.0, maxRetriesInWindow: 3, stableResetSec: 60.0)
        XCTAssertEqual(policy.nextDelay(now: 100, isDeterministicFailure: true), nil)
        XCTAssertEqual(policy.nextDelay(now: 100, isDeterministicFailure: false), 1.0)
        XCTAssertEqual(policy.nextDelay(now: 105, isDeterministicFailure: false), 2.0)
        XCTAssertEqual(policy.nextDelay(now: 110, isDeterministicFailure: false), 4.0)
        XCTAssertNil(policy.nextDelay(now: 115, isDeterministicFailure: false))
        policy.recordStableRun(uptimeSec: 65.0)
        XCTAssertEqual(policy.nextDelay(now: 200, isDeterministicFailure: false), 1.0)
    }

    func testBindPolicyAuditRejectsWildcardAndNonLoopbackControl() {
        let loopSocks = makeSock(AF_INET, "127.0.0.1", 10808, true, false)
        let loopMetrics = makeSock(AF_INET, "127.0.0.1", 19302, true, false)
        XCTAssertNoThrow(
            try BindAuditor.audit(
                sockets: [loopSocks, loopMetrics],
                policy: .loopbackOnly,
                socksPort: 10808,
                privatePorts: [19302]
            )
        )

        let wildSocks = makeSock(AF_INET, "0.0.0.0", 10808, false, true)
        XCTAssertThrowsError(
            try BindAuditor.audit(
                sockets: [wildSocks],
                policy: .loopbackOnly,
                socksPort: 10808,
                privatePorts: []
            )
        ) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .forbiddenBind)
        }

        let wildCtrl = makeSock(AF_INET6, "::", 9301, false, true)
        XCTAssertThrowsError(
            try BindAuditor.audit(
                sockets: [loopSocks, wildCtrl],
                policy: .reviewedCustom,
                socksPort: 10808,
                privatePorts: [9301]
            )
        ) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .forbiddenBind)
        }
    }

    private func makeSock(
        _ family: Int32,
        _ address: String,
        _ port: Int,
        _ loopback: Bool,
        _ wildcard: Bool
    ) -> ListeningSocketInfo {
        ListeningSocketInfo(family: family, address: address, port: port, isLoopback: loopback, isWildcard: wildcard)
    }
}
