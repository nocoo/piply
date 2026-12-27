import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class PiplyIntegrationTests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-l3-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testSingleSessionGatedSpawnAbortAndAdoptedReaperSurvival() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()

        // 1. Gated spawn abort before GO guarantees child never executes target binary.
        let marker = root.appendingPathComponent("must-not-exist")
        let spawner = GatedSpawner()
        let pending = try spawner.begin(request: GatedSpawnRequest(
            executablePath: "/usr/bin/touch",
            arguments: ["/usr/bin/touch", marker.path],
            workingDirectory: root.path,
            environment: ["PATH": "/usr/bin:/bin"],
            logPath: "",
            discardStdio: true
        ))
        XCTAssertEqual(getsid(pending.pid), pending.pid)
        XCTAssertEqual(getpgid(pending.pid), pending.pid)
        XCTAssertTrue(spawner.abort(pending: pending))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        // 2. Start detached via cli, adopt via app, survive >150ms without ECHILD clearing record, then stop.
        let runner = root.appendingPathComponent("long-run.sh")
        try Data("#!/bin/bash\nsleep 30\n".utf8).write(to: runner)
        chmod(runner.path, 0o755)
        let store = InstanceStore(paths: paths)
        let inst = InstanceDefinition(
            id: "adopt1",
            name: "Adopt 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: try pickFreeTCPPort()),
            executableOverride: runner.path
        )
        try store.upsert(inst)

        let cliSup = InstanceSupervisor(paths: paths, ownerTag: "cli")
        let started = try cliSup.start(instanceId: "adopt1")
        let pid = try XCTUnwrap(started.pid)
        defer { _ = kill(pid, SIGKILL) }
        XCTAssertEqual(getsid(pid), pid)
        cliSup.shutdownAll(policy: .detach)

        let appSup = InstanceSupervisor(paths: paths, ownerTag: "app")
        try appSup.reconcileOnStartup()
        Thread.sleep(forTimeInterval: 0.16)
        XCTAssertEqual(appSup.snapshot(instance: inst).observedState, .running)
        XCTAssertEqual(appSup.snapshot(instance: inst).pid, pid)
        try appSup.stop(instanceId: "adopt1", timeoutSec: 2)
        XCTAssertEqual(appSup.snapshot(instance: inst).observedState, .stopped)
    }

    func testTCPCrossProcessHandoffFailsClosedWithZeroBytesAndZeroSignals() throws {
        let port = try pickFreeTCPPort()
        let captureFile = root.appendingPathComponent("rogue-received.txt")
        let readyFile = root.appendingPathComponent("rogue-ready.txt")
        let pyScript = """
        import socket, sys, time
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("127.0.0.1", \(port)))
        s.listen(4)
        open(sys.argv[1], "w").write("READY")
        conn, _ = s.accept()
        conn.settimeout(0.5)
        try:
            data = conn.recv(4096)
        except Exception:
            data = b""
        open(sys.argv[2], "wb").write(data)
        time.sleep(2.0)
        """
        let proc = try spawnPython(code: pyScript, args: [readyFile.path, captureFile.path])
        defer { proc.terminate(); proc.waitUntilExit() }
        XCTAssertTrue(waitForFile(readyFile, timeoutSec: 3.0))

        // Claim expected identity is OUR pid (legitimate process A), while TCP peer is separate child process B!
        let myIdent = try XCTUnwrap(DarwinProcessInspector().liveIdentity(pid: getpid()))
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let plugin = try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")
        let inst = InstanceDefinition(
            id: "handoff",
            name: "Handoff",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: try pickFreeTCPPort()),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: port))
        )

        XCTAssertThrowsError(try CapabilityEngine().invoke(
            plugin: plugin,
            instance: inst,
            operationId: "exits.select",
            inputs: ["exitName": "us2"],
            policy: .explicitMutation,
            expectedIdentity: myIdent
        )) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .identityUnverified)
        }

        XCTAssertTrue(waitForFile(captureFile, timeoutSec: 2.0))
        let bytesReceived = try Data(contentsOf: captureFile)
        XCTAssertEqual(bytesReceived.count, 0, "Rogue peer process B must receive ZERO mutation bytes.")
        XCTAssertTrue(proc.isRunning, "Rogue peer process B must receive ZERO signals.")
    }

    func testRealWildcardListenerFailsClosedAndTerminatesChild() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let socksPort = try pickFreeTCPPort()
        let script = root.appendingPathComponent("wildcard-server.py")
        let code = """
        #!/usr/bin/env python3
        import socket, time
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("0.0.0.0", \(socksPort)))
        s.listen(4)
        time.sleep(20)
        """
        try Data(code.utf8).write(to: script)
        chmod(script.path, 0o755)

        let inst = InstanceDefinition(
            id: "wild-real",
            name: "Wild Real",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: socksPort),
            bindPolicy: .loopbackOnly,
            executableOverride: script.path
        )
        try InstanceStore(paths: paths).upsert(inst)

        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        XCTAssertThrowsError(try sup.start(instanceId: "wild-real")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .forbiddenBind)
        }
        XCTAssertNil(try sup.readPidState(instanceId: "wild-real"))
    }

    func testPassiveDoctorAndInspectAuditZeroForbiddenCallsAndZeroSecretLeak() throws {
        let port = try pickFreeTCPPort()
        let auditFile = root.appendingPathComponent("http-audit.log")
        let readyFile = root.appendingPathComponent("audit-ready.txt")
        let secret = "SYNTH_SUPER_SECRET_TOKEN_98765"
        let dynKey = "internal-secret-host.corp.local"
        let pyScript = makeAuditServerScript(port: port, secret: secret, dynKey: dynKey)
        let proc = try spawnPython(code: pyScript, args: [readyFile.path, auditFile.path])
        defer { proc.terminate(); proc.waitUntilExit() }
        XCTAssertTrue(waitForFile(readyFile, timeoutSec: 3.0))

        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        let socksPort = try pickFreeTCPPort()
        let add = CLIRouter.execute(
            arguments: [
                "add", "--id", "aud1", "--plugin", "yamabiko", "--config-mode", "template",
                "--socks", "127.0.0.1:\(socksPort)", "--metrics", "127.0.0.1:\(port)",
                "--control", "127.0.0.1:\(port)", "--executable", "/usr/bin/true", "--json"
            ],
            environment: env
        )
        XCTAssertEqual(add.exitCode, 0)

        let doctor = CLIRouter.execute(
            arguments: ["plugin", "doctor", "yamabiko", "--instance", "aud1", "--json"],
            environment: env
        )
        XCTAssertEqual(doctor.exitCode, 0)
        XCTAssertFalse(doctor.stdout.contains(secret))
        XCTAssertFalse(doctor.stdout.contains(dynKey))

        let inspect = CLIRouter.execute(arguments: ["inspect", "aud1", "--raw", "--json"], environment: env)
        XCTAssertEqual(inspect.exitCode, 0)
        XCTAssertFalse(inspect.stdout.contains(secret))
        XCTAssertFalse(inspect.stdout.contains(dynKey))

        let auditText = (try? String(contentsOf: auditFile, encoding: .utf8)) ?? ""
        let calledPaths = Set(auditText.split(separator: "\n").map(String.init))
        XCTAssertFalse(calledPaths.contains("/nodes"))
        XCTAssertFalse(calledPaths.contains("/switch"))
        XCTAssertFalse(calledPaths.contains("/flows/cut"))
        XCTAssertFalse(calledPaths.contains("/config"))
        XCTAssertFalse(calledPaths.contains("/logs"))
        XCTAssertFalse(calledPaths.contains("/quit"))
    }
}

