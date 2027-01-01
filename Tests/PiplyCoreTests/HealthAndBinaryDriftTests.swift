import Darwin
import Foundation
@testable import PiplyCore
import XCTest

private final class MockHealthBox: @unchecked Sendable {
    var now: Double = 1000
    var probeHealthy = false
    var probeCount = 0
    var restartCount = 0
    var failRestart = false
}

private struct MonitorHarness {
    let instance: InstanceDefinition
    let supervisor: InstanceSupervisor
    let monitor: HealthMonitor
    let box: MockHealthBox
}

final class HealthAndBinaryDriftTests: XCTestCase {
    private var tempRoot: URL?
    private var root: URL { tempRoot ?? URL(fileURLWithPath: "/tmp") }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-hc-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            let paths = try? ConfigPaths.resolve(explicitRoot: tempRoot.path, env: ["PIPLY_TEST_MODE": "1"])
            if let paths {
                let sup = InstanceSupervisor(paths: paths, ownerTag: "test", enableAutoRetry: false)
                _ = sup.shutdownAll(policy: .stop)
            }
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testHealthCheckConfigValidation() throws {
        let valid = HealthCheckConfig(
            enabled: true,
            target: HostPort(host: "127.0.0.1", port: 80),
            httpPath: "/generate_204",
            intervalSec: 60,
            timeoutMs: 5000,
            failureThreshold: 3
        )
        XCTAssertNoThrow(try valid.validate())
        var badPath = valid; badPath.httpPath = "no-slash"
        XCTAssertThrowsError(try badPath.validate())
        var crlf = valid; crlf.httpPath = "/ok\r\nX: 1"
        XCTAssertThrowsError(try crlf.validate())
        var badInt = valid; badInt.intervalSec = 2
        XCTAssertThrowsError(try badInt.validate())
        var badTimeout = valid; badTimeout.timeoutMs = 100
        XCTAssertThrowsError(try badTimeout.validate())
        var badFails = valid; badFails.failureThreshold = 0
        XCTAssertThrowsError(try badFails.validate())
    }

    func testSOCKS5VerifierHTTPProbe204AndErrorStatus() throws {
        let httpPort = try FakeSOCKS5Fixture.allocateFreePort()
        let socksPort = try FakeSOCKS5Fixture.allocateFreePort()
        let serverScript = root.appendingPathComponent("socks_http_bridge.py")
        try writeBridgeScript(at: serverScript, httpPort: httpPort, socksPort: socksPort)
        let proc = Process()
        proc.executableURL = serverScript
        try proc.run()
        defer { kill(proc.processIdentifier, SIGTERM); proc.waitUntilExit() }
        try waitListening(port: socksPort)

        let verifier = SOCKS5Verifier(ownershipChecker: DarwinProcessInspector())
        let ep = HostPort(host: "127.0.0.1", port: socksPort)
        let target = HostPort(host: "127.0.0.1", port: httpPort)

        let okRep = verifier.probe(
            endpoint: ep,
            expectedPid: proc.processIdentifier,
            options: SOCKS5ProbeOptions(timeoutMs: 3000, connectTarget: target, httpPath: "/generate_204")
        )
        XCTAssertTrue(okRep.isHealthy)
        XCTAssertEqual(okRep.roundTrip.detail, "HTTP 204")
        XCTAssertNotNil(okRep.primaryLatencyMs)
        XCTAssertNil(okRep.failureSummary)

        let fail503 = verifier.probe(
            endpoint: ep,
            expectedPid: proc.processIdentifier,
            options: SOCKS5ProbeOptions(timeoutMs: 3000, connectTarget: target, httpPath: "/fail503")
        )
        XCTAssertFalse(fail503.isHealthy)
        XCTAssertTrue(fail503.failureSummary?.contains("HTTP 503") == true)

        let badResp = verifier.probe(
            endpoint: ep,
            expectedPid: proc.processIdentifier,
            options: SOCKS5ProbeOptions(timeoutMs: 3000, connectTarget: target, httpPath: "/garbage")
        )
        XCTAssertFalse(badResp.isHealthy)
        XCTAssertTrue(badResp.failureSummary?.contains("invalid HTTP") == true)
    }

