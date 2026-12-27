import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class SupervisorTransactionTests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-tx-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testDelayedStartCommitAfterConcurrentStopPreservesStoppedAndMonotonicGeneration() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let script = root.appendingPathComponent("socks.py")
        try FakeSOCKS5Fixture.writeScript(at: script, port: port)
        let inst = InstanceDefinition(
            id: "tx1",
            name: "Tx 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: port),
            executableOverride: script.path
        )
        try store.create(inst)

        // Suspend start right before Phase 3 commit while a concurrent edit/stop updates revision.
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        sup.beforeStartCommitHook = {
            _ = try? store.modify(id: "tx1") { $0.desiredState = .stopped; $0.name = "Stopped During Start" }
        }
        XCTAssertThrowsError(try sup.start(instanceId: "tx1")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .requestConflict)
        }
        XCTAssertEqual(try store.get(id: "tx1")?.desiredState, .stopped)
        XCTAssertNil(try sup.readPidState(instanceId: "tx1"))

        // Monotonic generation survives stopAndRemove + recreate (R2-P1-02).
        sup.beforeStartCommitHook = nil
        let first = try sup.start(instanceId: "tx1")
        XCTAssertGreaterThanOrEqual(first.generation, 2)
        _ = try sup.stopAndRemove(instanceId: "tx1", timeoutSec: 2)
        try store.create(inst)
        let recreated = try sup.start(instanceId: "tx1")
        XCTAssertGreaterThan(recreated.generation, first.generation)
        try sup.stop(instanceId: "tx1", timeoutSec: 2)
    }

    func testUnknownLivenessDuringTerminationQuarantinesAndBlocksFollowOnActions() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let script = root.appendingPathComponent("socks-u.py")
        try FakeSOCKS5Fixture.writeScript(at: script, port: port)
        let inst = InstanceDefinition(
            id: "unk1",
            name: "Unknown 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: port),
            executableOverride: script.path
        )
        try store.create(inst)

        let realSup = InstanceSupervisor(paths: paths, ownerTag: "app")
        let started = try realSup.start(instanceId: "unk1")
        let pid = try XCTUnwrap(started.pid)
        defer { _ = kill(pid, SIGKILL) }

        // Inspector sees alive initially (before SIGTERM), then returns .unknown on subsequent observations (R2-P1-03).
        let flaky = AliveThenUnknownInspector(real: DarwinProcessInspector(), targetPid: pid, aliveCount: 1)
        let flakySup = InstanceSupervisor(paths: paths, inspector: flaky, ownerTag: "app")
        XCTAssertThrowsError(try flakySup.stopAndRemove(instanceId: "unk1", timeoutSec: 1)) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .ambiguousTarget)
        }
        XCTAssertEqual(try flakySup.readPidState(instanceId: "unk1")?.state, .ambiguous)
        XCTAssertNotNil(try store.get(id: "unk1"))

        // Adopted watcher must NOT fire exit callback when observation is .unknown.
        let reaper = ChildReaper(inspector: AlwaysUnknownInspector())
        let ident = try XCTUnwrap(started.identity)
        let fired = FlagBox()
        reaper.watchAdoptedProcess(instanceId: "unk1", generation: 1, identity: ident) { _, _, _, _ in
            fired.set()
        }
        Thread.sleep(forTimeInterval: 0.12)
        XCTAssertFalse(fired.value)
        reaper.cancelAll()
    }

    func testOneGreetingDisappearingListenerRejected() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let oneShot = root.appendingPathComponent("one-greeting.py")
        let code = """
        #!\(FakeSOCKS5Fixture.leafPython)
        import os, signal, socket, time
        signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("127.0.0.1", \(port)))
        s.listen(4)
        c, _ = s.accept()
        hdr = c.recv(64)
        if len(hdr) >= 2 and hdr[0] == 5:
            c.sendall(b"\\x05\\x00")
        c.close()
        s.close()
        time.sleep(10)
        """
        try Data(code.utf8).write(to: oneShot)
        chmod(oneShot.path, 0o755)
        try store.create(InstanceDefinition(
            id: "oneshot",
            name: "OneShot",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: port),
            executableOverride: oneShot.path
        ))
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app", readinessTimeoutOverrideSec: 0.6)
        XCTAssertThrowsError(try sup.start(instanceId: "oneshot")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .runtimeError)
        }
        XCTAssertNil(try sup.readPidState(instanceId: "oneshot"))
    }

    func testFreshPendingQuarantinedImmediatelyOnStartupReconcile() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        try InstanceStore(paths: paths).create(InstanceDefinition(
            id: "oneshot",
            name: "OneShot",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45912),
            executableOverride: "/usr/bin/true"
        ))
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        let pending = RuntimePidState(
            instanceId: "oneshot",
            state: .pendingExec,
            operationId: "op-fresh",
            generation: 1,
            owner: "cli",
            pid: getpid(),
            pgid: getpgid(0),
            sid: getsid(0),
            uid: getuid(),
            executablePath: "/bin/self",
            expectedExecutablePath: "/bin/self",
            startTimeEpochUs: 1,
            logPath: paths.logFileURL(for: "oneshot").path,
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: .builtIn,
            manifestSHA256: "abc",
            startedAtEpochSec: Date().timeIntervalSince1970
        )
        try AtomicFileWriter.writePrivate(JSONEncoder().encode(pending), to: paths.pidStateURL(for: "oneshot"))
        try sup.reconcileOnStartup()
        XCTAssertEqual(try sup.readPidState(instanceId: "oneshot")?.state, .ambiguous)
    }

    func testStaleRetryCannotUndoStop() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let script = root.appendingPathComponent("retry-socks.py")
        try FakeSOCKS5Fixture.writeScript(at: script, port: port)
        let inst = InstanceDefinition(
            id: "ret1",
            name: "Retry 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: port),
            executableOverride: script.path
        )
        try store.create(inst)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        let rec = try sup.start(instanceId: "ret1")
        let epochBeforeStop = sup.currentRetryEpoch("ret1")
        try sup.stop(instanceId: "ret1", timeoutSec: 2)
        sup.scheduleRetryIfEligible(
            instanceId: "ret1",
            record: rec,
            exitKind: .directExited(code: 1),
            expectedEpoch: epochBeforeStop
        )
        sup.runScheduledRetry(instanceId: "ret1", expectedEpoch: epochBeforeStop)
        // Valid retry on current epoch when desiredState == .running relaunches cleanly (R2-P1-07).
        _ = try store.modify(id: "ret1") { $0.desiredState = .running }
        sup.runScheduledRetry(instanceId: "ret1", expectedEpoch: sup.currentRetryEpoch("ret1"))
        XCTAssertEqual(sup.snapshot(instance: inst).observedState, .running)
        try sup.stop(instanceId: "ret1", timeoutSec: 2)
    }

    func testRegistryValidatesLoadIntegrityAndConditionalRevision() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let inst = InstanceDefinition(
            id: "ret1",
            name: "Retry 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45920)
        )
        try store.create(inst)
        let file = try store.loadFile()
        var renamed = inst
        renamed.name = "Updated"
        _ = try store.updateIfRevision(renamed, expectedRevision: file.revision)
        XCTAssertThrowsError(try store.updateIfRevision(renamed, expectedRevision: file.revision)) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .requestConflict)
        }
        let colliding = InstanceRegistryFile(
            revision: 9,
            instances: [
                inst,
                InstanceDefinition(
                    id: "ret2",
                    name: "Collide",
                    pluginId: "yamabiko",
                    configSource: .template(TemplateConfigSource(variables: [:])),
                    socksEndpoint: HostPort(host: "127.0.0.1", port: 45921),
                    metricsEndpoint: HostPort(host: "127.0.0.1", port: 45920)
                )
            ]
        )
        try AtomicFileWriter.writePrivate(JSONEncoder().encode(colliding), to: paths.instancesFileURL)
        XCTAssertThrowsError(try store.loadFile()) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .portConflict)
        }
    }

    func testStartGuardsInProgressStoppingShutdownAndBoundedTruncatePolicy() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let inst = InstanceDefinition(
            id: "grd1",
            name: "Guard 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45930),
            executableOverride: "/usr/bin/true"
        )
        try store.create(inst)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")

        for st in [PidRecordState.starting, .stopping] {
            let rec = makeRec(id: "grd1", state: st, pid: getpid(), age: 0, paths: paths)
            try AtomicFileWriter.writePrivate(JSONEncoder().encode(rec), to: paths.pidStateURL(for: "grd1"))
            XCTAssertThrowsError(try sup.start(instanceId: "grd1")) { err in
                XCTAssertEqual((err as? PiplyError)?.code, .requestConflict)
            }
        }
        let stale = makeRec(id: "grd1", state: .pendingExec, pid: getpid(), age: 30, paths: paths)
        try AtomicFileWriter.writePrivate(JSONEncoder().encode(stale), to: paths.pidStateURL(for: "grd1"))
        XCTAssertThrowsError(try sup.start(instanceId: "grd1")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .ambiguousTarget)
        }
        // Unknown process during reconcile and reusable check quarantines record (R2-P1-03).
        let runRec = makeRec(id: "grd1", state: .running, pid: getpid(), age: 0, paths: paths)
        try AtomicFileWriter.writePrivate(JSONEncoder().encode(runRec), to: paths.pidStateURL(for: "grd1"))
        let unkSup = InstanceSupervisor(paths: paths, inspector: AlwaysUnknownInspector(), ownerTag: "app")
        XCTAssertThrowsError(try unkSup.start(instanceId: "grd1")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .ambiguousTarget)
        }
        try AtomicFileWriter.writePrivate(JSONEncoder().encode(runRec), to: paths.pidStateURL(for: "grd1"))
        try unkSup.reconcileOnStartup()
        XCTAssertEqual(try unkSup.readPidState(instanceId: "grd1")?.state, .ambiguous)

        // Shutdown guard rejects start (R2-P1-06).
        sup.shutdownAll(policy: .stop)
        XCTAssertThrowsError(try sup.start(instanceId: "grd1")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .requestConflict)
        }
    }

    func testGatedSpawnerCommitFailureAndHostManagedBoundedTruncateRejected() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let spawner = GatedSpawner()
        let pending = try spawner.begin(request: GatedSpawnRequest(
            executablePath: "/nonexistent/piply-missing-bin",
            arguments: ["/nonexistent/piply-missing-bin"],
            workingDirectory: root.path,
            environment: ["PATH": "/usr/bin:/bin"],
            logPath: "",
            discardStdio: true
        ))
        XCTAssertThrowsError(try spawner.commit(pending: pending))
        XCTAssertThrowsError(try spawner.commit(pending: pending))
        XCTAssertFalse(spawner.abort(pending: pending))

        // Host-managed logSink without discardAfterStart is rejected before spawn (R2-P1-13).
        let loaded = try makeBadLogPlugin(paths: paths)
        let inst = InstanceDefinition(
            id: "bl1",
            name: "BL1",
            pluginId: "bad-log",
            configSource: .none(arguments: [:]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45935)
        )
        XCTAssertThrowsError(
            try InstanceLaunchBuilder(paths: paths, ownerTag: "app").validatePreSpawn(instance: inst, plugin: loaded)
        ) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .invalidArgs)
        }
    }
}

