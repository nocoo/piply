import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class SupervisorRound5Tests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-r5tx-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            let pidDir = tempRoot.appendingPathComponent("runtime")
            if let items = try? FileManager.default.contentsOfDirectory(at: pidDir, includingPropertiesForKeys: nil) {
                for item in items { chmod(item.path, 0o600) }
            }
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testUnreadablePidInPreSpawnHookPropagatesRecoveryAndReconcilesCleanly() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let srv = root.appendingPathComponent("r5pid.py")
        try FakeSOCKS5Fixture.writeScript(at: srv, port: port)
        try InstanceStore(paths: paths).create(makeInstance(id: "p1", port: port, executable: srv.path))

        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        let pidURL = paths.pidStateURL(for: "p1")
        sup.beforeSpawnHook = { chmod(pidURL.path, 0o000) }
        XCTAssertThrowsError(try sup.start(instanceId: "p1"))
        chmod(pidURL.path, 0o600)
        sup.beforeSpawnHook = nil

        // Reconciling a confirmed pre-spawn starting record (pid == nil) removes it instead of quarantining (R5-P1-01).
        try sup.reconcileOnStartup()
        XCTAssertNil(try sup.readPidState(instanceId: "p1"))
        let started = try sup.start(instanceId: "p1")
        XCTAssertEqual(started.state, .running)
        try sup.stop(instanceId: "p1")
    }

    func testCompoundStopReservationDoesNotDisturbReplacementOrOverwriteStoppingCommit() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let srv = root.appendingPathComponent("r5rep.py")
        try FakeSOCKS5Fixture.writeScript(at: srv, port: port)
        let store = InstanceStore(paths: paths)
        try store.create(makeInstance(id: "c1", port: port, executable: srv.path))
        let oldUid = try XCTUnwrap(try store.ensureRowIdentity(id: "c1").rowUid)

        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        // Reserve stop on idle row -> returns alreadyIdle without touching replacement started later (R5-P1-02).
        let res = try sup.verifyAndReserveStopForRow(instanceId: "c1", expectedRowUid: oldUid)
        guard case .alreadyIdle = res else { return XCTFail("Expected alreadyIdle") }

        _ = try store.remove(id: "c1")
        try store.create(makeInstance(id: "c1", port: port, executable: srv.path))
        let repl = try sup.start(instanceId: "c1")
        defer { try? sup.stop(instanceId: "c1") }
        let epochBefore = sup.currentRetryEpoch("c1")
        // Stale UID must fail closed WITHOUT advancing replacement retry epoch or stopping replacement.
        XCTAssertThrowsError(try sup.stop(instanceId: "c1", expectedRowUid: oldUid)) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict)
        }
        XCTAssertEqual(sup.currentRetryEpoch("c1"), epochBefore)
        XCTAssertEqual(try sup.readPidState(instanceId: "c1")?.pid, repl.pid)
        try sup.stop(instanceId: "c1")

        // Compound stop reservation during beforeStartCommitHook prevents Start from overwriting stopping (R5-P2-01).
        let liveUid = try XCTUnwrap(try store.ensureRowIdentity(id: "c1").rowUid)
        sup.beforeStartCommitHook = {
            _ = try? sup.verifyAndReserveStopForRow(instanceId: "c1", expectedRowUid: liveUid)
        }
        XCTAssertThrowsError(try sup.start(instanceId: "c1")) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict)
        }
        sup.beforeStartCommitHook = nil
        XCTAssertNil(try sup.readPidState(instanceId: "c1"))
    }

    func testLateOrdinaryStopAfterDetachAndRevokeDoesNotSignalOrDeletePid() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let srv = root.appendingPathComponent("r5det.py")
        try FakeSOCKS5Fixture.writeScript(at: srv, port: port)
        let lease = OwnerWriteLease()
        try InstanceStore(paths: paths, writeLease: lease).create(
            makeInstance(id: "d1", port: port, executable: srv.path)
        )

        let sup = InstanceSupervisor(paths: paths, ownerTag: "app", writeLease: lease)
        let started = try sup.start(instanceId: "d1")
        let pid = try XCTUnwrap(started.pid)
        defer {
            let cleanupSup = InstanceSupervisor(paths: paths, ownerTag: "cli")
            try? cleanupSup.stop(instanceId: "d1")
        }

        XCTAssertTrue(lease.revokeAndDrain(timeoutSec: 2.0))
        XCTAssertTrue(sup.shutdownAll(policy: .detach).isEmpty)

        // Ordinary late stop on revoked supervisor must fail closed WITHOUT signalling or deleting PID (R5-P1-03).
        XCTAssertThrowsError(try sup.stop(instanceId: "d1")) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict)
        }
        XCTAssertEqual(kill(pid, 0), 0, "Detached child must still be alive after rejected late stop.")
        XCTAssertEqual(try sup.readPidState(instanceId: "d1")?.pid, pid)
    }

    func testPreSpawnPromotionRecordsLaunchedDigestAndRollingReceipts() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let binPath = root.appendingPathComponent("promo.py")
        let binV2 = root.appendingPathComponent("promo-v2.py")
        try FakeSOCKS5Fixture.writeScript(at: binPath, port: port)
        try FakeSOCKS5Fixture.writeScript(at: binV2, port: port)
        let v2Text = try String(contentsOf: binV2, encoding: .utf8) + "\n# promo-v2\n"
        try AtomicFileWriter.writePrivate(Data(v2Text.utf8), to: binV2)
        chmod(binV2.path, 0o700)
        let v1SHA = try XCTUnwrap(UpgradeAcceptanceStore.fileSHA256Hex(atPath: binPath.path))
        let v2SHA = try XCTUnwrap(UpgradeAcceptanceStore.fileSHA256Hex(atPath: binV2.path))
        XCTAssertNotEqual(v1SHA, v2SHA)

        try InstanceStore(paths: paths).create(makeInstance(id: "pr1", port: port, executable: binPath.path))
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        // Atomically promote v2 at binPath in beforeSpawnHook: launch MUST record v2's digest (R5-P1-04).
        sup.beforeSpawnHook = {
            _ = rename(binV2.path, binPath.path)
        }
        let started = try sup.start(instanceId: "pr1")
        defer { try? sup.stop(instanceId: "pr1") }
        XCTAssertEqual(started.executableSHA256, v2SHA)

        try assertRollingReceiptsAndDisplayGate(
            paths: paths,
            binPath: binPath.path,
            port: port,
            v1SHA: v1SHA,
            v2SHA: v2SHA,
            started: started
        )
    }

    // swiftlint:disable:next function_parameter_count
    private func assertRollingReceiptsAndDisplayGate(
        paths: ConfigPaths,
        binPath: String,
        port: Int,
        v1SHA: String,
        v2SHA: String,
        started: RuntimePidState
    ) throws {
        let yamabiko = try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")
        let store = UpgradeAcceptanceStore(paths: paths)
        for sha in [v1SHA, v2SHA] {
            try store.saveReceipt(UpgradeAcceptanceReceipt(
                pluginId: "yamabiko",
                candidatePath: binPath,
                candidateSHA256: sha,
                manifestSHA256: yamabiko.manifestSHA256,
                wireVersion: "8",
                versionHeader: "yamabiko test wire=8"
            ))
        }
        let engine = CapabilityEngine(acceptanceStore: store)
        let inst = InstanceDefinition(
            id: "pr1",
            name: "PR1",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: port),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: 47999))
        )
        var v1State = started
        v1State.manifestSHA256 = yamabiko.manifestSHA256
        v1State.pinnedControlEndpoint = inst.controlEndpoint
        v1State.executableSHA256 = v1SHA
        let check: (RuntimePidState) -> Bool? = { state in
            engine.availableCapabilities(
                plugin: yamabiko,
                instance: inst,
                hasVerifiedIdentity: true,
                pinnedState: state
            ).first { $0.operationId == "exits.select" }?.supported
        }
        XCTAssertEqual(check(v1State), true)
        var noDigest = v1State
        noDigest.executableSHA256 = nil
        XCTAssertEqual(check(noDigest), false)
        var badManifest = v1State
        badManifest.manifestSHA256 = "stale-manifest"
        XCTAssertEqual(check(badManifest), false)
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