    func testHealthMonitorBackoffSelfHealOfflineAndWakeRecovery() throws {
        let harness = try makeMonitorHarness()
        let inst = harness.instance
        let sup = harness.supervisor
        let monitor = harness.monitor
        let box = harness.box

        monitor.sweepSync()
        XCTAssertEqual(sup.snapshot(instance: inst).health, .degraded)
        XCTAssertEqual(sup.snapshot(instance: inst).consecutiveFailures, 1)
        XCTAssertEqual(box.restartCount, 0)

        box.now += 60
        monitor.sweepSync()
        XCTAssertEqual(sup.snapshot(instance: inst).consecutiveFailures, 2)
        XCTAssertEqual(box.restartCount, 0)

        box.now += 60
        monitor.sweepSync()
        XCTAssertEqual(box.restartCount, 1)
        XCTAssertEqual(sup.healthState(for: "hc1")?.nextHealAllowedAtEpochSec, box.now + 15)

        box.now += 5
        monitor.sweepSync(forceImmediate: true)
        XCTAssertEqual(box.restartCount, 1)

        box.now += 20
        monitor.sweepSync(forceImmediate: true)
        XCTAssertEqual(box.restartCount, 2)
        XCTAssertEqual(sup.healthState(for: "hc1")?.nextHealAllowedAtEpochSec, box.now + 60)

        let beforeOff = box.probeCount
        monitor.setNetworkOnline(false)
        box.now += 120
        monitor.sweepSync(forceImmediate: true)
        XCTAssertEqual(box.probeCount, beforeOff)

        monitor.setNetworkOnline(true)
        box.failRestart = true
        box.now += 120
        monitor.sweepSync(forceImmediate: true)
        XCTAssertTrue(sup.healthState(for: "hc1")?.lastError?.contains("self-heal restart failed") == true)

        box.failRestart = false
        box.probeHealthy = true
        box.now += 120
        monitor.sweepSync()
        XCTAssertEqual(sup.snapshot(instance: inst).health, .healthy)
        XCTAssertEqual(sup.snapshot(instance: inst).latencyMs, 42)
        XCTAssertNil(sup.snapshot(instance: inst).lastError)

        _ = monitor.checkInstanceNow(inst)
        monitor.start()
        monitor.triggerImmediateSweep(delaySec: 60.0)
        monitor.stop()
    }

    func testDiskBinaryDriftDetectionAndCLIWorkflow() throws {
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        let socksPort = try FakeSOCKS5Fixture.allocateFreePort()
        let script = root.appendingPathComponent("drift-runner.py")
        try FakeSOCKS5Fixture.writeScript(at: script, port: socksPort)
        let add = CLIRouter.execute(
            arguments: [
                "add", "--id", "d1", "--name", "D1", "--plugin", "ssh-socks",
                "--config-mode", "none", "--socks", "127.0.0.1:\(socksPort)",
                "--arg", "ssh_target=u@h", "--executable", script.path, "--json"
            ],
            environment: env
        )
        XCTAssertEqual(add.exitCode, 0)
        try assertHealthCheckCLIFlags(env: env)
        XCTAssertEqual(CLIRouter.execute(arguments: ["start", "d1", "--json"], environment: env).exitCode, 0)

        let st1 = CLIRouter.execute(arguments: ["status", "--json"], environment: env)
        XCTAssertTrue(st1.stdout.contains("\"binaryOutdated\":false"))
        XCTAssertTrue(st1.stdout.contains("\"command\":\"status\""))

        let replaced = root.appendingPathComponent("drift-runner.tmp.py")
        try FakeSOCKS5Fixture.writeScript(at: replaced, port: socksPort, extraLogLine: "v2-marker")
        _ = try FileManager.default.replaceItemAt(script, withItemAt: replaced)

        XCTAssertTrue(CLIRouter.execute(arguments: ["status", "--json"], environment: env)
            .stdout.contains("\"binaryOutdated\":true"))
        XCTAssertTrue(CLIRouter.execute(arguments: ["status"], environment: env).stdout.contains("[outdated]"))

        let r1 = CLIRouter.execute(arguments: ["restart", "d1", "--wait-probe", "--json"], environment: env)
        XCTAssertEqual(r1.exitCode, 0)
        XCTAssertTrue(r1.stdout.contains("\"probe\""))
        XCTAssertTrue(CLIRouter.execute(arguments: ["status", "--json"], environment: env)
            .stdout.contains("\"binaryOutdated\":false"))

        try assertBatchCheckLogsAndSkill(env: env)
        XCTAssertEqual(CLIRouter.execute(arguments: ["stop", "d1", "--json"], environment: env).exitCode, 0)
    }

