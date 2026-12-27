import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class SupervisorRound7Tests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-r7tx-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            let runtime = tempRoot.appendingPathComponent("runtime")
            if let items = try? FileManager.default.contentsOfDirectory(at: runtime, includingPropertiesForKeys: nil) {
                for item in items { chmod(item.path, 0o700) }
            }
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testDetachTerminatesTransitionalPendingExecScriptChildAfterLeaseRevoke() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let srv = root.appendingPathComponent("r7-script.py")
        try FakeSOCKS5Fixture.writeScript(at: srv, port: port)
        let lease = OwnerWriteLease()
        try InstanceStore(paths: paths, writeLease: lease).create(
            makeInstance(id: "t1", port: port, executable: srv.path)
        )

        let inspector = RevokeOnExecInspector(lease: lease, scriptPath: srv.path)
        let sup = InstanceSupervisor(paths: paths, inspector: inspector, ownerTag: "app", writeLease: lease)
        XCTAssertThrowsError(try sup.start(instanceId: "t1")) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict)
        }
        let pending = try XCTUnwrap(try sup.readPidState(instanceId: "t1"))
        XCTAssertEqual(pending.state, .pendingExec)
        let childPid = try XCTUnwrap(pending.pid)

        // Detach must terminate the live transitional child instead of deleting PID while alive (R7-P1-01).
        XCTAssertTrue(sup.shutdownAll(policy: .detach).isEmpty)
        XCTAssertNil(try sup.readPidState(instanceId: "t1"))
        XCTAssertEqual(DarwinProcessInspector().observeProcess(pid: childPid), .gone)
    }

    func testStrictRenderCleanupAcrossReconcileGateFailureAndDetach() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let renderDir = paths.runtimeDirectoryURL.appendingPathComponent("r7dir", isDirectory: true)
        try FileManager.default.createDirectory(at: renderDir, withIntermediateDirectories: true)
        let renderFile = renderDir.appendingPathComponent("gen-1.toml")
        try AtomicFileWriter.writePrivate(Data("x".utf8), to: renderFile)
        try InstanceStore(paths: paths).create(makeInstance(id: "c1", port: 46111, executable: "/usr/bin/true"))
        let rec = makePreSpawnRecord(id: "c1", renderPath: renderFile.path, paths: paths)
        try AtomicFileWriter.writePrivate(try JSONEncoder().encode(rec), to: paths.pidStateURL(for: "c1"))

        // 1. Reconcile propagates render unlink error and keeps PID record (R7-P2-01).
        chmod(renderDir.path, 0o500)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        XCTAssertThrowsError(try sup.reconcileOnStartup())
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.pidStateURL(for: "c1").path))

        // 2. Detach on PID-less starting record reports residual and preserves PID record (R7-P2-01).
        let detachResiduals = sup.shutdownAll(policy: .detach)
        XCTAssertFalse(detachResiduals.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.pidStateURL(for: "c1").path))

        // 3. After restoring permissions, reconcile removes both render and PID cleanly.
        chmod(renderDir.path, 0o700)
        let sup2 = InstanceSupervisor(paths: paths, ownerTag: "app")
        try sup2.reconcileOnStartup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: renderFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pidStateURL(for: "c1").path))
    }

    func testStopRestorationErrorSurfacedReconciledAndSkipsReplacementGeneration() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let rec = RuntimePidState(
            instanceId: "s1",
            state: .stopping,
            operationId: "op-s1",
            generation: 2,
            owner: "app",
            pid: getpid(),
            pgid: getpgid(getpid()),
            sid: getsid(getpid()),
            uid: getuid(),
            executablePath: "/usr/bin/true",
            expectedExecutablePath: "/usr/bin/true",
            startTimeEpochUs: 100,
            logPath: paths.logFileURL(for: "s1").path,
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: .builtIn,
            manifestSHA256: "m",
            startedAtEpochSec: Date().timeIntervalSince1970
        )
        let pidURL = paths.pidStateURL(for: "s1")
        try AtomicFileWriter.writePrivate(try JSONEncoder().encode(rec), to: pidURL)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")

        // Unreadable PID fails restoration instead of silently discarding (R7-P2-02).
        chmod(pidURL.path, 0o000)
        XCTAssertThrowsError(try sup.restoreReservedStopIfStillStopping(reservedRecord: rec, prevState: .running))
        sup.recordPendingStopRestoration(record: rec, prevState: .running)
        chmod(pidURL.path, 0o600)
        try sup.reconcilePendingStopRestorationLocked(instanceId: "s1")
        XCTAssertEqual(try sup.readPidState(instanceId: "s1")?.state, .running)

        // Replacement generation is untouched and clears stale pending restoration.
        var replaced = rec
        replaced.generation = 3
        replaced.state = .stopping
        try AtomicFileWriter.writePrivate(try JSONEncoder().encode(replaced), to: pidURL)
        sup.recordPendingStopRestoration(record: rec, prevState: .running)
        try sup.reconcilePendingStopRestorationLocked(instanceId: "s1")
        XCTAssertEqual(try sup.readPidState(instanceId: "s1")?.state, .stopping)
        XCTAssertNil(sup.pendingStopRestoration(for: "s1"))
    }

    func testDetachSweepRespectsBoundedLockDeadline() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        try InstanceStore(paths: paths).create(makeInstance(id: "lk1", port: 46112, executable: "/usr/bin/true"))
        let heldLock = try XCTUnwrap(try FileLock.acquire(at: paths.instanceLockURL(for: "lk1"), nonBlocking: true))
        defer { heldLock.release() }

        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        let started = Date()
        let residuals = sup.shutdownAll(policy: .detach, detachSweepTimeoutSec: 0.2)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 1.0)
        XCTAssertFalse(residuals.isEmpty)
    }

    func testReconcileNeverPromotesAmbiguousStoppingToRunning() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        try InstanceStore(paths: paths).create(makeInstance(id: "amb1", port: port, executable: "/usr/bin/true"))
        let selfIdent = try XCTUnwrap(DarwinProcessInspector().liveIdentity(pid: getpid()))
        let rec = RuntimePidState(
            instanceId: "amb1",
            state: .stopping,
            operationId: "op-amb1",
            generation: 1,
            owner: "app",
            pid: selfIdent.pid,
            pgid: selfIdent.pgid,
            sid: selfIdent.sid,
            uid: selfIdent.uid,
            executablePath: selfIdent.executablePath,
            expectedExecutablePath: selfIdent.executablePath,
            startTimeEpochUs: selfIdent.startTimeEpochUs,
            logPath: paths.logFileURL(for: "amb1").path,
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: .builtIn,
            manifestSHA256: "m1",
            startedAtEpochSec: Date().timeIntervalSince1970,
            stopOriginState: .ambiguous
        )
        try AtomicFileWriter.writePrivate(try JSONEncoder().encode(rec), to: paths.pidStateURL(for: "amb1"))

        // Fresh owner reconcile must quarantine non-running stop origins instead of promoting to running (R8-P1-01).
        let successor = InstanceSupervisor(paths: paths, ownerTag: "app")
        try successor.reconcileOnStartup()
        XCTAssertEqual(try successor.readPidState(instanceId: "amb1")?.state, .ambiguous)
        XCTAssertThrowsError(try successor.start(instanceId: "amb1")) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .ambiguousTarget)
        }
    }

    func testSuccessorStopAfterDetachResidualTerminatesTransitionalScriptChild() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let srv = root.appendingPathComponent("r8-script.py")
        try FakeSOCKS5Fixture.writeScript(at: srv, port: port)
        let lease = OwnerWriteLease()
        try InstanceStore(paths: paths, writeLease: lease).create(
            makeInstance(id: "t2", port: port, executable: srv.path)
        )

        let inspector = RevokeOnExecInspector(lease: lease, scriptPath: srv.path)
        let sup = InstanceSupervisor(paths: paths, inspector: inspector, ownerTag: "app", writeLease: lease)
        XCTAssertThrowsError(try sup.start(instanceId: "t2"))
        let pending = try XCTUnwrap(try sup.readPidState(instanceId: "t2"))
        let childPid = try XCTUnwrap(pending.pid)

        // Hold lock past detach sweep deadline so Detach leaves pendingExec residual (R8-P1-02).
        let heldLock = try XCTUnwrap(try FileLock.acquire(at: paths.instanceLockURL(for: "t2"), nonBlocking: true))
        let residuals = sup.shutdownAll(policy: .detach, detachSweepTimeoutSec: 0.1)
        heldLock.release()
        XCTAssertFalse(residuals.isEmpty)

        // Successor reconciles to ambiguous (carrying verified image) and public Stop kills the live child.
        let successor = InstanceSupervisor(paths: paths, ownerTag: "app")
        try successor.reconcileOnStartup()
        XCTAssertEqual(try successor.readPidState(instanceId: "t2")?.state, .ambiguous)
        try successor.stop(instanceId: "t2")
        XCTAssertNil(try successor.readPidState(instanceId: "t2"))
        XCTAssertEqual(DarwinProcessInspector().observeProcess(pid: childPid), .gone)
    }

    func testWrapperDoubleExecAndLegacyAmbiguousRecordBothTerminateOnStop() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let pySrv = root.appendingPathComponent("r9-py.py")
        try FakeSOCKS5Fixture.writeScript(at: pySrv, port: port)
        let wrapper = root.appendingPathComponent("r9-wrap.sh")
        let wrapBody = "#!/bin/sh\nsleep 0.35\nexec /usr/bin/python3 \"\(pySrv.path)\"\n"
        try AtomicFileWriter.writePrivate(Data(wrapBody.utf8), to: wrapper)
        chmod(wrapper.path, 0o700)
        try InstanceStore(paths: paths).create(makeInstance(id: "w1", port: port, executable: wrapper.path))

        // Spawn wrapper directly, seed quarantined ambiguous record with intermediate /bin/sh and nil flag (R9-P1-01).
        let pending = try GatedSpawner().begin(request: GatedSpawnRequest(
            executablePath: wrapper.path,
            arguments: [wrapper.path],
            workingDirectory: root.path,
            environment: ["PATH": "/usr/bin:/bin"],
            logPath: "",
            discardStdio: true
        ))
        try GatedSpawner().commit(pending: pending)
        Thread.sleep(forTimeInterval: 0.08)
        let shellIdent = try XCTUnwrap(DarwinProcessInspector().liveIdentity(pid: pending.pid))
        let ambRec = makeAmbiguousRecord(id: "w1", ident: shellIdent, expected: wrapper.path, paths: paths)
        try AtomicFileWriter.writePrivate(try JSONEncoder().encode(ambRec), to: paths.pidStateURL(for: "w1"))

        // Wait until wrapper execs into Python, then verify Stop kills the live Python child (not alreadyGone).
        let waitDeadline = Date().addingTimeInterval(2.5)
        var pyIdent = shellIdent
        while Date() < waitDeadline {
            if let cur = DarwinProcessInspector().liveIdentity(pid: pending.pid),
               cur.executablePath != shellIdent.executablePath {
                pyIdent = cur
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertNotEqual(pyIdent.executablePath, shellIdent.executablePath)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        try sup.stop(instanceId: "w1")
        XCTAssertNil(try sup.readPidState(instanceId: "w1"))
        XCTAssertEqual(DarwinProcessInspector().observeProcess(pid: pending.pid), .gone)
    }

    func testStopKillsChildThatExecsDuringGracefulQuitOrAfterSigterm() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let pySrv = root.appendingPathComponent("r10-py.py")
        try FakeSOCKS5Fixture.writeScript(at: pySrv, port: port)
        let trapWrap = root.appendingPathComponent("r10-trap.sh")
        let script = "#!/bin/sh\ntrap 'exec /usr/bin/python3 \"\(pySrv.path)\"' TERM\nsleep 10\n"
        try AtomicFileWriter.writePrivate(Data(script.utf8), to: trapWrap)
        chmod(trapWrap.path, 0o700)
        try InstanceStore(paths: paths).create(makeInstance(id: "w2", port: port, executable: trapWrap.path))

        let pending = try GatedSpawner().begin(request: GatedSpawnRequest(
            executablePath: trapWrap.path,
            arguments: [trapWrap.path],
            workingDirectory: root.path,
            environment: ["PATH": "/usr/bin:/bin"],
            logPath: "",
            discardStdio: true
        ))
        try GatedSpawner().commit(pending: pending)
        Thread.sleep(forTimeInterval: 0.08)
        let shellIdent = try XCTUnwrap(DarwinProcessInspector().liveIdentity(pid: pending.pid))
        let ambRec = makeAmbiguousRecord(id: "w2", ident: shellIdent, expected: trapWrap.path, paths: paths)
        try AtomicFileWriter.writePrivate(try JSONEncoder().encode(ambRec), to: paths.pidStateURL(for: "w2"))

        // Wrapper traps SIGTERM and execs into Python during Stop; Stop must SIGKILL and confirm .gone (R10-P1-01).
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        try sup.stop(instanceId: "w2", timeoutSec: 1) { _ in false }
        XCTAssertNil(try sup.readPidState(instanceId: "w2"))
        XCTAssertEqual(DarwinProcessInspector().observeProcess(pid: pending.pid), .gone)
    }

    private func makeAmbiguousRecord(
        id: String,
        ident: ProcessIdentity,
        expected: String,
        paths: ConfigPaths
    ) -> RuntimePidState {
        RuntimePidState(
            instanceId: id,
            state: .ambiguous,
            operationId: "op-\(id)",
            generation: 1,
            owner: "app",
            pid: ident.pid,
            pgid: ident.pgid,
            sid: ident.sid,
            uid: ident.uid,
            executablePath: ident.executablePath,
            expectedExecutablePath: expected,
            startTimeEpochUs: ident.startTimeEpochUs,
            logPath: paths.logFileURL(for: id).path,
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: .builtIn,
            manifestSHA256: "m1",
            startedAtEpochSec: Date().timeIntervalSince1970,
            preExecTransitionPending: nil
        )
    }

    private func makePreSpawnRecord(id: String, renderPath: String, paths: ConfigPaths) -> RuntimePidState {
        RuntimePidState(
            instanceId: id,
            state: .starting,
            operationId: "op-\(id)",
            generation: 1,
            owner: "app",
            pid: nil,
            pgid: nil,
            sid: nil,
            uid: nil,
            executablePath: nil,
            expectedExecutablePath: "/usr/bin/true",
            startTimeEpochUs: nil,
            logPath: paths.logFileURL(for: id).path,
            logStartOffset: 0,
            renderedConfigPath: renderPath,
            pluginSource: .builtIn,
            manifestSHA256: "m1",
            startedAtEpochSec: Date().timeIntervalSince1970
        )
    }

    private func makeInstance(id: String, port: Int, executable: String) -> InstanceDefinition {
        InstanceDefinition(
            id: id,
            name: id.uppercased(),
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: port),
            executableOverride: executable
        )
    }
}