private extension PiplyIntegrationTests {
    func pickFreeTCPPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PiplyError(code: .runtimeError, message: "socket failed") }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0 else { throw PiplyError(code: .runtimeError, message: "bind failed") }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        return Int(UInt16(bigEndian: bound.sin_port))
    }

    func spawnPython(code: String, args: [String]) throws -> Process {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-c", code] + args
        try proc.run()
        return proc
    }

    func waitForFile(_ url: URL, timeoutSec: Double) -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: url.path) { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    func makeAuditServerScript(port: Int, secret: String, dynKey: String) -> String {
        """
        import http.server, json, sys
        ready_path, audit_path = sys.argv[1], sys.argv[2]
        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def do_GET(self):
                p = self.path.split("?")[0]
                with open(audit_path, "a") as f: f.write(p + "\\n")
                if p == "/":
                    payload = {"rtt_ms": 12.3, "secretBlock": {"\(dynKey)": "\(secret)"}}
                elif p == "/status":
                    payload = {"active": "us1", "version": "312.25", "exits": ["us1", "us2"]}
                elif p == "/flows":
                    payload = {"flows": []}
                else:
                    self.send_response(500); self.end_headers(); return
                raw = json.dumps(payload).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
        srv = http.server.HTTPServer(("127.0.0.1", \(port)), H)
        open(ready_path, "w").write("READY")
        srv.serve_forever()
        """
    }
}
