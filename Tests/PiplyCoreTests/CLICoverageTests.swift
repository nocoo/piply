import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class CLICoverageTests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-cov-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testCLIConfigAllKeysAndErrorPaths() throws {
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        XCTAssertEqual(CLIRouter.execute(arguments: [], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["--version", "--json"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["config", "show"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["config", "show", "--json"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["config", "path", "--json"], environment: env).exitCode, 0)

        let updates: [(String, String)] = [
            ("quitPolicy", "ask"),
            ("launchAtLogin", "true"),
            ("portPool.endPort", "10950"),
            ("portPool.startPort", "10900"),
            ("logBufferLines", "500"),
            ("logBufferMaxBytes", "65536"),
            ("probeTimeoutMs", "1500")
        ]
        for (key, val) in updates {
            XCTAssertEqual(CLIRouter.execute(arguments: ["config", "set", key, val], environment: env).exitCode, 0)
            let got = CLIRouter.execute(arguments: ["config", "get", key], environment: env)
            XCTAssertEqual(got.exitCode, 0)
            XCTAssertEqual(got.stdout.trimmingCharacters(in: .whitespacesAndNewlines), val)
        }

        let badCmds: [[String]] = [
            ["unknown-cmd"], ["ls", "--config-dir"], ["config", "badsub"], ["config", "get"],
            ["config", "get", "nope"], ["config", "set", "quitPolicy"], ["config", "set", "quitPolicy", "bad"],
            ["config", "set", "launchAtLogin", "bad"], ["config", "set", "probeTimeoutMs", "bad"],
            ["config", "set", "nope", "1"]
        ]
        for args in badCmds {
            XCTAssertEqual(CLIRouter.execute(arguments: args, environment: env).exitCode, 2)
        }
    }

    func testCLIPluginSubcommandsAndDoctorPlainText() throws {
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        XCTAssertEqual(CLIRouter.execute(arguments: ["doctor"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["plugin", "list"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["plugin", "show", "yamabiko"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["plugin", "show"], environment: env).exitCode, 2)
        XCTAssertEqual(CLIRouter.execute(arguments: ["plugin", "badsub"], environment: env).exitCode, 2)
        XCTAssertEqual(CLIRouter.execute(arguments: ["plugin", "validate"], environment: env).exitCode, 2)
        XCTAssertEqual(CLIRouter.execute(arguments: ["plugin", "trust"], environment: env).exitCode, 2)
        XCTAssertEqual(CLIRouter.execute(arguments: ["plugin", "trust", "yamabiko"], environment: env).exitCode, 2)
        XCTAssertEqual(CLIRouter.execute(arguments: ["plugin", "doctor"], environment: env).exitCode, 2)
        XCTAssertEqual(CLIRouter.execute(arguments: ["plugin", "doctor", "yamabiko"], environment: env).exitCode, 1)

        // Validate built-in yamabiko manifest file & directory, and trust with explicit executable.
        let builtIn = try PluginResourceResolver.resolveBuiltInPluginsDirectory(env: env)
        let yDir = builtIn.appendingPathComponent("yamabiko")
        let yManifest = yDir.appendingPathComponent("manifest.json")
        XCTAssertEqual(CLIRouter.execute(arguments: ["plugin", "validate", yDir.path], environment: env).exitCode, 0)
        XCTAssertEqual(
            CLIRouter.execute(arguments: ["plugin", "validate", yManifest.path, "--json"], environment: env).exitCode,
            0
        )
        XCTAssertEqual(
            CLIRouter.execute(
                arguments: ["plugin", "trust", "yamabiko", "--executable", "/usr/bin/true", "--yes"],
                environment: env
            ).exitCode,
            0
        )
        XCTAssertEqual(
            CLIRouter.execute(
                arguments: ["plugin", "trust", "yamabiko", "--executable", "/usr/bin/true", "--yes", "--json"],
                environment: env
            ).exitCode,
            0
        )
    }

    func testCLIPlainTextLifecycleAddSetBatchRestartProbeAndErrors() throws {
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        let pE1 = try FakeSOCKS5Fixture.allocateFreePort()
        let pS1 = try FakeSOCKS5Fixture.allocateFreePort()
        let pE1New = try FakeSOCKS5Fixture.allocateFreePort()
        let pM1 = try FakeSOCKS5Fixture.allocateFreePort()
        let pC1 = try FakeSOCKS5Fixture.allocateFreePort()
        let scriptE1 = root.appendingPathComponent("runner-e1.py")
        try FakeSOCKS5Fixture.writeScript(at: scriptE1, port: pE1New)
        let scriptS1 = root.appendingPathComponent("runner-s1.py")
        try FakeSOCKS5Fixture.writeScript(at: scriptS1, port: pS1)
        let extCfg = root.appendingPathComponent("ext.toml")
        try AtomicFileWriter.writePrivate(Data("socks-listen = \"127.0.0.1:\(pE1)\"\n".utf8), to: extCfg)

        // Empty ls plain text.
        XCTAssertTrue(CLIRouter.execute(arguments: ["ls"], environment: env).stdout.contains("No instances"))

        // Add external, template, and none modes + error branches.
        XCTAssertEqual(CLIRouter.execute(arguments: ["add"], environment: env).exitCode, 2)
        let addE1 = [
            "add", "--id", "e1", "--plugin", "yamabiko", "--config-mode", "external",
            "--config-file", extCfg.path, "--socks", "127.0.0.1:\(pE1)", "--executable", scriptE1.path
        ]
        let addS1 = [
            "add", "--id", "s1", "--plugin", "ssh-socks", "--config-mode", "none",
            "--arg", "ssh_target=host.local", "--socks", "127.0.0.1:\(pS1)", "--executable", scriptS1.path
        ]
        let setE1 = [
            "set", "e1", "--name", "ExtOne", "--socks", "127.0.0.1:\(pE1New)",
            "--metrics", "127.0.0.1:\(pM1)", "--control", "127.0.0.1:\(pC1)",
            "--bind-policy", "loopbackOnly", "--executable", scriptE1.path
        ]
        for args in [addE1, addS1, setE1, ["set", "e1", "--name", "E1", "--json"], ["start", "--all"]] {
            XCTAssertEqual(CLIRouter.execute(arguments: args, environment: env).exitCode, 0)
        }
        defer { _ = CLIRouter.execute(arguments: ["stop", "--all"], environment: env) }
        for cmd in [["ls"], ["inspect", "e1"], ["restart", "s1"], ["restart", "s1", "--json"], ["logs", "s1"]] {
            XCTAssertEqual(CLIRouter.execute(arguments: cmd, environment: env).exitCode, 0)
        }
        XCTAssertEqual(CLIRouter.execute(arguments: ["probe", "--all"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["probe", "s1", "--json"], environment: env).exitCode, 0)
        for cmd in [
            ["stop", "--all", "--json"], ["stop", "s1"], ["rm", "s1", "--yes"]
        ] {
            XCTAssertEqual(CLIRouter.execute(arguments: cmd, environment: env).exitCode, 0)
        }
        XCTAssertEqual(CLIRouter.execute(arguments: ["rm", "e1"], environment: env).exitCode, 2)
    }

    func testCLICapabilityPlainTextSwitchGuardsAndRequestStatus() throws {
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        let extCfg = root.appendingPathComponent("e2.toml")
        try AtomicFileWriter.writePrivate(Data("socks-listen = \"127.0.0.1:47211\"\n".utf8), to: extCfg)

        let ctrlSrv = try RoutingTCPHTTPServer { req in
            if req.hasPrefix("GET /status ") {
                return FakeHTTPResponse(
                    statusCode: 200,
                    contentType: "application/json",
                    body: Data("{\"active\":\"us1\",\"exits\":[\"us1\",\"us2\"]}".utf8)
                )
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
        defer { ctrlSrv.close() }

        XCTAssertEqual(
            CLIRouter.execute(
                arguments: [
                    "add", "--id", "c1", "--plugin", "yamabiko", "--config-mode", "external",
                    "--config-file", extCfg.path, "--socks", "127.0.0.1:47211",
                    "--control", "127.0.0.1:\(ctrlSrv.port)", "--executable", "/usr/bin/true"
                ],
                environment: env
            ).exitCode,
            0
        )

        // Plain-text exits, flows, probe-targets, plugin doctor.
        XCTAssertEqual(CLIRouter.execute(arguments: ["exits", "c1"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["flows", "c1"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["probe-targets", "c1"], environment: env).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["plugin", "doctor", "yamabiko"], environment: env).exitCode, 0)

        // switch on externalConfig requires --yes; missing exit arg fails with 2; cut-flows missing --name fails 2.
        // Stopped instances fail closed with requestConflict (exit 2) before touching control endpoints.
        XCTAssertEqual(CLIRouter.execute(arguments: ["switch", "c1"], environment: env).exitCode, 2)
        XCTAssertEqual(CLIRouter.execute(arguments: ["switch", "c1", "us2"], environment: env).exitCode, 2)
        XCTAssertEqual(CLIRouter.execute(arguments: ["switch", "c1", "us2", "--yes"], environment: env).exitCode, 2)
        XCTAssertEqual(CLIRouter.execute(arguments: ["cut-flows", "c1"], environment: env).exitCode, 2)
        XCTAssertEqual(
            CLIRouter.execute(arguments: ["cut-flows", "c1", "--name", "x.com", "--yes"], environment: env).exitCode,
            2
        )
        XCTAssertEqual(CLIRouter.execute(arguments: ["request-status"], environment: env).exitCode, 2)
        XCTAssertEqual(CLIRouter.execute(arguments: ["request-status", "r1"], environment: env).exitCode, 1)
    }

    func testControlSocketStaleUnlinkAndProtocolVersionError() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]

        // Create a real dead Unix socket file and verify cleanStaleSocketIfSafe unlinks it cleanly.
        let deadFd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(deadFd, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(paths.socketURL.path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            for idx in 0..<bytes.count { dst[idx] = bytes[idx] }
            dst[bytes.count] = 0
        }
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(deadFd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        Darwin.close(deadFd)
        XCTAssertNoThrow(try ControlSocketSecurity.cleanStaleSocketIfSafe(at: paths.socketURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.socketURL.path))

        // Start server and query request-status via CLIRouter + test bad protocol version.
        let server = try ControlSocketServer(socketURL: paths.socketURL) { req in
            ControlRPCResponse(requestId: req.requestId, exitCode: 0, stdout: "ok\n", stderr: "", status: .completed)
        }
        try server.start()
        defer { server.stop() }

        let badVer = ControlRPCRequest(protocolVersion: 99, requestId: "v99", command: "ls", arguments: [])
        let badResp = try ControlSocketClient().send(request: badVer, socketURL: paths.socketURL, timeoutSec: 2.0)
        XCTAssertEqual(badResp.exitCode, 2)

        XCTAssertEqual(CLIRouter.execute(arguments: ["request-status", "missing-id"], environment: env).exitCode, 1)
        let longPath = URL(fileURLWithPath: "/tmp/" + String(repeating: "a", count: 110))
        XCTAssertThrowsError(try ControlSocketSecurity.validateSocketPath(longPath)) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .socketPathTooLong)
        }
    }
}
