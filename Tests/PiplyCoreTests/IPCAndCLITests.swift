import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class IPCAndCLITests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-cli-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testControlSocketServerIdempotencyConflictStatusAndStaleCleanup() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()

        let counter = CallCounter()
        let server = try ControlSocketServer(socketURL: paths.socketURL) { req in
            let count = counter.increment()
            return ControlRPCResponse(
                protocolVersion: 1,
                requestId: req.requestId,
                exitCode: 0,
                stdout: "run-\(count):\(req.command)",
                stderr: "",
                status: .completed
            )
        }
        try server.start()
        defer { server.stop() }

        let client = ControlSocketClient()
        XCTAssertTrue(client.ping(socketURL: paths.socketURL, timeoutSec: 1.5))

        // First execution runs handler.
        let req1 = ControlRPCRequest(protocolVersion: 1, requestId: "req-1", command: "ls", arguments: ["--json"])
        let res1 = try client.send(request: req1, socketURL: paths.socketURL, timeoutSec: 2.0)
        XCTAssertEqual(res1.exitCode, 0)
        XCTAssertEqual(res1.stdout, "run-1:ls")

        // Same requestId + same payload returns cached result without re-executing handler.
        let res2 = try client.send(request: req1, socketURL: paths.socketURL, timeoutSec: 2.0)
        XCTAssertEqual(res2.stdout, "run-1:ls")
        XCTAssertEqual(counter.value(), 1)

        // Same requestId + different payload fails with conflict (exit code 2).
        let conflict = ControlRPCRequest(protocolVersion: 1, requestId: "req-1", command: "stop", arguments: ["a"])
        let res3 = try client.send(request: conflict, socketURL: paths.socketURL, timeoutSec: 2.0)
        XCTAssertEqual(res3.exitCode, 2)
        XCTAssertEqual(res3.status, .conflict)

        // request.status returns completed response for req-1.
        let statusReq = ControlRPCRequest(
            protocolVersion: 1,
            requestId: "stat-1",
            command: "request.status",
            arguments: ["req-1"]
        )
        let statusRes = try client.send(request: statusReq, socketURL: paths.socketURL, timeoutSec: 2.0)
        XCTAssertEqual(statusRes.exitCode, 0)
        XCTAssertTrue(statusRes.stdout.contains("completed"))

        // Active socket refuses stale cleanup.
        XCTAssertThrowsError(try ControlSocketSecurity.cleanStaleSocketIfSafe(at: paths.socketURL))
        server.stop()

        // Non-socket regular file at socket path refuses unlink (fail closed).
        try AtomicFileWriter.writePrivate(Data("not a socket".utf8), to: paths.socketURL)
        XCTAssertThrowsError(try ControlSocketSecurity.cleanStaleSocketIfSafe(at: paths.socketURL)) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .permissionDenied)
        }
    }

    func testCLIRouterVersionHelpSkillConfigAndPluginCommands() throws {
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        let ver = CLIRouter.execute(arguments: ["--version"], environment: env)
        XCTAssertEqual(ver.exitCode, 0)
        XCTAssertTrue(ver.stdout.contains(PiplyVersion.current))

        let help = CLIRouter.execute(arguments: ["--help"], environment: env)
        XCTAssertEqual(help.exitCode, 0)
        XCTAssertTrue(help.stdout.contains("piply"))

        let skill = CLIRouter.execute(arguments: ["--skill"], environment: env)
        XCTAssertEqual(skill.exitCode, 0)
        XCTAssertTrue(skill.stdout.contains("piply"))
        XCTAssertFalse(skill.stdout.lowercased().contains("flclash"))

        let cfgSet = CLIRouter.execute(arguments: ["config", "set", "quitPolicy", "detach", "--json"], environment: env)
        XCTAssertEqual(cfgSet.exitCode, 0)
        let cfgGet = CLIRouter.execute(arguments: ["config", "get", "quitPolicy", "--json"], environment: env)
        XCTAssertEqual(cfgGet.exitCode, 0)
        XCTAssertTrue(cfgGet.stdout.contains("detach"))
        let cfgPath = CLIRouter.execute(arguments: ["config", "path"], environment: env)
        XCTAssertEqual(cfgPath.exitCode, 0)
        XCTAssertTrue(cfgPath.stdout.contains("config.json"))

        let plist = CLIRouter.execute(arguments: ["plugin", "list", "--json"], environment: env)
        XCTAssertEqual(plist.exitCode, 0)
        XCTAssertTrue(plist.stdout.contains("yamabiko"))
        let pshow = CLIRouter.execute(arguments: ["plugin", "show", "yamabiko", "--json"], environment: env)
        XCTAssertEqual(pshow.exitCode, 0)
        XCTAssertTrue(pshow.stdout.contains("telemetry.metrics"))

        let doc = CLIRouter.execute(arguments: ["doctor", "--json"], environment: env)
        XCTAssertEqual(doc.exitCode, 0)
        XCTAssertTrue(doc.stdout.contains("\"ok\":true"))
    }

    func testCLIRouterInstanceLifecycleLogsProbeAndCapabilityCommands() throws {
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        let script = root.appendingPathComponent("mock-bin.sh")
        try Data("#!/bin/bash\necho 'yamabiko: the exit takes streams' >> \"$4\"\nsleep 30\n".utf8).write(to: script)
        chmod(script.path, 0o755)

        let ctrlSrv = try makeCLIControlServer()
        defer { ctrlSrv.close() }
        let metricsSrv = try RoutingTCPHTTPServer { _ in
            FakeHTTPResponse(
                statusCode: 200,
                contentType: "application/json",
                body: Data("{\"rtt_ms\":15.0,\"loss_pct\":0.0,\"btlbw_mbps\":90.0,\"secured\":true}".utf8)
            )
        }
        defer { metricsSrv.close() }

        let add = CLIRouter.execute(
            arguments: [
                "add", "--id", "n1", "--plugin", "yamabiko", "--config-mode", "template",
                "--socks", "127.0.0.1:47101", "--metrics", "127.0.0.1:\(metricsSrv.port)",
                "--control", "127.0.0.1:\(ctrlSrv.port)", "--executable", script.path, "--json"
            ],
            environment: env
        )
        XCTAssertEqual(add.exitCode, 0)

        let ls = CLIRouter.execute(arguments: ["ls", "--json"], environment: env)
        XCTAssertEqual(ls.exitCode, 0)
        XCTAssertTrue(ls.stdout.contains("\"id\":\"n1\""))

        let start = CLIRouter.execute(arguments: ["start", "n1", "--json"], environment: env)
        XCTAssertEqual(start.exitCode, 0)
        defer { _ = CLIRouter.execute(arguments: ["stop", "n1", "--json"], environment: env) }

        let inspect = CLIRouter.execute(arguments: ["inspect", "n1", "--raw", "--json"], environment: env)
        XCTAssertEqual(inspect.exitCode, 0)
        XCTAssertTrue(inspect.stdout.contains("rttMs"))

        XCTAssertEqual(CLIRouter.execute(arguments: ["exits", "n1", "--json"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["flows", "n1", "--json"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["probe-targets", "n1", "--json"], environment: env).exitCode, 0)
        XCTAssertEqual(
            CLIRouter.execute(
                arguments: ["plugin", "doctor", "yamabiko", "--instance", "n1", "--json"],
                environment: env
            ).exitCode,
            0
        )
        let cutNoYes = CLIRouter.execute(
            arguments: ["cut-flows", "n1", "--name", "example.com", "--json"],
            environment: env
        )
        XCTAssertEqual(cutNoYes.exitCode, 2)
        XCTAssertEqual(CLIRouter.execute(arguments: ["logs", "n1", "-n", "20", "--json"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["stop", "n1", "--json"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["rm", "n1", "--yes", "--json"], environment: env).exitCode, 0)
    }

    func testCLIRouterOnlineDispatchViaControlSocketAndOwnerLockFence() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]

        // Start a real ControlSocketServer acting as online App owner.
        let server = try ControlSocketServer(socketURL: paths.socketURL) { req in
            let res = CLIRouter.execute(
                arguments: [req.command] + req.arguments,
                environment: env,
                isOwnerServer: true
            )
            return ControlRPCResponse(
                protocolVersion: 1,
                requestId: req.requestId,
                exitCode: res.exitCode,
                stdout: res.stdout,
                stderr: res.stderr,
                status: .completed
            )
        }
        try server.start()
        defer { server.stop() }

        let res = CLIRouter.execute(arguments: ["ls", "--json"], environment: env)
        XCTAssertEqual(res.exitCode, 0)
        XCTAssertTrue(res.stdout.contains("\"ok\":true"))
        server.stop()

        // If owner.lock is held while socket is absent, offline mutation refuses to corrupt state.
        let heldLock = try FileLock.acquire(at: paths.ownerLockURL, nonBlocking: true)
        XCTAssertNotNil(heldLock)
        defer { heldLock?.release() }
        let blocked = CLIRouter.execute(arguments: ["config", "set", "quitPolicy", "stop", "--json"], environment: env)
        XCTAssertEqual(blocked.exitCode, 1)
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }

    func value() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private extension IPCAndCLITests {
    func makeCLIControlServer() throws -> RoutingTCPHTTPServer {
        try RoutingTCPHTTPServer { req in
            if req.hasPrefix("GET /status ") {
                let body = Data("{\"active\":\"us1\",\"version\":\"312.25\",\"exits\":[\"us1\",\"us2\"]}".utf8)
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: body)
            }
            if req.hasPrefix("GET /flows ") {
                let body = Data("{\"flows\":[]}".utf8)
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: body)
            }
            if req.hasPrefix("GET /nodes ") {
                let body = Data("{\"nodes\":[]}".utf8)
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: body)
            }
            return FakeHTTPResponse(statusCode: 404, contentType: "text/plain", body: Data("none".utf8))
        }
    }
}
