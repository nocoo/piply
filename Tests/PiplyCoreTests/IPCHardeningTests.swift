import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class IPCHardeningTests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-ipch-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testInFlightNonEvictionAndByteCappedCache() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let releaseSlow = DispatchSemaphore(value: 0)
        let enteredSlow = DispatchSemaphore(value: 0)
        let server = try makeHardeningServer(paths: paths, enteredSlow: enteredSlow, releaseSlow: releaseSlow)
        try server.start()
        defer { server.stop() }
        let client = ControlSocketClient()

        let slowDone = expectation(description: "slow mutation finished")
        DispatchQueue.global().async {
            let slowReq = ControlRPCRequest(requestId: "slow-1", command: "start", arguments: ["slow"])
            let resp = try? client.send(request: slowReq, socketURL: paths.socketURL, timeoutSec: 5.0)
            XCTAssertEqual(resp?.stdout, "slow-done")
            slowDone.fulfill()
        }
        XCTAssertEqual(enteredSlow.wait(timeout: .now() + 2), .success)

        for idx in 0..<150 {
            let cachedReq = ControlRPCRequest(
                requestId: "rd-\(idx)",
                command: "ls",
                arguments: [],
                explicitRequestId: true
            )
            XCTAssertEqual(try client.send(request: cachedReq, socketURL: paths.socketURL, timeoutSec: 2.0).exitCode, 0)
        }
        XCTAssertGreaterThan(server.retainedCacheBytes, 0)
        XCTAssertLessThanOrEqual(server.retainedCacheBytes, 256 * 1024)

        let dupResp = try client.send(
            request: ControlRPCRequest(requestId: "slow-1", command: "start", arguments: ["slow"]),
            socketURL: paths.socketURL,
            timeoutSec: 2.0
        )
        XCTAssertEqual(dupResp.status, .pending)

        releaseSlow.signal()
        wait(for: [slowDone], timeout: 3.0)
        XCTAssertTrue(server.beginShutdownAndDrain(timeoutSec: 2.0))
    }

    func testOversizeReplyFallbackAndAdmissionFreeze() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let sem = DispatchSemaphore(value: 1)
        let server = try makeHardeningServer(paths: paths, enteredSlow: sem, releaseSlow: sem)
        try server.start()
        defer { server.stop() }
        let client = ControlSocketClient()

        let huge = try client.send(
            request: ControlRPCRequest(requestId: "huge-1", command: "ls", arguments: ["--huge", "--json"]),
            socketURL: paths.socketURL,
            timeoutSec: 2.0
        )
        XCTAssertEqual(huge.exitCode, 1)
        XCTAssertTrue(huge.stdout.contains("\"ok\":false"))

        server.setAdmissionFrozen(true)
        let frozen = try client.send(
            request: ControlRPCRequest(requestId: "frz-1", command: "stop", arguments: ["--all", "--json"]),
            socketURL: paths.socketURL,
            timeoutSec: 2.0
        )
        XCTAssertEqual(frozen.status, .conflict)
        XCTAssertTrue(frozen.stdout.contains("REQUEST_CONFLICT"))
        try assertExactFiveEnvelopeKeys(frozen.stdout)
    }

    func testStrictCLIValidationOwnerContextAndDiagnosticRedaction() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]

        for bad in [
            ["ls", "--unknown-flag"],
            ["add", "--socks", "--json"],
            ["stop", "n1", "--all"],
            ["stop", "n1", "--timeout", "abc"],
            ["logs", "n1", "-n", "0"]
        ] {
            let res = CLIRouter.execute(arguments: bad + ["--json"], environment: env)
            XCTAssertEqual(res.exitCode, 2, "Expected exit 2 for \(bad)")
            try assertExactFiveEnvelopeKeys(res.stdout)
        }

        let ownerCtx = CLIContext(paths: paths, ownerTag: "app")
        let wrongRoot = CLIRouter.execute(
            arguments: ["--config-dir", "/tmp/other-piply-root", "ls", "--json"],
            environment: env,
            isOwnerServer: true,
            ownerContext: ownerCtx
        )
        XCTAssertEqual(wrongRoot.exitCode, 2)
        XCTAssertTrue(wrongRoot.stdout.contains("REQUEST_CONFLICT"))

        let addRes = CLIRouter.execute(
            arguments: [
                "add", "--id", "sec1", "--plugin", "ssh-socks", "--config-mode", "none",
                "--arg", "ssh_target=SECRET-HOST-VALUE", "--socks", "127.0.0.1:47901", "--json"
            ],
            environment: env
        )
        XCTAssertEqual(addRes.exitCode, 0)
        try assertExactFiveEnvelopeKeys(addRes.stdout)
        XCTAssertEqual(CLIRouter.execute(
            arguments: [
                "add", "--id", "sec1", "--plugin", "ssh-socks", "--config-mode", "none",
                "--arg", "ssh_target=other", "--socks", "127.0.0.1:47902", "--json"
            ],
            environment: env
        ).exitCode, 2)

        let inspect = CLIRouter.execute(arguments: ["inspect", "sec1", "--json"], environment: env)
        XCTAssertEqual(inspect.exitCode, 0)
        XCTAssertFalse(inspect.stdout.contains("SECRET-HOST-VALUE"))
        XCTAssertTrue(inspect.stdout.contains("\"configuredKeys\":[\"ssh_target\"]"))
    }

    func testPluginDoctorMismatchLogFollowAndCapabilityOutcomeMapping() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        let srv = try RoutingTCPHTTPServer { req in
            if req.hasPrefix("GET /flows ") {
                return FakeHTTPResponse(statusCode: 404, contentType: "text/plain", body: Data("off".utf8))
            }
            return FakeHTTPResponse(statusCode: 400, contentType: "application/json", body: Data("{}".utf8))
        }
        defer { srv.close() }
        XCTAssertEqual(CLIRouter.execute(
            arguments: [
                "add", "--id", "cap1", "--plugin", "yamabiko", "--config-mode", "template",
                "--socks", "127.0.0.1:47910", "--control", "127.0.0.1:\(srv.port)", "--json"
            ],
            environment: env
        ).exitCode, 0)

        let mismatchDoc = CLIRouter.execute(
            arguments: ["plugin", "doctor", "ssh-socks", "--instance", "cap1", "--json"],
            environment: env
        )
        XCTAssertEqual(mismatchDoc.exitCode, 2)

        try AtomicFileWriter.writePrivate(Data("line-one\nline-two\n".utf8), to: paths.logFileURL(for: "cap1"))
        let follow = CLIRouter.execute(
            arguments: ["logs", "cap1", "-f", "--max-events", "2", "--timeout", "1", "--json"],
            environment: env
        )
        XCTAssertEqual(follow.exitCode, 0)
        let ndLines = follow.stdout.split(separator: "\n").map(String.init)
        XCTAssertEqual(ndLines.count, 2)
        try assertExactFiveEnvelopeKeys(ndLines[0])

        let flows = CLIRouter.execute(arguments: ["flows", "cap1", "--json"], environment: env)
        XCTAssertEqual(flows.exitCode, 2)
        XCTAssertTrue(flows.stdout.contains("\"ok\":false"))
        XCTAssertTrue(flows.stdout.contains("CAPABILITY_UNSUPPORTED"))
        try assertExactFiveEnvelopeKeys(flows.stdout)

        XCTAssertEqual(CLIRouter.execute(arguments: ["flows", "cap1"], environment: env).exitCode, 2)
        let followPlain = CLIRouter.execute(
            arguments: ["logs", "cap1", "-f", "--max-events", "1", "--timeout", "1"],
            environment: env
        )
        XCTAssertEqual(followPlain.exitCode, 0)
        XCTAssertTrue(followPlain.stdout.contains("line-two"))
    }

    func testDiagnosticsAndDiagnosticSnapshotRoundTrip() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let absentPaths = try ConfigPaths.resolve(
            explicitRoot: root.appendingPathComponent("nonexistent").path,
            env: ["PIPLY_TEST_MODE": "1"]
        )
        let diag = EnvironmentDiagnosticsSnapshot.inspect(paths: absentPaths)
        XCTAssertEqual(diag.rootDirectoryMode, "absent")
        let rtDiag = try JSONDecoder().decode(EnvironmentDiagnosticsSnapshot.self, from: JSONEncoder().encode(diag))
        XCTAssertEqual(rtDiag, diag)

        let inst = InstanceDefinition(
            id: "rt1",
            name: "RT1",
            pluginId: "yamabiko",
            configSource: .externalConfig(ExternalConfigSource(path: "/tmp/a.toml")),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 47919)
        )
        let snap = DiagnosticInstanceSnapshot(from: InstanceRuntimeSnapshot(instance: inst, observedState: .stopped))
        let rtSnap = try JSONDecoder().decode(DiagnosticInstanceSnapshot.self, from: JSONEncoder().encode(snap))
        XCTAssertEqual(rtSnap, snap)
        XCTAssertEqual(rtSnap.configSummary, snap.configSummary)
    }

    private func makeHardeningServer(
        paths: ConfigPaths,
        enteredSlow: DispatchSemaphore,
        releaseSlow: DispatchSemaphore
    ) throws -> ControlSocketServer {
        try ControlSocketServer(socketURL: paths.socketURL) { req in
            if req.command == "start" && req.arguments.first == "slow" {
                enteredSlow.signal()
                _ = releaseSlow.wait(timeout: .now() + 5)
                return ControlRPCResponse(
                    requestId: req.requestId, exitCode: 0, stdout: "slow-done", stderr: "", status: .completed
                )
            }
            if req.command == "ls" && req.arguments.first == "--huge" {
                return ControlRPCResponse(
                    requestId: req.requestId,
                    exitCode: 0,
                    stdout: String(repeating: "X", count: 600_000),
                    stderr: "",
                    status: .completed
                )
            }
            return ControlRPCResponse(
                requestId: req.requestId,
                exitCode: 0,
                stdout: String(repeating: "A", count: 4096),
                stderr: "",
                status: .completed
            )
        }
    }

    private func assertExactFiveEnvelopeKeys(_ raw: String) throws {
        let data = try XCTUnwrap(raw.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8))
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), Set(["ok", "command", "generatedAt", "data", "error"]))
    }
}
