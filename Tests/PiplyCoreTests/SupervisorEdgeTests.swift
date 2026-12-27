import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class SupervisorEdgeTests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-edge-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testGracefulQuitHookAndDetachPolicyOnHostManagedSink() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)

        let pSSH = try FakeSOCKS5Fixture.allocateFreePort()
        let sshScript = root.appendingPathComponent("ssh-socks.py")
        try FakeSOCKS5Fixture.writeScript(at: sshScript, port: pSSH)
        let sshInst = InstanceDefinition(
            id: "ssh-d",
            name: "SSH Detach",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: pSSH),
            executableOverride: sshScript.path
        )
        try store.create(sshInst)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        let started = try sup.start(instanceId: "ssh-d")
        let pid = try XCTUnwrap(started.pid)
        defer { _ = kill(pid, SIGKILL) }
        XCTAssertEqual(sup.snapshot(instance: sshInst).observedState, .running)
        sup.shutdownAll(policy: .detach)
        var quitInvoked = false
        try sup.stop(instanceId: "ssh-d", timeoutSec: 2) { state in
            quitInvoked = true
            if let runningPid = state.pid { _ = kill(runningPid, SIGTERM) }
            return true
        }
        XCTAssertTrue(quitInvoked)
    }

    func testInspectionFailureReconcileCleanupAndBlindIdentityQuarantine() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)

        let pFail = try FakeSOCKS5Fixture.allocateFreePort()
        let sshScript = root.appendingPathComponent("ssh-fail.py")
        try FakeSOCKS5Fixture.writeScript(at: sshScript, port: pFail)
        try store.create(InstanceDefinition(
            id: "insp-fail",
            name: "Inspect Fail",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: pFail),
            executableOverride: sshScript.path
        ))
        let failSup = InstanceSupervisor(
            paths: paths,
            inspector: NilSocketMockInspector(),
            ownerTag: "app",
            readinessTimeoutOverrideSec: 0.25
        )
        XCTAssertThrowsError(try failSup.start(instanceId: "insp-fail")) { err in
            XCTAssertTrue("\(err)".contains("Unable to inspect listening sockets"))
        }

        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        let deadRec = makeRunningRecord(instanceId: "insp-fail", pid: 999_999, paths: paths)
        try AtomicFileWriter.writePrivate(JSONEncoder().encode(deadRec), to: paths.pidStateURL(for: "insp-fail"))
        try sup.reconcileOnStartup()
        XCTAssertNil(try sup.readPidState(instanceId: "insp-fail"))

        let liveSelfRec = makeRunningRecord(instanceId: "insp-fail", pid: getpid(), paths: paths)
        try AtomicFileWriter.writePrivate(JSONEncoder().encode(liveSelfRec), to: paths.pidStateURL(for: "insp-fail"))
        let blindSup = InstanceSupervisor(paths: paths, inspector: BlindIdentityMockInspector(), ownerTag: "app")
        XCTAssertThrowsError(try blindSup.stop(instanceId: "insp-fail")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .ambiguousTarget)
        }
        XCTAssertEqual(try blindSup.readPidState(instanceId: "insp-fail")?.state, .ambiguous)
    }

    func testSigkillEscalationEnvShebangAndShutdownQuitHook() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        // Trap SIGTERM so stop() exercises the SIGTERM -> SIGKILL escalation branch.
        let stubScript = root.appendingPathComponent("stubborn.py")
        try FakeSOCKS5Fixture.writeScript(at: stubScript, port: port)
        let raw = try String(contentsOf: stubScript, encoding: .utf8)
            .replacingOccurrences(of: "lambda *_: os._exit(0)", with: "signal.SIG_IGN")
        try Data(raw.utf8).write(to: stubScript)
        chmod(stubScript.path, 0o755)

        let inst = InstanceDefinition(
            id: "stub1",
            name: "Stubborn 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: port),
            executableOverride: stubScript.path
        )
        try store.create(inst)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        _ = try sup.start(instanceId: "stub1")
        try sup.stop(instanceId: "stub1", timeoutSec: 1)
        XCTAssertEqual(sup.snapshot(instance: inst).observedState, .stopped)

        // /usr/bin/env shebang helper & shutdownAll(policy: .stop) hook coverage.
        let envScript = root.appendingPathComponent("env-test.sh")
        try Data("#!/usr/bin/env bash\nexit 0\n".utf8).write(to: envScript)
        XCTAssertTrue(sup.allowedExecutablePaths(for: envScript.path).contains("/bin/bash"))
        let p2 = try FakeSOCKS5Fixture.allocateFreePort()
        let okScript = root.appendingPathComponent("ok-hook.py")
        try FakeSOCKS5Fixture.writeScript(at: okScript, port: p2)
        try store.create(InstanceDefinition(
            id: "hook1",
            name: "Hook 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: p2),
            executableOverride: okScript.path
        ))
        _ = try sup.start(instanceId: "hook1")
        sup.shutdownAll(policy: .stop) { _, state in
            if let pid = state.pid { _ = kill(pid, SIGTERM) }
            return true
        }
        XCTAssertEqual(sup.snapshot(instance: try XCTUnwrap(try store.get(id: "hook1"))).observedState, .stopped)
    }

    func testLaunchBuilderGuardsAndIPv6TemplateEndpoints() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let builder = InstanceLaunchBuilder(paths: paths, ownerTag: "cli")
        let sshPlugin = try PluginRegistry(paths: paths).loadPlugin(id: "ssh-socks")
        let reservedInst = InstanceDefinition(
            id: "res1",
            name: "Reserved",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["socks_port": "9999", "ssh_target": "host"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45901)
        )
        XCTAssertThrowsError(
            try builder.prepare(instance: reservedInst, plugin: sshPlugin, exePath: "/usr/bin/ssh", generation: 1)
        ) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .invalidArgs)
        }
        let yamabiko = try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")
        let tcpTpl = InstanceDefinition(
            id: "tpl-tcp",
            name: "TCP Template",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "::1", port: 45902),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: 45903))
        )
        let prep = try builder.prepare(instance: tcpTpl, plugin: yamabiko, exePath: "/usr/bin/true", generation: 1)
        XCTAssertEqual(prep.startingRecord.pinnedControlEndpoint, tcpTpl.controlEndpoint)
        if let rendered = prep.startingRecord.renderedConfigPath {
            try? FileManager.default.removeItem(atPath: rendered)
        }
    }

    func testPostExecIdentitySettlesFromParentImageAndRejectsMismatch() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let pre = ProcessIdentity(
            pid: 4242, pgid: 4242, sid: 4242, uid: 501, startTimeEpochUs: 1000, executablePath: "/usr/bin/xctest"
        )
        let target = ProcessIdentity(
            pid: 4242, pgid: 4242, sid: 4242, uid: 501, startTimeEpochUs: 1000, executablePath: "/bin/echo"
        )
        let trans = SequenceMockInspector(identities: [pre, target])
        let sup = InstanceSupervisor(paths: paths, inspector: trans, ownerTag: "app")
        let settled = try sup.verifyPostExecIdentity(pid: 4242, preIdentity: pre, expectedExecutable: "/bin/echo")
        XCTAssertEqual(settled.executablePath, "/bin/echo")
        XCTAssertTrue(settled.matchesProcessInstance(pre))
        XCTAssertFalse(settled.matchesStableIdentity(pre))

        let rogue = ProcessIdentity(
            pid: 4242, pgid: 4242, sid: 4242, uid: 501, startTimeEpochUs: 1000, executablePath: "/bin/cat"
        )
        let badSup = InstanceSupervisor(
            paths: paths,
            inspector: SequenceMockInspector(identities: [rogue]),
            ownerTag: "app"
        )
        XCTAssertThrowsError(
            try badSup.verifyPostExecIdentity(pid: 4242, preIdentity: pre, expectedExecutable: "/bin/echo")
        )
    }

    private func makeRunningRecord(instanceId: String, pid: Int32, paths: ConfigPaths) -> RuntimePidState {
        RuntimePidState(
            instanceId: instanceId,
            state: .running,
            operationId: "op-edge",
            generation: 1,
            owner: "app",
            pid: pid,
            pgid: getpgid(0),
            sid: getsid(0),
            uid: getuid(),
            executablePath: "/bin/self",
            expectedExecutablePath: "/bin/self",
            startTimeEpochUs: 123,
            logPath: paths.logFileURL(for: instanceId).path,
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: .builtIn,
            manifestSHA256: "abc",
            startedAtEpochSec: Date().timeIntervalSince1970 - 1
        )
    }
}

