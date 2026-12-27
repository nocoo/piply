import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class SupervisorRound6Tests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-r6tx-\(UUID().uuidString.prefix(8))")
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

    func testDelayedStartRetryCleansStalePreSpawnAndDetachCleansUncommittedPendingExec() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let srv = root.appendingPathComponent("r6.py")
        try FakeSOCKS5Fixture.writeScript(at: srv, port: port)
        try InstanceStore(paths: paths).create(makeInstance(id: "d1", port: port, executable: srv.path))

        let clockNow = LockedDouble(Date().timeIntervalSince1970)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app") { clockNow.get() }
        let pidURL = paths.pidStateURL(for: "d1")
        sup.beforeSpawnHook = { chmod(pidURL.path, 0o000) }
        XCTAssertThrowsError(try sup.start(instanceId: "d1"))
        chmod(pidURL.path, 0o600)
        sup.beforeSpawnHook = nil

        // Advance clock >5s and retry start directly WITHOUT reconcileOnStartup (R6-P1-01).
        clockNow.set(Date().timeIntervalSince1970 + 10.0)
        let started = try sup.start(instanceId: "d1")
        XCTAssertEqual(started.state, .running)
        defer { try? sup.stop(instanceId: "d1") }

        // Detach cleans uncommitted pendingExec child while keeping committed running child alive (R6-P1-03).
        let port2 = try FakeSOCKS5Fixture.allocateFreePort()
        let srv2 = root.appendingPathComponent("r6p.py")
        try FakeSOCKS5Fixture.writeScript(at: srv2, port: port2)
        try InstanceStore(paths: paths).create(makeInstance(id: "p2", port: port2, executable: srv2.path))
        let pendingPid = try spawnDetachedChild(script: srv2)
        let pendingRec = RuntimePidState(
            instanceId: "p2",
            state: .pendingExec,
            operationId: "op-p2",
            generation: 1,
            owner: "app",
            pid: pendingPid.pid,
            pgid: pendingPid.pgid,
            sid: pendingPid.sid,
            uid: pendingPid.uid,
            executablePath: pendingPid.executablePath,
            expectedExecutablePath: srv2.path,
            startTimeEpochUs: pendingPid.startTimeEpochUs,
            logPath: paths.logFileURL(for: "p2").path,
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: .builtIn,
            manifestSHA256: "m",
            startedAtEpochSec: Date().timeIntervalSince1970
        )
        try AtomicFileWriter.writePrivate(try JSONEncoder().encode(pendingRec), to: paths.pidStateURL(for: "p2"))

        XCTAssertTrue(sup.shutdownAll(policy: .detach).isEmpty)
        XCTAssertNil(try sup.readPidState(instanceId: "p2"))
        XCTAssertEqual(try sup.readPidState(instanceId: "d1")?.state, .running)
    }

    func testRollbackExitMatchQueuedStartNoGenAndStopRestore() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let srv = root.appendingPathComponent("r6b.py")
        try FakeSOCKS5Fixture.writeScript(at: srv, port: port)
        let lease = OwnerWriteLease()
        try InstanceStore(paths: paths, writeLease: lease).create(
            makeInstance(id: "b1", port: port, executable: srv.path)
        )

        // Queued start after lease revocation must NOT create generation file (R6-P2-04).
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app", writeLease: lease)
        XCTAssertTrue(lease.revokeAndDrain(timeoutSec: 1.0))
        XCTAssertThrowsError(try sup.start(instanceId: "b1")) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.generationURL(for: "b1").path))

        // Transitional ambiguous exit cleans up even if executablePath changed across exec (R6-P1-02).
        let sup2 = InstanceSupervisor(paths: paths, ownerTag: "app")
        let deadIdent = ProcessIdentity(
            pid: 999_991, pgid: 999_991, sid: 999_991, uid: getuid(), startTimeEpochUs: 42, executablePath: "/bin/old"
        )
        let ambRec = RuntimePidState(
            instanceId: "b1",
            state: .ambiguous,
            operationId: "op-a",
            generation: 7,
            owner: "app",
            pid: deadIdent.pid,
            pgid: deadIdent.pgid,
            sid: deadIdent.sid,
            uid: deadIdent.uid,
            executablePath: "/bin/new-exec",
            expectedExecutablePath: "/bin/new-exec",
            startTimeEpochUs: deadIdent.startTimeEpochUs,
            logPath: paths.logFileURL(for: "b1").path,
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: .builtIn,
            manifestSHA256: "m",
            startedAtEpochSec: Date().timeIntervalSince1970
        )
        try AtomicFileWriter.writePrivate(try JSONEncoder().encode(ambRec), to: paths.pidStateURL(for: "b1"))
        sup2.handleProcessExit(
            instanceId: "b1", generation: 7, identity: deadIdent, exitKind: .adoptedExitedUnknownStatus
        )
        XCTAssertNil(try sup2.readPidState(instanceId: "b1"))

        // restoreReservedStopIfStillStopping restores prevState .running (R6-P2-03).
        var stoppingRec = ambRec
        stoppingRec.state = .stopping
        try AtomicFileWriter.writePrivate(try JSONEncoder().encode(stoppingRec), to: paths.pidStateURL(for: "b1"))
        try sup2.restoreReservedStopIfStillStopping(reservedRecord: stoppingRec, prevState: .running)
        XCTAssertEqual(try sup2.readPidState(instanceId: "b1")?.state, .running)
    }

    func testRollingRollbackRetentionAndPreExecDigestGate() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = UpgradeAcceptanceStore(paths: paths)
        let mk: (String) -> UpgradeAcceptanceReceipt = { sha in
            UpgradeAcceptanceReceipt(
                pluginId: "yamabiko",
                candidatePath: "/usr/bin/true",
                candidateSHA256: sha,
                manifestSHA256: "m1",
                wireVersion: "8",
                versionHeader: "yamabiko wire=8"
            )
        }
        // A -> B -> C -> B must keep active B plus retained [C, A] (R6-P2-05).
        for sha in ["aaa", "bbb", "ccc", "bbb"] { try store.saveReceipt(mk(sha)) }
        XCTAssertEqual(store.loadReceipts(forPlugin: "yamabiko").map(\.candidateSHA256), ["bbb", "ccc", "aaa"])

        // Unreadable binary fails pre-exec for acceptance plugins while non-acceptance allows nil digest (R6-P2-06).
        let exe = root.appendingPathComponent("exec-only.sh")
        try AtomicFileWriter.writePrivate(Data("#!/bin/sh\n".utf8), to: exe)
        chmod(exe.path, 0o100)
        defer { chmod(exe.path, 0o700) }
        let nonAcc = try ExecutableFileStat.capturePreExec(atPath: exe.path, requiresDigest: false)
        XCTAssertNil(nonAcc.sha256)
        XCTAssertThrowsError(try ExecutableFileStat.capturePreExec(atPath: exe.path, requiresDigest: true)) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .permissionDenied)
        }
    }

    func testRenderRemovalBeforePidAndPropagatesError() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let renderDir = paths.runtimeDirectoryURL.appendingPathComponent("rdir", isDirectory: true)
        try FileManager.default.createDirectory(at: renderDir, withIntermediateDirectories: true)
        let renderFile = renderDir.appendingPathComponent("gen-1.toml")
        try AtomicFileWriter.writePrivate(Data("x".utf8), to: renderFile)
        let rec = RuntimePidState(
            instanceId: "r1",
            state: .starting,
            operationId: "op",
            generation: 1,
            owner: "app",
            pid: nil,
            pgid: nil,
            sid: nil,
            uid: nil,
            executablePath: nil,
            expectedExecutablePath: "/usr/bin/true",
            startTimeEpochUs: nil,
            logPath: paths.logFileURL(for: "r1").path,
            logStartOffset: 0,
            renderedConfigPath: renderFile.path,
            pluginSource: .builtIn,
            manifestSHA256: "m1",
            startedAtEpochSec: Date().timeIntervalSince1970
        )
        try AtomicFileWriter.writePrivate(try JSONEncoder().encode(rec), to: paths.pidStateURL(for: "r1"))
        chmod(renderDir.path, 0o500)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        XCTAssertThrowsError(try sup.removeMatchingPidAndRenderStrict(rec))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.pidStateURL(for: "r1").path))
        chmod(renderDir.path, 0o700)
        try sup.removeMatchingPidAndRenderStrict(rec)
        XCTAssertFalse(FileManager.default.fileExists(atPath: renderFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pidStateURL(for: "r1").path))
    }

    private func spawnDetachedChild(script: URL) throws -> ProcessIdentity {
        let req = GatedSpawnRequest(
            executablePath: script.path,
            arguments: [script.path],
            workingDirectory: root.path,
            environment: ["PATH": "/usr/bin:/bin"],
            logPath: "",
            discardStdio: true
        )
        let pending = try GatedSpawner().begin(request: req)
        try GatedSpawner().commit(pending: pending)
        Thread.sleep(forTimeInterval: 0.1)
        return try XCTUnwrap(DarwinProcessInspector().liveIdentity(pid: pending.pid))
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

private final class LockedDouble: @unchecked Sendable {
    private let lock = NSLock()
    private var val: Double
    init(_ initial: Double) { val = initial }
    func get() -> Double { lock.lock(); defer { lock.unlock() }; return val }
    func set(_ next: Double) { lock.lock(); val = next; lock.unlock() }
}