    func testHealthMonitorDefaultRunnersAndModelRoundTrips() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let socksPort = try FakeSOCKS5Fixture.allocateFreePort()
        let script = root.appendingPathComponent("def-runner.py")
        try FakeSOCKS5Fixture.writeScript(at: script, port: socksPort)
        let store = InstanceStore(paths: paths)
        let hc = HealthCheckConfig(
            enabled: true,
            target: HostPort(host: "127.0.0.1", port: socksPort),
            httpPath: nil,
            intervalSec: 5,
            timeoutMs: 1500,
            failureThreshold: 2
        )
        let inst = InstanceDefinition(
            id: "def1",
            name: "Def1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "u@h"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: socksPort),
            executableOverride: script.path,
            healthCheck: hc
        )
        try store.create(inst)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app", enableAutoRetry: false)
        _ = try sup.start(instanceId: "def1")

        let defaultMonitor = HealthMonitor(supervisor: sup, instanceStore: store, tickIntervalSec: 1.0)
        _ = defaultMonitor.checkInstanceNow(inst, overrideOptions: SOCKS5ProbeOptions(timeoutMs: 1500))
        _ = defaultMonitor.checkInstanceNow(inst)
        defaultMonitor.start()
        defaultMonitor.triggerImmediateSweep(delaySec: 0.02)
        Thread.sleep(forTimeInterval: 0.2)
        defaultMonitor.stop()

        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        XCTAssertEqual(CLIRouter.execute(arguments: ["restart", "def1", "--wait-probe"], environment: env).exitCode, 1)
        let jsonDec = JSONDecoder()
        let jsonEnc = JSONEncoder()
        let hcRT = try jsonDec.decode(HealthCheckConfig.self, from: jsonEnc.encode(hc))
        XCTAssertEqual(hcRT, hc)
        let hs = InstanceHealthState(status: .degraded, latencyMs: 12, consecutiveFailures: 1, lastError: "err")
        let hsRT = try jsonDec.decode(InstanceHealthState.self, from: jsonEnc.encode(hs))
        XCTAssertEqual(hsRT, hs)
        XCTAssertEqual(HealthHealBackoff(stepsSec: []).delay(forAttemptIndex: 9), 900)
        let snap = sup.snapshot(instance: inst)
        let diag = DiagnosticInstanceSnapshot(from: snap)
        let diagRT = try jsonDec.decode(DiagnosticInstanceSnapshot.self, from: jsonEnc.encode(diag))
        XCTAssertEqual(diagRT, diag)
    }
}