private struct NilSocketMockInspector: ProcessInspecting {
    private let real = DarwinProcessInspector()
    func liveIdentity(pid: Int32) -> ProcessIdentity? { real.liveIdentity(pid: pid) }
    func listeningSockets(pid: Int32) -> [ListeningSocketInfo] { [] }
    func inspectListeningSockets(pid: Int32) -> [ListeningSocketInfo]? { nil }
    func isListenerOwned(endpoint: HostPort, expectedPid: Int32) -> Bool { false }
    func hasEstablishedTCPPeer(pid: Int32, expectedTuple: EstablishedTCPTuple) -> Bool { false }
    func reversedPeerTCPTuple(clientFd: Int32) -> EstablishedTCPTuple? { nil }
    func unixPeerCredentials(fd: Int32) -> UnixPeerCredentials? { nil }
}

private final class SequenceMockInspector: ProcessInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var identities: [ProcessIdentity]
    init(identities: [ProcessIdentity]) { self.identities = identities }
    func liveIdentity(pid: Int32) -> ProcessIdentity? {
        lock.lock(); defer { lock.unlock() }
        return identities.count > 1 ? identities.removeFirst() : identities.first
    }
    func listeningSockets(pid: Int32) -> [ListeningSocketInfo] { [] }
    func isListenerOwned(endpoint: HostPort, expectedPid: Int32) -> Bool { false }
    func hasEstablishedTCPPeer(pid: Int32, expectedTuple: EstablishedTCPTuple) -> Bool { false }
    func reversedPeerTCPTuple(clientFd: Int32) -> EstablishedTCPTuple? { nil }
    func unixPeerCredentials(fd: Int32) -> UnixPeerCredentials? { nil }
}

private struct BlindIdentityMockInspector: ProcessInspecting {
    func liveIdentity(pid: Int32) -> ProcessIdentity? { nil }
    func listeningSockets(pid: Int32) -> [ListeningSocketInfo] { [] }
    func isListenerOwned(endpoint: HostPort, expectedPid: Int32) -> Bool { false }
    func hasEstablishedTCPPeer(pid: Int32, expectedTuple: EstablishedTCPTuple) -> Bool { false }
    func reversedPeerTCPTuple(clientFd: Int32) -> EstablishedTCPTuple? { nil }
    func unixPeerCredentials(fd: Int32) -> UnixPeerCredentials? { nil }
}
