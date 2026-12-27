import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class SupervisorLifecycleTests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-sup-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testSupervisorStartAdoptStopAndDetachLifecycle() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let socksPort = try FakeSOCKS5Fixture.allocateFreePort()
        let ancPort = try FakeSOCKS5Fixture.allocateFreePort()
        let script = root.appendingPathComponent("fake-yamabiko.py")
        // Ancillary port opens immediately; SOCKS5 opens 120ms later (verifies P1-01 delayed & ancillary-first).
        try FakeSOCKS5Fixture.writeScript(
            at: script,
            port: socksPort,
            delayMs: 120,
            ancillaryPort: ancPort,
            extraLogLine: "yamabiko: the exit takes streams"
        )
        let cfg = root.appendingPathComponent("node1.toml")
        try AtomicFileWriter.writePrivate(Data("socks-listen = \"127.0.0.1:\(socksPort)\"\n".utf8), to: cfg)

        let store = InstanceStore(paths: paths)
        let inst = InstanceDefinition(
            id: "node1",
            name: "Node 1",
            pluginId: "yamabiko",
            configSource: .externalConfig(ExternalConfigSource(path: cfg.path)),
            socksEndpoint: HostPort(host: "127.0.0.1", port: socksPort),
            bindPolicy: .loopbackOnly,
            executableOverride: script.path
        )
        try store.create(inst)

        let sup1 = InstanceSupervisor(paths: paths, ownerTag: "cli")
        let started = try sup1.start(instanceId: "node1")
        XCTAssertEqual(started.state, .running)
        let childPid = try XCTUnwrap(started.pid)
        defer { _ = kill(childPid, SIGKILL) }

        sup1.shutdownAll(policy: .detach)
        let sup2 = InstanceSupervisor(paths: paths, ownerTag: "app")
        try sup2.reconcileOnStartup()
        Thread.sleep(forTimeInterval: 0.1)
        let snap = sup2.snapshot(instance: inst)
        XCTAssertEqual(snap.observedState, .running)
        XCTAssertEqual(snap.recordState, .running)
        XCTAssertEqual(snap.pid, childPid)
        XCTAssertEqual(snap.logSignal?.badge, "Streams")

        try sup2.stop(instanceId: "node1", timeoutSec: 2)
        XCTAssertEqual(sup2.snapshot(instance: inst).observedState, .stopped)
    }

    func testSupervisorTemplateRenderRestartStopAndRemove() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let socksPort = try FakeSOCKS5Fixture.allocateFreePort()
        let metricsPort = try FakeSOCKS5Fixture.allocateFreePort()
        let script = root.appendingPathComponent("tpl-socks.py")
        try FakeSOCKS5Fixture.writeScript(at: script, port: socksPort)

        let store = InstanceStore(paths: paths)
        let inst = InstanceDefinition(
            id: "tpl1",
            name: "Template 1",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: socksPort),
            metricsEndpoint: HostPort(host: "127.0.0.1", port: metricsPort),
            controlEndpoint: .unixSocket(root.appendingPathComponent("c.sock").path),
            bindPolicy: .loopbackOnly,
            executableOverride: script.path
        )
        try store.create(inst)

        let observer = ObserverCounter()
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        sup.setRuntimeObserver { observer.increment() }

        let rec = try sup.start(instanceId: "tpl1")
        let renderedPath = try XCTUnwrap(rec.renderedConfigPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: renderedPath))
        XCTAssertEqual(try sup.start(instanceId: "tpl1").pid, rec.pid)

        let restarted = try sup.restart(instanceId: "tpl1", timeoutSec: 2)
        XCTAssertEqual(restarted.generation, 2)
        let removed = try sup.stopAndRemove(instanceId: "tpl1", timeoutSec: 2)
        XCTAssertEqual(removed.id, "tpl1")
        XCTAssertNil(try store.get(id: "tpl1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: renderedPath))
        XCTAssertGreaterThanOrEqual(observer.value, 3)
    }

    func testSupervisorRejectsEarlyExitMissingListenerAndWildcardBind() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)

        // 1. Early exit must fail start() and clean up record (P1-01).
        let fastPort = try FakeSOCKS5Fixture.allocateFreePort()
        try store.create(InstanceDefinition(
            id: "early1",
            name: "Early 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: fastPort),
            executableOverride: "/usr/bin/true"
        ))
        let fastSup = InstanceSupervisor(paths: paths, ownerTag: "app", readinessTimeoutOverrideSec: 0.6)
        XCTAssertThrowsError(try fastSup.start(instanceId: "early1")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .runtimeError)
        }
        XCTAssertNil(try fastSup.readPidState(instanceId: "early1"))

        // 2. Missing SOCKS listener times out and rolls back live process (P1-01/P1-02).
        let quietPort = try FakeSOCKS5Fixture.allocateFreePort()
        let sleepScript = root.appendingPathComponent("no-listen.sh")
        try Data("#!/bin/bash\nsleep 20\n".utf8).write(to: sleepScript)
        chmod(sleepScript.path, 0o755)
        try store.create(InstanceDefinition(
            id: "nolisten",
            name: "No Listen",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: quietPort),
            executableOverride: sleepScript.path
        ))
        XCTAssertThrowsError(try fastSup.start(instanceId: "nolisten")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .runtimeError)
        }
        XCTAssertNil(try fastSup.readPidState(instanceId: "nolisten"))

        // 3. Forbidden wildcard bind fails closed immediately and kills child.
        try store.create(InstanceDefinition(
            id: "wild1",
            name: "Wild 1",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45815),
            bindPolicy: .loopbackOnly,
            executableOverride: sleepScript.path
        ))
        let wildSup = InstanceSupervisor(paths: paths, inspector: WildcardMockInspector(), ownerTag: "app")
        XCTAssertThrowsError(try wildSup.start(instanceId: "wild1")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .forbiddenBind)
        }
        XCTAssertNil(try wildSup.readPidState(instanceId: "wild1"))
    }

    func testSupervisorAutoStartBackoffRetryAndDeterministicExclusion() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let pAuto = try FakeSOCKS5Fixture.allocateFreePort()
        let autoScript = root.appendingPathComponent("auto-socks.py")
        try FakeSOCKS5Fixture.writeScript(at: autoScript, port: pAuto, exitAfterMs: 180, exitCode: 1)

        try store.create(InstanceDefinition(
            id: "auto1",
            name: "Auto 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: pAuto),
            autoStart: true,
            executableOverride: autoScript.path
        ))
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        sup.startAutoStartInstances()
        let inst = try XCTUnwrap(try store.get(id: "auto1"))
        XCTAssertEqual(sup.snapshot(instance: inst).observedState, .running)

        // Wait until reaper callback classifies retryable exit 1 and schedules backoff.
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && sup.snapshot(instance: inst).observedState != .backoff {
            Thread.sleep(forTimeInterval: 0.03)
        }
        XCTAssertEqual(sup.snapshot(instance: inst).observedState, .backoff)
        sup.shutdownAll(policy: .stop)
        XCTAssertEqual(sup.snapshot(instance: inst).observedState, .stopped)

        // Non-retryable exit code 255 for ssh-socks must NOT enter backoff.
        let pDet = try FakeSOCKS5Fixture.allocateFreePort()
        let detScript = root.appendingPathComponent("det-socks.py")
        try FakeSOCKS5Fixture.writeScript(at: detScript, port: pDet, exitAfterMs: 150, exitCode: 255)
        try store.create(InstanceDefinition(
            id: "det1",
            name: "Det 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: pDet),
            executableOverride: detScript.path
        ))
        let sup2 = InstanceSupervisor(paths: paths, ownerTag: "app")
        _ = try sup2.start(instanceId: "det1")
        let detInst = try XCTUnwrap(try store.get(id: "det1"))
        let detDeadline = Date().addingTimeInterval(2.0)
        while Date() < detDeadline && sup2.snapshot(instance: detInst).observedState == .running {
            Thread.sleep(forTimeInterval: 0.03)
        }
        XCTAssertEqual(sup2.snapshot(instance: detInst).observedState, .stopped)
        sup2.shutdownAll(policy: .stop)
    }

    func testSupervisorRejectsBadConfigModePendingExecAndQuarantinesStaleStarting() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let looseCfg = root.appendingPathComponent("loose.toml")
        try Data("socks-listen = \"127.0.0.1:45811\"\n".utf8).write(to: looseCfg)
        chmod(looseCfg.path, 0o444)

        let inst = InstanceDefinition(
            id: "badperm",
            name: "Bad Perm",
            pluginId: "yamabiko",
            configSource: .externalConfig(ExternalConfigSource(path: looseCfg.path)),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45811),
            executableOverride: "/usr/bin/true"
        )
        try store.create(inst)
        let sup = InstanceSupervisor(paths: paths)
        XCTAssertThrowsError(try sup.start(instanceId: "badperm")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .permissionDenied)
        }

        // Fresh pendingExec keeps recordState == .pendingExec distinct in snapshot (P1-01).
        let pendingRec = makePlaceholder(instanceId: "badperm", state: .pendingExec, ageSec: 0, paths: paths)
        try AtomicFileWriter.writePrivate(JSONEncoder().encode(pendingRec), to: paths.pidStateURL(for: "badperm"))
        let pendingSnap = sup.snapshot(instance: inst)
        XCTAssertEqual(pendingSnap.observedState, .starting)
        XCTAssertEqual(pendingSnap.recordState, .pendingExec)

        // Stale pendingExec placeholder (>5s old) gets quarantined to ambiguous on startup reconciliation.
        let stale = makePlaceholder(instanceId: "badperm", state: .pendingExec, ageSec: 30, paths: paths)
        try AtomicFileWriter.writePrivate(JSONEncoder().encode(stale), to: paths.pidStateURL(for: "badperm"))
        try sup.reconcileOnStartup()
        XCTAssertEqual(sup.snapshot(instance: inst).observedState, .ambiguous)
        XCTAssertThrowsError(try sup.start(instanceId: "badperm")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .ambiguousTarget)
        }
        XCTAssertThrowsError(try sup.stop(instanceId: "badperm")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .ambiguousTarget)
        }
    }

    func testChildReaperDirectExitAndAdoptedExitCallbacks() throws {
        let reaper = ChildReaper()
        let spawner = GatedSpawner()
        let inspector = DarwinProcessInspector()
        let logURL = root.appendingPathComponent("reap.log")

        let directDone = expectation(description: "direct child exited")
        let pending = try spawner.begin(request: GatedSpawnRequest(
            executablePath: "/usr/bin/true",
            arguments: ["/usr/bin/true"],
            workingDirectory: root.path,
            environment: ["PATH": "/usr/bin:/bin"],
            logPath: logURL.path,
            discardStdio: true
        ))
        try spawner.commit(pending: pending)
        let ident = inspector.liveIdentity(pid: pending.pid) ?? ProcessIdentity(
            pid: pending.pid,
            pgid: pending.pid,
            sid: pending.pid,
            uid: getuid(),
            startTimeEpochUs: 1,
            executablePath: "/usr/bin/true"
        )
        reaper.watchDirectChild(instanceId: "d1", generation: 1, identity: ident) { _, _, _, _ in
            directDone.fulfill()
        }
        wait(for: [directDone], timeout: 2.0)

        let adoptedDone = expectation(description: "adopted child exited")
        let pending2 = try spawner.begin(request: GatedSpawnRequest(
            executablePath: "/bin/sleep",
            arguments: ["/bin/sleep", "5"],
            workingDirectory: root.path,
            environment: ["PATH": "/usr/bin:/bin"],
            logPath: logURL.path,
            discardStdio: true
        ))
        try spawner.commit(pending: pending2)
        let ident2 = try XCTUnwrap(inspector.liveIdentity(pid: pending2.pid))
        reaper.watchAdoptedProcess(instanceId: "a1", generation: 1, identity: ident2) { _, _, _, kind in
            XCTAssertEqual(kind, .adoptedExitedUnknownStatus)
            adoptedDone.fulfill()
        }
        _ = kill(pending2.pid, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(pending2.pid, &status, 0)
        wait(for: [adoptedDone], timeout: 2.0)
        reaper.cancelAll()
    }

    func testPortConflictIPv6CrossRoleStoresAndSingleCorruptBackup() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")

        let (srvFd, port6) = try openLoopbackIPv6Listener()
        defer { close(srvFd) }
        let clientFd = try SocketIO.connectTCP(
            endpoint: HostPort(host: "::1", port: port6),
            deadline: Date().addingTimeInterval(2)
        )
        defer { close(clientFd) }
        let accepted = accept(srvFd, nil, nil)
        XCTAssertGreaterThanOrEqual(accepted, 0)
        defer { close(accepted) }

        let inspector = DarwinProcessInspector()
        let reversed = try XCTUnwrap(inspector.reversedPeerTCPTuple(clientFd: clientFd))
        XCTAssertEqual(reversed.family, AF_INET6)
        XCTAssertTrue(inspector.hasEstablishedTCPPeer(pid: getpid(), expectedTuple: reversed))
        XCTAssertTrue(inspector.isListenerOwned(endpoint: HostPort(host: "::1", port: port6), expectedPid: getpid()))

        let conflictInst = InstanceDefinition(
            id: "conf1",
            name: "Conflict 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "::1", port: port6),
            executableOverride: "/usr/bin/true"
        )
        try store.create(conflictInst)
        XCTAssertEqual(sup.snapshot(instance: conflictInst).observedState, .stopped)
        XCTAssertThrowsError(try sup.start(instanceId: "conf1")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .portConflict)
        }
        try assertStoreGuardsAndSingleCorruptBackup(paths: paths, store: store, usedPort: port6)
    }
}