private extension HealthAndBinaryDriftTests {
    func assertHealthCheckCLIFlags(env: [String: String]) throws {
        let missingTarget = CLIRouter.execute(
            arguments: ["set", "d1", "--health-interval", "30"],
            environment: env
        )
        XCTAssertEqual(missingTarget.exitCode, 2)
        let setDefaults = CLIRouter.execute(
            arguments: ["set", "d1", "--health-target", "127.0.0.1:80", "--json"],
            environment: env
        )
        XCTAssertEqual(setDefaults.exitCode, 0)
        let setHC = CLIRouter.execute(
            arguments: [
                "set", "d1", "--health-target", "127.0.0.1:80", "--health-http-path", "/generate_204",
                "--health-interval", "60", "--health-timeout", "3000", "--health-failures", "3", "--json"
            ],
            environment: env
        )
        XCTAssertEqual(setHC.exitCode, 0)
        XCTAssertTrue(setHC.stdout.contains("/generate_204"))
        let disable = CLIRouter.execute(
            arguments: ["set", "d1", "--disable-health-check", "--json"],
            environment: env
        )
        XCTAssertEqual(disable.exitCode, 0)
    }

    func assertBatchCheckLogsAndSkill(env: [String: String]) throws {
        let batchWait = CLIRouter.execute(
            arguments: ["restart", "--all", "--wait-probe", "--json"],
            environment: env
        )
        XCTAssertEqual(batchWait.exitCode, 0)
        let batchPlain = CLIRouter.execute(arguments: ["restart", "--all"], environment: env)
        XCTAssertEqual(batchPlain.exitCode, 0)
        let chk = CLIRouter.execute(arguments: ["check", "d1", "--json"], environment: env)
        XCTAssertEqual(chk.exitCode, 0)
        XCTAssertTrue(chk.stdout.contains("\"command\":\"check\""))
        let logs = CLIRouter.execute(
            arguments: ["logs", "d1", "--tail", "10", "--json"],
            environment: env
        )
        XCTAssertEqual(logs.exitCode, 0)
        let skill = CLIRouter.execute(arguments: ["--skill"], environment: env)
        XCTAssertEqual(skill.exitCode, 0)
        XCTAssertTrue(skill.stdout.contains("piply status --json"))
        XCTAssertTrue(skill.stdout.contains("binaryOutdated"))
        XCTAssertTrue(skill.stdout.contains("--wait-probe"))
    }

    func makeMonitorHarness() throws -> MonitorHarness {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let socksPort = try FakeSOCKS5Fixture.allocateFreePort()
        let script = root.appendingPathComponent("hc-runner.py")
        try FakeSOCKS5Fixture.writeScript(at: script, port: socksPort)
        let store = InstanceStore(paths: paths)
        let hc = HealthCheckConfig(
            enabled: true,
            target: HostPort(host: "127.0.0.1", port: 80),
            httpPath: "/generate_204",
            intervalSec: 60,
            timeoutMs: 2000,
            failureThreshold: 3
        )
        let inst = InstanceDefinition(
            id: "hc1",
            name: "HC1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "u@h"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: socksPort),
            executableOverride: script.path,
            healthCheck: hc
        )
        try store.create(inst)
        let box = MockHealthBox()
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app", clock: { box.now }, enableAutoRetry: false)
        _ = try sup.start(instanceId: "hc1")
        let monitor = HealthMonitor(
            supervisor: sup,
            instanceStore: store,
            probeRunner: { def, _, _ in Self.fakeProbe(def: def, healthy: box.probeHealthy, count: &box.probeCount) },
            restartRunner: { _ in
                box.restartCount += 1
                if box.failRestart { throw PiplyError(code: .runtimeError, message: "simulated restart error") }
            },
            backoff: HealthHealBackoff(stepsSec: [15, 60, 300, 900]),
            clock: { box.now },
            tickIntervalSec: 60.0,
            wakeRetryPauseSec: 0.0
        )
        return MonitorHarness(instance: inst, supervisor: sup, monitor: monitor, box: box)
    }

