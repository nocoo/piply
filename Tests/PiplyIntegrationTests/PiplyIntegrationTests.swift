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

    func testGatedSpawnAbortPreventsTargetExec() throws {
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
    }

    func testTrueNonDirectChildAdoptionAndStop() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()

        let socksPort = try pickFreeTCPPort()
        let grandchildPidFile = root.appendingPathComponent("grandchild.pid")
        let launcher = try spawnPython(
            code: makeDetachedGrandchildScript(socksPort: socksPort),
            args: [grandchildPidFile.path]
        )
        launcher.waitUntilExit()
        XCTAssertTrue(waitForFile(grandchildPidFile, timeoutSec: 3.0))
        let pidStr = try String(contentsOf: grandchildPidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let adoptedPid = try XCTUnwrap(Int32(pidStr))
        defer { _ = kill(adoptedPid, SIGKILL) }

        var wstatus: Int32 = 0
        XCTAssertEqual(waitpid(adoptedPid, &wstatus, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD, "Adopted process must be a genuine non-direct-child.")

        let liveIdent = try XCTUnwrap(DarwinProcessInspector().liveIdentity(pid: adoptedPid))
        let inst = try registerAdoptedInstance(paths: paths, socksPort: socksPort, identity: liveIdent)

        let appSup = InstanceSupervisor(paths: paths, ownerTag: "app")
        try appSup.reconcileOnStartup()
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(appSup.snapshot(instance: inst).observedState, .running)
        XCTAssertEqual(appSup.snapshot(instance: inst).pid, adoptedPid)

        try appSup.stop(instanceId: "adopt1", timeoutSec: 2)
        XCTAssertEqual(appSup.snapshot(instance: inst).observedState, .stopped)
        XCTAssertTrue(waitForPidDead(adoptedPid, timeoutSec: 2.0))
    }

    func testTwoListenerTCPHandoffFailsClosedWithZeroBytesAndZeroSignals() throws {
        let portA = try pickFreeTCPPort()
        let portB = try pickFreeTCPPort()
        let readyA = root.appendingPathComponent("ready-a.txt")
        let readyB = root.appendingPathComponent("ready-b.txt")
        let captureB = root.appendingPathComponent("rogue-received.txt")
        let signalsB = root.appendingPathComponent("rogue-signals.txt")

        let procA = try spawnPython(code: makeListenerScript(port: portA, acceptOnce: false), args: [readyA.path])
        defer { procA.terminate(); procA.waitUntilExit() }
        let procB = try spawnPython(
            code: makeRogueCaptureScript(port: portB),
            args: [readyB.path, captureB.path, signalsB.path]
        )
        defer { procB.terminate(); procB.waitUntilExit() }
        XCTAssertTrue(waitForFile(readyA, timeoutSec: 3.0))
        XCTAssertTrue(waitForFile(readyB, timeoutSec: 3.0))

        // Expected identity is legitimate Process A, while control endpoint connects to separate Process B!
        let identA = try XCTUnwrap(DarwinProcessInspector().liveIdentity(pid: procA.processIdentifier))
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let plugin = try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")
        let inst = InstanceDefinition(
            id: "handoff",
            name: "Handoff",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: try pickFreeTCPPort()),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: portB))
        )

        let acceptStore = try seedAcceptanceStore(paths: paths, plugin: plugin, exePath: identA.executablePath)
        let pinnedA = makeRunningPidState(instance: inst, plugin: plugin, identity: identA)
        XCTAssertThrowsError(try CapabilityEngine(acceptanceStore: acceptStore).invoke(
            plugin: plugin,
            instance: inst,
            operationId: "exits.select",
            inputs: ["exitName": "us2"],
            policy: .explicitMutation,
            expectedIdentity: identA,
            pinnedState: pinnedA
        )) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .identityUnverified)
        }

        XCTAssertTrue(waitForFile(captureB, timeoutSec: 2.0))
        XCTAssertEqual(try Data(contentsOf: captureB).count, 0, "Rogue peer B must receive ZERO mutation bytes.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: signalsB.path), "Rogue peer B must receive ZERO signals.")
        XCTAssertTrue(procA.isRunning)
        XCTAssertTrue(procB.isRunning)
    }

    func testRealWildcardListenerFailsClosedAndKillsChildProcess() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let socksPort = try pickFreeTCPPort()
        let pidFile = root.appendingPathComponent("wild-child.pid")
        let script = root.appendingPathComponent("wildcard-server.py")
        let code = """
        #!\(Self.leafPython)
        import os, socket, time
        open("\(pidFile.path)", "w").write(str(os.getpid()))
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
        try InstanceStore(paths: paths).create(inst)

        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        XCTAssertThrowsError(try sup.start(instanceId: "wild-real")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .forbiddenBind, "Actual error: \(err)")
        }
        XCTAssertNil(try sup.readPidState(instanceId: "wild-real"))
        XCTAssertTrue(waitForFile(pidFile, timeoutSec: 2.0))
        let wildPid = try XCTUnwrap(Int32(try String(contentsOf: pidFile, encoding: .utf8)))
        XCTAssertTrue(waitForPidDead(wildPid, timeoutSec: 2.0), "Wildcard child PID must be killed.")
    }

    func testRunningInstanceAuditPositiveGetsZeroPostsAndZeroSecretLeak() throws {
        let httpPort = try pickFreeTCPPort()
        let socksPort = try pickFreeTCPPort()
        let auditFile = root.appendingPathComponent("http-audit.log")
        let secret = "SYNTH_SUPER_SECRET_TOKEN_98765"
        let dynKey = "internal-secret-host.corp.local"
        let serverBin = root.appendingPathComponent("audit-socks-http.py")
        try Data(
            makeCombinedAuditServerScript(
                socksPort: socksPort,
                httpPort: httpPort,
                auditPath: auditFile.path,
                secret: secret,
                dynKey: dynKey
            ).utf8
        ).write(to: serverBin)
        chmod(serverBin.path, 0o755)

        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        XCTAssertEqual(CLIRouter.execute(
            arguments: [
                "add", "--id", "aud1", "--plugin", "yamabiko", "--config-mode", "template",
                "--socks", "127.0.0.1:\(socksPort)", "--metrics", "127.0.0.1:\(httpPort)",
                "--control", "127.0.0.1:\(httpPort)", "--executable", serverBin.path, "--json"
            ],
            environment: env
        ).exitCode, 0)
        XCTAssertEqual(CLIRouter.execute(arguments: ["start", "aud1", "--json"], environment: env).exitCode, 0)
        defer { _ = CLIRouter.execute(arguments: ["stop", "aud1", "--json"], environment: env) }

        let doctor = CLIRouter.execute(
            arguments: ["plugin", "doctor", "yamabiko", "--instance", "aud1", "--json"],
            environment: env
        )
        XCTAssertEqual(doctor.exitCode, 0)
        XCTAssertFalse(doctor.stdout.contains(secret) || doctor.stdout.contains(dynKey))

        let inspect = CLIRouter.execute(arguments: ["inspect", "aud1", "--raw", "--json"], environment: env)
        XCTAssertEqual(inspect.exitCode, 0)
        XCTAssertTrue(inspect.stdout.contains("rttMs"))
        XCTAssertFalse(inspect.stdout.contains(secret) || inspect.stdout.contains(dynKey))

        let auditLines = ((try? String(contentsOf: auditFile, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
        XCTAssertGreaterThanOrEqual(auditLines.filter { $0 == "GET /" }.count, 2)
        XCTAssertGreaterThanOrEqual(auditLines.filter { $0 == "GET /status" }.count, 2)
        XCTAssertFalse(auditLines.contains { $0.hasPrefix("POST ") })
        for forbidden in ["/flows", "/nodes", "/switch", "/flows/cut", "/config", "/logs", "/quit"] {
            XCTAssertFalse(auditLines.contains { $0.hasSuffix(" \(forbidden)") }, "Unexpected call to \(forbidden)")
        }
    }
}

private extension PiplyIntegrationTests {
    func registerAdoptedInstance(
        paths: ConfigPaths,
        socksPort: Int,
        identity: ProcessIdentity
    ) throws -> InstanceDefinition {
        let inst = InstanceDefinition(
            id: "adopt1",
            name: "Adopt 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: socksPort),
            executableOverride: identity.executablePath
        )
        try InstanceStore(paths: paths).create(inst)
        let record = RuntimePidState(
            instanceId: "adopt1",
            state: .running,
            operationId: "op-adopt",
            generation: 1,
            owner: "cli",
            pid: identity.pid,
            pgid: identity.pgid,
            sid: identity.sid,
            uid: identity.uid,
            executablePath: identity.executablePath,
            expectedExecutablePath: identity.executablePath,
            startTimeEpochUs: identity.startTimeEpochUs,
            logPath: paths.logFileURL(for: "adopt1").path,
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: .builtIn,
            manifestSHA256: try PluginRegistry(paths: paths).loadPlugin(id: "ssh-socks").manifestSHA256,
            startedAtEpochSec: Date().timeIntervalSince1970
        )
        try AtomicFileWriter.writePrivate(JSONEncoder().encode(record), to: paths.pidStateURL(for: "adopt1"))
        return inst
    }

    static let leafPython: String = {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        let py = "import os, subprocess; "
            + "print(subprocess.check_output(['ps', '-p', str(os.getpid()), '-o', 'comm=']).decode().strip())"
        proc.arguments = ["-c", py]
        let pipe = Pipe()
        proc.standardOutput = pipe
        try? proc.run()
        proc.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return out.isEmpty ? "/usr/bin/python3" : out
    }()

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
        proc.executableURL = URL(fileURLWithPath: Self.leafPython)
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

    func waitForPidDead(_ pid: Int32, timeoutSec: Double) -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if kill(pid, 0) == -1 && errno == ESRCH { return true }
            Thread.sleep(forTimeInterval: 0.03)
        }
        return false
    }

    func makeDetachedGrandchildScript(socksPort: Int) -> String {
        """
        import os, signal, socket, subprocess, sys
        child_code = '''
        import os, signal, socket, time
        signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("127.0.0.1", \(socksPort)))
        s.listen(4)
        time.sleep(30)
        '''
        p = subprocess.Popen(
            ["\(Self.leafPython)", "-c", child_code],
            start_new_session=True,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL
        )
        open(sys.argv[1], "w").write(str(p.pid))
        """
    }

    func makeListenerScript(port: Int, acceptOnce: Bool) -> String {
        """
        import socket, sys, time
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("127.0.0.1", \(port)))
        s.listen(4)
        open(sys.argv[1], "w").write("READY")
        if \(acceptOnce ? "True" : "False"):
            s.accept()
        time.sleep(10)
        """
    }

    func makeRogueCaptureScript(port: Int) -> String {
        """
        import signal, socket, sys, time
        sig_path = sys.argv[3]
        for sig in (signal.SIGHUP, signal.SIGUSR1, signal.SIGUSR2):
            signal.signal(sig, lambda n, _: open(sig_path, "a").write(str(n) + "\\n"))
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
    }

    func makeCombinedAuditServerScript(
        socksPort: Int,
        httpPort: Int,
        auditPath: String,
        secret: String,
        dynKey: String
    ) -> String {
        """
        #!\(Self.leafPython)
        import http.server, json, os, signal, socket, threading

        signal.signal(signal.SIGTERM, lambda *_: os._exit(0))

        def run_socks():
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(("127.0.0.1", \(socksPort)))
            s.listen(8)
            while True:
                c, _ = s.accept()
                try:
                    hdr = c.recv(64)
                    if len(hdr) >= 2 and hdr[0] == 5:
                        c.sendall(b"\\x05\\x00")
                finally:
                    c.close()

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def record(self, method):
                p = self.path.split("?")[0]
                with open("\(auditPath)", "a") as f: f.write(f"{method} {p}\\n")
                return p
            def do_GET(self):
                p = self.record("GET")
                if p == "/":
                    payload = {"rtt_ms": 12.3, "hops": [{"name": "h1", "secretHop": "\(secret)"}],
                               "secretBlock": {"\(dynKey)": "\(secret)"}}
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
            def do_POST(self):
                self.record("POST")
                self.send_response(500); self.end_headers()

        threading.Thread(target=run_socks, daemon=True).start()
        http.server.HTTPServer(("127.0.0.1", \(httpPort)), H).serve_forever()
        """
    }

    func seedAcceptanceStore(
        paths: ConfigPaths,
        plugin: LoadedPlugin,
        exePath: String
    ) throws -> UpgradeAcceptanceStore {
        let store = UpgradeAcceptanceStore(paths: paths)
        try store.saveReceipt(UpgradeAcceptanceReceipt(
            pluginId: plugin.manifest.id,
            candidatePath: exePath,
            candidateSHA256: try XCTUnwrap(UpgradeAcceptanceStore.fileSHA256Hex(atPath: exePath)),
            manifestSHA256: plugin.manifestSHA256,
            wireVersion: "8",
            versionHeader: "yamabiko test wire=8",
            l2WritesVerified: true
        ))
        return store
    }

    func makeRunningPidState(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        identity: ProcessIdentity
    ) -> RuntimePidState {
        RuntimePidState(
            instanceId: instance.id,
            state: .running,
            operationId: "op-handoff",
            generation: 1,
            owner: "app",
            pid: identity.pid,
            pgid: identity.pgid,
            sid: identity.sid,
            uid: identity.uid,
            executablePath: identity.executablePath,
            expectedExecutablePath: identity.executablePath,
            startTimeEpochUs: identity.startTimeEpochUs,
            logPath: "/tmp/p.log",
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: plugin.source,
            manifestSHA256: plugin.manifestSHA256,
            startedAtEpochSec: 1,
            launchId: "launch-handoff",
            pinnedConfigMode: "template",
            pinnedEndpointsResolved: true,
            pinnedMetricsEndpoint: nil,
            pinnedControlEndpoint: instance.controlEndpoint,
            executableSHA256: UpgradeAcceptanceStore.fileSHA256Hex(atPath: identity.executablePath)
        )
    }
}
