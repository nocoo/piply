import Darwin
import Foundation
@testable import PiplyCore
import PiplySpawnBridge
import XCTest

final class SupervisorRound3Tests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-r3tx-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            chmod(tempRoot.appendingPathComponent("instances.json").path, 0o600)
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testChildExitingDuringCommitWaitIsRejectedAndCommitIOFailureKillsChild() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let port1 = try FakeSOCKS5Fixture.allocateFreePort()
        let dyingScript = root.appendingPathComponent("dying.py")
        // Stays alive for 350ms (enough for SOCKS greeting + initial re-audit), then exits before commit!
        try FakeSOCKS5Fixture.writeScript(at: dyingScript, port: port1, exitAfterMs: 350, exitCode: 0)
        try store.create(makeInstance(id: "die1", port: port1, executable: dyingScript.path))

        let sup = InstanceSupervisor(paths: paths, ownerTag: "app", readinessTimeoutOverrideSec: 3.0)
        sup.beforeStartCommitHook = {
            Thread.sleep(forTimeInterval: 0.55)
        }
        XCTAssertThrowsError(try sup.start(instanceId: "die1"))
        XCTAssertNil(try sup.readPidState(instanceId: "die1"))
        XCTAssertEqual(try store.get(id: "die1")?.desiredState, .stopped)

        // R3-P1-02: Commit I/O failure (unreadable instances.json) must kill live child and clean pendingExec.
        let port2 = try FakeSOCKS5Fixture.allocateFreePort()
        let steadyScript = root.appendingPathComponent("steady.py")
        try FakeSOCKS5Fixture.writeScript(at: steadyScript, port: port2)
        try store.create(makeInstance(id: "iof1", port: port2, executable: steadyScript.path))

        let ioSup = InstanceSupervisor(paths: paths, ownerTag: "app", readinessTimeoutOverrideSec: 3.0)
        let capturedPid = LockedInt32()
        ioSup.beforeStartCommitHook = {
            if let rec = try? ioSup.readPidState(instanceId: "iof1"), let pid = rec.pid {
                capturedPid.set(pid)
            }
            chmod(paths.instancesFileURL.path, 0o000)
        }
        XCTAssertThrowsError(try ioSup.start(instanceId: "iof1"))
        chmod(paths.instancesFileURL.path, 0o600)
        let pid = capturedPid.get()
        XCTAssertGreaterThan(pid, 0)
        XCTAssertEqual(DarwinProcessInspector().observeProcess(pid: pid), .gone)
        XCTAssertNil(try ioSup.readPidState(instanceId: "iof1"))
    }

    func testStopBetweenReservationAndSpawnPreventsExecAndUnrelatedEditMergesCleanly() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let marker = root.appendingPathComponent("ran.marker")
        let port1 = try FakeSOCKS5Fixture.allocateFreePort()
        let port2 = try FakeSOCKS5Fixture.allocateFreePort()
        let markScript = root.appendingPathComponent("mark.sh")
        let sh = "#!/bin/sh\necho ran > '\(marker.path)'\nexit 0\n"
        try AtomicFileWriter.writePrivate(Data(sh.utf8), to: markScript)
        chmod(markScript.path, 0o755)
        try store.create(makeInstance(id: "c1", port: port1, executable: markScript.path))

        // R3-P1-03: Stop cancels reservation before spawn -> executable never runs.
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        sup.beforeSpawnHook = {
            try? sup.stop(instanceId: "c1", timeoutSec: 1)
        }
        XCTAssertThrowsError(try sup.start(instanceId: "c1")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .requestConflict)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(try store.get(id: "c1")?.desiredState, .stopped)

        // R3-P2-01: Unrelated rename of i2 during i1 start merges cleanly instead of rolling back i1.
        let goodScript = root.appendingPathComponent("good.py")
        try FakeSOCKS5Fixture.writeScript(at: goodScript, port: port2)
        try store.create(makeInstance(id: "i1", port: port2, executable: goodScript.path))
        let port3 = try FakeSOCKS5Fixture.allocateFreePort()
        try store.create(makeInstance(id: "i2", port: port3, executable: goodScript.path))

        let mergeSup = InstanceSupervisor(paths: paths, ownerTag: "app", readinessTimeoutOverrideSec: 3.0)
        mergeSup.beforeStartCommitHook = {
            _ = try? store.modify(id: "i2") { $0.name = "Renamed Concurrently" }
        }
        let started = try mergeSup.start(instanceId: "i1")
        defer { try? mergeSup.stop(instanceId: "i1", timeoutSec: 2) }
        XCTAssertEqual(started.state, .running)
        XCTAssertEqual(try store.get(id: "i1")?.desiredState, .running)
        XCTAssertEqual(try store.get(id: "i2")?.name, "Renamed Concurrently")
    }

    func testRowUidGuardsRemoveRecreateAndTransientRetryFailureReschedules() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        try store.create(makeInstance(id: "rep1", port: port, executable: "/usr/bin/true"))
        let firstUid = try XCTUnwrap(try store.get(id: "rep1")?.rowUid)

        // Remove & recreate gives a distinct rowUid, so stale removeIf fails with conflict.
        _ = try store.remove(id: "rep1")
        try store.create(makeInstance(id: "rep1", port: port, executable: "/usr/bin/true"))
        let secondUid = try XCTUnwrap(try store.get(id: "rep1")?.rowUid)
        XCTAssertNotEqual(firstUid, secondUid)
        XCTAssertThrowsError(try store.removeIf(id: "rep1", expectedRowUid: firstUid) {}) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .requestConflict)
        }
        XCTAssertNotNil(try store.get(id: "rep1"))

        // R3-P2-06: Transient launch failure inside runScheduledRetry re-enters backoff instead of dropping supervision.
        let badPort = try FakeSOCKS5Fixture.allocateFreePort()
        let fastExit = root.appendingPathComponent("fast-exit.sh")
        try AtomicFileWriter.writePrivate(Data("#!/bin/sh\nexit 1\n".utf8), to: fastExit)
        chmod(fastExit.path, 0o755)
        try store.create(makeInstance(id: "rtry1", port: badPort, executable: fastExit.path))
        try store.setDesiredState(id: "rtry1", state: .running)
        let retrySup = InstanceSupervisor(paths: paths, ownerTag: "app", readinessTimeoutOverrideSec: 1.0)
        let epoch = retrySup.currentRetryEpoch("rtry1")
        retrySup.runScheduledRetry(instanceId: "rtry1", expectedEpoch: epoch)
        XCTAssertTrue(retrySup.isInBackoff(instanceId: "rtry1"))
        retrySup.beginShutdown()
    }

    func testAmbiguousWatcherPreservationExpiredCommitDeadlineAndNonTransientRetry() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let script = root.appendingPathComponent("steady2.py")
        try FakeSOCKS5Fixture.writeScript(at: script, port: port)
        try store.create(makeInstance(id: "amb1", port: port, executable: script.path))

        // Expired deadline before commit rejects even a live child (R3-P1-01).
        let tightSup = InstanceSupervisor(paths: paths, ownerTag: "app", readinessTimeoutOverrideSec: 0.45)
        tightSup.beforeStartCommitHook = { Thread.sleep(forTimeInterval: 0.55) }
        XCTAssertThrowsError(try tightSup.start(instanceId: "amb1"))
        XCTAssertNil(try tightSup.readPidState(instanceId: "amb1"))

        // Reconcile on an ambiguous record with live identity preserves watcher (R3-P1-04).
        let myId = try XCTUnwrap(DarwinProcessInspector().liveIdentity(pid: getpid()))
        let ambState = RuntimePidState(
            instanceId: "amb1",
            state: .ambiguous,
            operationId: "amb-op",
            generation: 9,
            owner: "app",
            pid: myId.pid,
            pgid: myId.pgid,
            sid: myId.sid,
            uid: myId.uid,
            executablePath: myId.executablePath,
            expectedExecutablePath: myId.executablePath,
            startTimeEpochUs: myId.startTimeEpochUs,
            logPath: paths.logFileURL(for: "amb1").path,
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: .builtIn,
            manifestSHA256: "abc",
            startedAtEpochSec: Date().timeIntervalSince1970
        )
        try AtomicFileWriter.writePrivate(try JSONEncoder().encode(ambState), to: paths.pidStateURL(for: "amb1"))
        let recSup = InstanceSupervisor(paths: paths, ownerTag: "app")
        try recSup.reconcileOnStartup()
        recSup.handleProcessExit(
            instanceId: "amb1",
            generation: 9,
            identity: myId,
            exitKind: .adoptedExitedUnknownStatus
        )
        // Because getpid() is still alive, ambiguous record is NOT deleted on false exit callback.
        XCTAssertEqual(try recSup.readPidState(instanceId: "amb1")?.state, .ambiguous)
        recSup.beginShutdown()

        // Non-transient retry failure (missing instance) does not re-enter backoff.
        let sup3 = InstanceSupervisor(paths: paths, ownerTag: "app")
        let ep = sup3.currentRetryEpoch("missing-id")
        sup3.runScheduledRetry(instanceId: "missing-id", expectedEpoch: ep)
        XCTAssertFalse(sup3.isInBackoff(instanceId: "missing-id"))
        XCTAssertThrowsError(try sup3.restart(instanceId: "missing-id"))
        XCTAssertThrowsError(try sup3.stopAndRemove(instanceId: "missing-id"))
    }

    func testPreSpawnReadFailureUnwindsReservationAndSpawnOverflowFailsClosed() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let srv = root.appendingPathComponent("prespawn.py")
        try FakeSOCKS5Fixture.writeScript(at: srv, port: port)
        try InstanceStore(paths: paths).create(makeInstance(id: "ps1", port: port, executable: srv.path))

        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        sup.beforeSpawnHook = {
            chmod(paths.instancesFileURL.path, 0o000)
        }
        XCTAssertThrowsError(try sup.start(instanceId: "ps1"))
        chmod(paths.instancesFileURL.path, 0o600)
        // Reservation was cleanly unwound on pre-spawn failure so no stranded starting/ambiguous record remains.
        XCTAssertNil(try sup.readPidState(instanceId: "ps1"))
        sup.beforeSpawnHook = nil
        try sup.reconcileOnStartup()
        let started = try sup.start(instanceId: "ps1")
        XCTAssertEqual(started.state, .running)
        try sup.stop(instanceId: "ps1")

        // Fail-closed descriptor isolation when child fd buffer overflows (R4-P2-07).
        piply_test_set_fd_buf_cap_override(1)
        defer { piply_test_set_fd_buf_cap_override(0) }
        let req = GatedSpawnRequest(
            executablePath: "/usr/bin/true",
            arguments: [],
            workingDirectory: "/tmp",
            environment: ["PATH": "/usr/bin:/bin"],
            logPath: "",
            discardStdio: true
        )
        XCTAssertThrowsError(try GatedSpawner().begin(request: req)) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .runtimeError)
        }
    }

    func testLegacyRowIdentityAndPortConflictRetryTerminal() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let port = try FakeSOCKS5Fixture.allocateFreePort()
        let srv = root.appendingPathComponent("leg.py")
        try FakeSOCKS5Fixture.writeScript(at: srv, port: port)
        let store = InstanceStore(paths: paths)
        // Write a legacy row with nil rowUid directly to instances.json.
        let legacy = InstanceDefinition(
            id: "leg1",
            name: "Legacy",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: port),
            executableOverride: srv.path
        )
        let file = InstanceRegistryFile(revision: 1, instances: [legacy])
        try AtomicFileWriter.writePrivate(try JSONEncoder().encode(file), to: paths.instancesFileURL)

        let stamped = try store.ensureRowIdentity(id: "leg1")
        let oldUid = try XCTUnwrap(stamped.rowUid)
        // Replace row before stop -> stop with oldUid fails closed without stopping replacement.
        _ = try store.remove(id: "leg1")
        try store.create(makeInstance(id: "leg1", port: port, executable: srv.path))
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        let replacement = try sup.start(instanceId: "leg1")
        defer { try? sup.stop(instanceId: "leg1") }
        XCTAssertThrowsError(try sup.stop(instanceId: "leg1", expectedRowUid: oldUid)) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict)
        }
        XCTAssertEqual(try sup.readPidState(instanceId: "leg1")?.pid, replacement.pid)

        // Port conflict during scheduled retry is terminal (does not re-enter backoff, R4-P2-04).
        let busy = try RoutingTCPHTTPServer { _ in
            FakeHTTPResponse(statusCode: 200, contentType: "text/plain", body: Data())
        }
        defer { busy.close() }
        var conflictInst = makeInstance(id: "pc1", port: busy.port, executable: srv.path)
        conflictInst.desiredState = .running
        try store.create(conflictInst)
        let ep = sup.currentRetryEpoch("pc1")
        sup.runScheduledRetry(instanceId: "pc1", expectedEpoch: ep)
        XCTAssertFalse(sup.isInBackoff(instanceId: "pc1"))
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

private final class LockedInt32: @unchecked Sendable {
    private let lock = NSLock()
    private var val: Int32 = 0
    func set(_ next: Int32) { lock.lock(); val = next; lock.unlock() }
    func get() -> Int32 { lock.lock(); defer { lock.unlock() }; return val }
}