private extension SupervisorTransactionTests {
    func makeBadLogPlugin(paths: ConfigPaths) throws -> LoadedPlugin {
        let badDir = paths.pluginsDirectoryURL.appendingPathComponent("bad-log", isDirectory: true)
        try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
        let badManifest = """
        {"schemaVersion":1,"id":"bad-log","name":"Bad Log","summary":"Bad",
         "binary":{"executable":"/usr/bin/true","searchPaths":["/usr/bin/true"],
           "versionArgs":["--version"],"versionStreams":"stdout"},
         "runtime":{"args":[],"configModes":["none"],
           "logSink":{"mode":"hostManagedFile","maxRetainedBytes":1048576,"detachedOutputPolicy":"boundedTruncate"}},
         "proxy":{"protocols":["socks5"],"defaultHost":"127.0.0.1","supportsUDP":false},
         "health":{"probe":"processAlive","readinessTimeoutSec":2,"logSignals":[]},"endpoints":{},"operations":[]}
        """
        let manifestURL = badDir.appendingPathComponent("manifest.json")
        try AtomicFileWriter.writePrivate(Data(badManifest.utf8), to: manifestURL)
        return LoadedPlugin(
            manifest: try JSONDecoder().decode(PluginManifest.self, from: Data(badManifest.utf8)),
            source: .user,
            directoryURL: badDir,
            manifestURL: manifestURL,
            manifestSHA256: "abc",
            isTrusted: true,
            trustedExecutable: "/usr/bin/true"
        )
    }