private extension SupervisorLifecycleTests {
    func makePlaceholder(
        instanceId: String,
        state: PidRecordState,
        ageSec: Double,
        paths: ConfigPaths
    ) -> RuntimePidState {
        RuntimePidState(
            instanceId: instanceId,
            state: state,
            operationId: "op1",
            generation: 1,
            owner: "cli",
            pid: nil,
            pgid: nil,
            sid: nil,
            uid: nil,
            executablePath: nil,
            expectedExecutablePath: "/usr/bin/true",
            startTimeEpochUs: nil,
            logPath: paths.logFileURL(for: instanceId).path,
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: .builtIn,
            manifestSHA256: "abc",
            startedAtEpochSec: Date().timeIntervalSince1970 - ageSec
        )
    }

    func assertStoreGuardsAndSingleCorruptBackup(
        paths: ConfigPaths,
        store: InstanceStore,
        usedPort: Int
    ) throws {
        let crossRole = InstanceDefinition(
            id: "cross1",
            name: "Cross 1",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45899),
            metricsEndpoint: HostPort(host: "127.0.0.1", port: usedPort)
        )
        XCTAssertThrowsError(try store.create(crossRole)) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .portConflict)
        }
        _ = try store.modify(id: "conf1") { $0.name = "Renamed Conflict" }
        XCTAssertEqual(try store.get(id: "conf1")?.name, "Renamed Conflict")
        let staleExpected = InstanceDefinition(
            id: "conf1",
            name: "Old Name",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "::1", port: usedPort)
        )
        XCTAssertThrowsError(
            try store.setDesiredState(id: "conf1", state: .running, expectedLaunchMatch: staleExpected)
        ) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .requestConflict)
        }
        let cfgStore = ConfigStore(paths: paths)
        _ = try cfgStore.modify { $0.probeTimeoutMs = 4200 }
        XCTAssertEqual(try cfgStore.load().probeTimeoutMs, 4200)

        try Data("{corrupt".utf8).write(to: paths.configFileURL)
        XCTAssertThrowsError(try cfgStore.load())
        XCTAssertThrowsError(try cfgStore.load())
        let backups = (try? FileManager.default.contentsOfDirectory(atPath: paths.rootURL.path))?
            .filter { $0.contains("config.json.corrupt-") } ?? []
        XCTAssertEqual(backups.count, 1)
    }

    func openLoopbackIPv6Listener() throws -> (Int32, Int) {
        let srvFd = socket(AF_INET6, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(srvFd, 0)
        var addr6 = sockaddr_in6()
        addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr6.sin6_family = sa_family_t(AF_INET6)
        addr6.sin6_port = 0
        _ = inet_pton(AF_INET6, "::1", &addr6.sin6_addr)
        let bound = withUnsafePointer(to: &addr6) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(srvFd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(srvFd, 4), 0)
        var boundAddr = sockaddr_in6()
        var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(srvFd, $0, &len) }
        }
        return (srvFd, Int(UInt16(bigEndian: boundAddr.sin6_port)))
    }
}

private final class ObserverCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private struct WildcardMockInspector: ProcessInspecting {
    private let real = DarwinProcessInspector()
    func liveIdentity(pid: Int32) -> ProcessIdentity? { real.liveIdentity(pid: pid) }
    func listeningSockets(pid: Int32) -> [ListeningSocketInfo] {
        [ListeningSocketInfo(family: AF_INET, address: "0.0.0.0", port: 45815, isLoopback: false, isWildcard: true)]
    }
    func isListenerOwned(endpoint: HostPort, expectedPid: Int32) -> Bool { true }
    func hasEstablishedTCPPeer(pid: Int32, expectedTuple: EstablishedTCPTuple) -> Bool { false }
    func reversedPeerTCPTuple(clientFd: Int32) -> EstablishedTCPTuple? { nil }
    func unixPeerCredentials(fd: Int32) -> UnixPeerCredentials? { nil }
}