    static func fakeProbe(def: InstanceDefinition, healthy: Bool, count: inout Int) -> SOCKS5ProbeReport {
        count += 1
        let okStage = SOCKS5StageResult(status: .ok, latencyMs: 1)
        if healthy {
            return SOCKS5ProbeReport(
                endpoint: def.socksEndpoint.displayString,
                listenerOwnership: okStage,
                greeting: okStage,
                subnegotiation: .skipped(),
                connect: SOCKS5StageResult(status: .ok, latencyMs: 10),
                roundTrip: SOCKS5StageResult(status: .ok, latencyMs: 42, detail: "HTTP 204"),
                selectedMethod: 0,
                boundAddress: "127.0.0.1:80"
            )
        }
        return SOCKS5ProbeReport(
            endpoint: def.socksEndpoint.displayString,
            listenerOwnership: okStage,
            greeting: okStage,
            subnegotiation: .skipped(),
            connect: SOCKS5StageResult(status: .failed, latencyMs: 2000, detail: "timeout"),
            roundTrip: .skipped("connect failed"),
            selectedMethod: 0,
            boundAddress: nil
        )
    }

    func writeBridgeScript(at url: URL, httpPort: Int, socksPort: Int) throws {
        let lines = bridgeHTTPLines(httpPort: httpPort) + bridgeSOCKSLines(socksPort: socksPort)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        chmod(url.path, 0o755)
    }

    func bridgeHTTPLines(httpPort: Int) -> [String] {
        [
            "#!\(FakeSOCKS5Fixture.leafPython)",
            "import signal, socket, struct, sys, threading",
            "signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))",
            "h = socket.socket(socket.AF_INET, socket.SOCK_STREAM)",
            "h.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)",
            "h.bind(('127.0.0.1', \(httpPort))); h.listen(8)",
            "def serve_h():",
            "    while True:",
            "        c, _ = h.accept()",
            "        try:",
            "            r = c.recv(1024).decode('utf-8', 'ignore')",
            "            if 'GET /generate_204 ' in r: c.sendall(b'HTTP/1.1 204 No Content\\r\\n\\r\\n')",
            "            elif 'GET /fail503 ' in r: c.sendall(b'HTTP/1.1 503 Unavailable\\r\\n\\r\\n')",
            "            else: c.sendall(b'GARBAGE\\r\\n')",
            "        finally: c.close()",
            "threading.Thread(target=serve_h, daemon=True).start()"
        ]
    }

    func bridgeSOCKSLines(socksPort: Int) -> [String] {
        [
            "s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)",
            "s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)",
            "s.bind(('127.0.0.1', \(socksPort))); s.listen(8)",
            "def pipe(a, b):",
            "    try:",
            "        while True:",
            "            d = a.recv(4096)",
            "            if not d: break",
            "            b.sendall(d)",
            "    except Exception: pass",
            "    finally:",
            "        for x in (a, b):",
            "            try: x.close()",
            "            except Exception: pass",
            "def handle(c):",
            "    try:",
            "        g = c.recv(32)",
            "        if len(g) < 2 or g[0] != 5: return",
            "        c.sendall(b'\\x05\\x00')",
            "        hdr = c.recv(4)",
            "        if len(hdr) < 4 or hdr[1] != 1: return",
            "        atyp = hdr[3]",
            "        host = socket.inet_ntoa(c.recv(4)) if atyp == 1 else c.recv(c.recv(1)[0]).decode()",
            "        port = struct.unpack('!H', c.recv(2))[0]",
            "        up = socket.create_connection((host, port), timeout=3)",
            "        c.sendall(b'\\x05\\x00\\x00\\x01' + socket.inet_aton('127.0.0.1') + struct.pack('!H', port))",
            "        t1 = threading.Thread(target=pipe, args=(c, up), daemon=True)",
            "        t2 = threading.Thread(target=pipe, args=(up, c), daemon=True)",
            "        t1.start(); t2.start(); t1.join(); t2.join()",
            "    except Exception: c.close()",
            "while True:",
            "    c, _ = s.accept()",
            "    threading.Thread(target=handle, args=(c,), daemon=True).start()"
        ]
    }

    func waitListening(port: Int) throws {
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if let fd = try? SocketIO.connectTCP(
                endpoint: HostPort(host: "127.0.0.1", port: port),
                deadline: Date().addingTimeInterval(0.2)
            ) {
                close(fd)
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTFail("Timed out waiting for listener on 127.0.0.1:\(port)")
    }
}