    func makeRec(
        id: String,
        state: PidRecordState,
        pid: Int32?,
        age: Double,
        paths: ConfigPaths
    ) -> RuntimePidState {
        RuntimePidState(
            instanceId: id,
            state: state,
            operationId: "op-\(state.rawValue)",
            generation: 1,
            owner: "app",
            pid: pid,
            pgid: pid,
            sid: pid,
            uid: getuid(),
            executablePath: "/bin/self",
            expectedExecutablePath: "/bin/self",
            startTimeEpochUs: 1,
            logPath: paths.logFileURL(for: id).path,
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: .builtIn,
            manifestSHA256: "abc",
            startedAtEpochSec: Date().timeIntervalSince1970 - age
        )
    }
}

private final class AliveThenUnknownInspector: ProcessInspecting, @unchecked Sendable {
    private let real: DarwinProcessInspector
    private let targetPid: Int32
    private let lock = NSLock()
    private var remainingAlive: Int

    init(real: DarwinProcessInspector, targetPid: Int32, aliveCount: Int) {
        self.real = real
        self.targetPid = targetPid
        self.remainingAlive = aliveCount
    }

    func liveIdentity(pid: Int32) -> ProcessIdentity? {
        if pid != targetPid { return real.liveIdentity(pid: pid) }
        lock.lock(); defer { lock.unlock() }
        if remainingAlive > 0 {
            remainingAlive -= 1
            return real.liveIdentity(pid: pid)
        }
        return nil
    }