private final class RevokeOnExecInspector: ProcessInspecting, @unchecked Sendable {
    private let base = DarwinProcessInspector()
    private let lease: OwnerWriteLease
    private let scriptPath: String
    private let lock = NSLock()
    private var revoked = false

    init(lease: OwnerWriteLease, scriptPath: String) {
        self.lease = lease
        self.scriptPath = scriptPath
    }

    func liveIdentity(pid: Int32) -> ProcessIdentity? {
        guard case let .alive(ident) = observeProcess(pid: pid) else { return nil }
        return ident
    }

    func observeProcess(pid: Int32) -> ProcessLivenessObservation {
        let obs = base.observeProcess(pid: pid)
        if case let .alive(ident) = obs,
           ident.executablePath != scriptPath,
           ident.executablePath.contains("python") || ident.executablePath.contains("Python") {
            lock.lock()
            let shouldRevoke = !revoked
            revoked = true
            lock.unlock()
            if shouldRevoke { lease.revoke() }
        }
        return obs
    }

    func listeningSockets(pid: Int32) -> [ListeningSocketInfo] { base.listeningSockets(pid: pid) }
    func inspectListeningSockets(pid: Int32) -> [ListeningSocketInfo]? { base.inspectListeningSockets(pid: pid) }
    func hasEstablishedTCPPeer(pid: Int32, expectedTuple: EstablishedTCPTuple) -> Bool {
        base.hasEstablishedTCPPeer(pid: pid, expectedTuple: expectedTuple)
    }
    func reversedPeerTCPTuple(clientFd: Int32) -> EstablishedTCPTuple? {
        base.reversedPeerTCPTuple(clientFd: clientFd)
    }
    func unixPeerCredentials(fd: Int32) -> UnixPeerCredentials? { base.unixPeerCredentials(fd: fd) }
    func isListenerOwned(endpoint: HostPort, expectedPid: Int32) -> Bool {
        base.isListenerOwned(endpoint: endpoint, expectedPid: expectedPid)
    }
}