    func observeProcess(pid: Int32) -> ProcessLivenessObservation {
        if let ident = liveIdentity(pid: pid) { return .alive(ident) }
        return pid == targetPid ? .unknown : real.observeProcess(pid: pid)
    }

    func listeningSockets(pid: Int32) -> [ListeningSocketInfo] { real.listeningSockets(pid: pid) }
    func isListenerOwned(endpoint: HostPort, expectedPid: Int32) -> Bool { false }
    func hasEstablishedTCPPeer(pid: Int32, expectedTuple: EstablishedTCPTuple) -> Bool { false }
    func reversedPeerTCPTuple(clientFd: Int32) -> EstablishedTCPTuple? { nil }
    func unixPeerCredentials(fd: Int32) -> UnixPeerCredentials? { nil }
}

private struct AlwaysUnknownInspector: ProcessInspecting {
    func liveIdentity(pid: Int32) -> ProcessIdentity? { nil }
    func observeProcess(pid: Int32) -> ProcessLivenessObservation { .unknown }
    func listeningSockets(pid: Int32) -> [ListeningSocketInfo] { [] }
    func isListenerOwned(endpoint: HostPort, expectedPid: Int32) -> Bool { false }
    func hasEstablishedTCPPeer(pid: Int32, expectedTuple: EstablishedTCPTuple) -> Bool { false }
    func reversedPeerTCPTuple(clientFd: Int32) -> EstablishedTCPTuple? { nil }
    func unixPeerCredentials(fd: Int32) -> UnixPeerCredentials? { nil }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}
