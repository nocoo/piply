import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class CapabilityAndLeaseRound3Tests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-r3cap-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testRevokedOwnerWriteLeaseBlocksStaleWritesAfterTimedOutDrain() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let lease = OwnerWriteLease()
        let cfgStore = ConfigStore(paths: paths, writeLease: lease)
        let instStore = InstanceStore(paths: paths, writeLease: lease)
        let trustStore = TrustStore(paths: paths, writeLease: lease)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let server = try ControlSocketServer(socketURL: paths.socketURL) { req in
            entered.signal()
            _ = release.wait(timeout: .now() + 2.0)
            return ControlRPCResponse(
                requestId: req.requestId, exitCode: 0, stdout: "late\n", stderr: "", status: .completed
            )
        }
        try server.start()
        defer { release.signal(); server.stop() }

        let client = ControlSocketClient()
        DispatchQueue.global().async {
            let req = ControlRPCRequest(requestId: "slow-drain", command: "ls", arguments: [])
            _ = try? client.send(request: req, socketURL: paths.socketURL, timeoutSec: 3.0)
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2.0), .success)
        XCTAssertFalse(server.beginShutdownAndDrain(timeoutSec: 0.15))

        lease.revoke()
        XCTAssertThrowsError(try cfgStore.modify { $0.quitPolicy = .detach }) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict)
        }
        let sample = InstanceDefinition(
            id: "fenced1",
            name: "Fenced",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "h"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 47961)
        )
        XCTAssertThrowsError(try instStore.create(sample)) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict)
        }
        XCTAssertThrowsError(try trustStore.saveEntry(PluginTrustEntry(
            pluginId: "u1", manifestSHA256: "a", resolvedExecutable: "/bin/true", trustedAtEpochSec: 1
        ))) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict)
        }
        let secondLease = OwnerWriteLease()
        try InstanceStore(paths: paths, writeLease: secondLease).create(sample)
        XCTAssertNotNil(try InstanceStore(paths: paths).get(id: "fenced1"))
    }

    func testIncompleteLaunchMetadataMalformedFlowsAndAcceptanceReceiptEnforcement() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let yamabiko = try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")
        let candidateBin = root.appendingPathComponent("cand-yamabiko")
        try AtomicFileWriter.writePrivate(Data("binary-v1".utf8), to: candidateBin)

        let postHits = LockedBox(0)
        let srv = try makeFixtureServer(postHits: postHits)
        defer { srv.close() }
        let inst = InstanceDefinition(
            id: "r3cap1",
            name: "R3 Cap 1",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 47965),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: srv.port))
        )
        let store = UpgradeAcceptanceStore(paths: paths)
        let engine = CapabilityEngine(prover: PassProver(), acceptanceStore: store)
        let incomplete = makeState(inst: inst, plugin: yamabiko, exe: candidateBin.path, launchId: nil, mode: nil)
        let complete = makeState(
            inst: inst, plugin: yamabiko, exe: candidateBin.path, launchId: "lid-1", mode: "template"
        )

        XCTAssertThrowsError(
            try engine.planExitSwitch(plugin: yamabiko, instance: inst, exitName: "us2", pinnedState: nil)
        ) { XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict) }
        XCTAssertThrowsError(
            try engine.planExitSwitch(plugin: yamabiko, instance: inst, exitName: "us2", pinnedState: incomplete)
        ) { XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict) }
        let unverifiedCaps = engine.availableCapabilities(
            plugin: yamabiko, instance: inst, hasVerifiedIdentity: true, pinnedState: complete
        )
        XCTAssertEqual(unverifiedCaps.first { $0.operationId == "exits.select" }?.supported, false)
        XCTAssertThrowsError(
            try engine.planExitSwitch(plugin: yamabiko, instance: inst, exitName: "us2", pinnedState: complete)
        ) { XCTAssertEqual(($0 as? PiplyError)?.code, .capabilityUnsupported) }

        try assertReceiptFlowsAndBinaryReplacement(
            fixture: ReceiptFixture(
                store: store,
                engine: engine,
                yamabiko: yamabiko,
                inst: inst,
                complete: complete,
                candidateBin: candidateBin,
                postHits: postHits
            )
        )
    }

    fileprivate struct ReceiptFixture {
        let store: UpgradeAcceptanceStore
        let engine: CapabilityEngine
        let yamabiko: LoadedPlugin
        let inst: InstanceDefinition
        let complete: RuntimePidState
        let candidateBin: URL
        let postHits: LockedBox<Int>
    }

    private func assertReceiptFlowsAndBinaryReplacement(fixture: ReceiptFixture) throws {
        let sha = try XCTUnwrap(UpgradeAcceptanceStore.fileSHA256Hex(atPath: fixture.candidateBin.path))
        try fixture.store.saveReceipt(UpgradeAcceptanceReceipt(
            pluginId: "yamabiko",
            candidatePath: fixture.candidateBin.path,
            candidateSHA256: sha,
            manifestSHA256: fixture.yamabiko.manifestSHA256,
            wireVersion: "5",
            versionHeader: "yamabiko v1 wire=5"
        ))
        let verifiedCaps = fixture.engine.availableCapabilities(
            plugin: fixture.yamabiko, instance: fixture.inst, hasVerifiedIdentity: true, pinnedState: fixture.complete
        )
        XCTAssertEqual(verifiedCaps.first { $0.operationId == "exits.select" }?.supported, true)
        XCTAssertThrowsError(try fixture.engine.planFlowCut(
            plugin: fixture.yamabiko, instance: fixture.inst, pattern: "example.com", pinnedState: fixture.complete
        )) { XCTAssertEqual(($0 as? PiplyError)?.code, .runtimeError) }

        let plan = try fixture.engine.planExitSwitch(
            plugin: fixture.yamabiko, instance: fixture.inst, exitName: "us2", pinnedState: fixture.complete
        )
        var stopping = fixture.complete
        stopping.state = .stopping
        let stoppingState = stopping
        let stoppingCtx = MutationExecutionContext(
            expectedIdentity: fixture.complete.identity, pinnedState: fixture.complete
        ) { stoppingState }
        XCTAssertThrowsError(try fixture.engine.executeExitSwitch(
            plan: plan,
            plugin: fixture.yamabiko,
            instance: fixture.inst,
            confirmedExternalWrite: true,
            context: stoppingCtx
        )) { XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict) }
        XCTAssertEqual(fixture.postHits.get(), 0)

        try AtomicFileWriter.writePrivate(Data("binary-v2-replaced".utf8), to: fixture.candidateBin)
        let okCtx = MutationExecutionContext(expectedIdentity: fixture.complete.identity, pinnedState: fixture.complete)
        XCTAssertThrowsError(try fixture.engine.executeExitSwitch(
            plan: plan, plugin: fixture.yamabiko, instance: fixture.inst, confirmedExternalWrite: true, context: okCtx
        )) { XCTAssertEqual(($0 as? PiplyError)?.code, .capabilityUnsupported) }
        XCTAssertEqual(fixture.postHits.get(), 0)
    }

    func testCommitBarrierBlocksMidModifyRevocationWaitsInFlightAndCoversTrust() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let lease = OwnerWriteLease()
        let cfgStore = ConfigStore(paths: paths, writeLease: lease)

        // Revoking lease inside modify before save must abort commit and leave disk unchanged (R4-P1-03).
        XCTAssertThrowsError(try cfgStore.modify { cfg in
            cfg.quitPolicy = .detach
            lease.revoke()
        }) { XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict) }
        XCTAssertEqual(try ConfigStore(paths: paths).load().quitPolicy, .stop)

        // PluginRegistry.trustUserPlugin respects owner write lease.
        let reg = PluginRegistry(paths: paths, writeLease: lease)
        XCTAssertThrowsError(try reg.trustUserPlugin(id: "yamabiko", resolvedExecutable: "/usr/bin/true")) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict)
        }

        // revokeAndDrain waits for an active in-flight commit section before returning.
        let barrier = OwnerWriteLease()
        let entered = DispatchSemaphore(value: 0)
        let allowFinish = DispatchSemaphore(value: 0)
        let drainedBox = LockedBox(false)
        DispatchQueue.global().async {
            try? barrier.withWriteAuthority {
                entered.signal()
                allowFinish.wait()
            }
        }
        entered.wait()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) { allowFinish.signal() }
        drainedBox.modify { $0 = barrier.revokeAndDrain(timeoutSec: 2.0) }
        XCTAssertTrue(drainedBox.get())
    }

    func testNilReloadFailsClosedDefaultEngineEnforcesAcceptanceAndNullFlowsRejected() throws {
        let (srv, fixture) = try makeAcceptedFixture()
        defer { srv.close() }
        let plan = try fixture.engine.planExitSwitch(
            plugin: fixture.yamabiko, instance: fixture.inst, exitName: "us2", pinnedState: fixture.complete
        )
        // First reload returning nil fails closed with requestConflict and zero POSTs (R4-P1-04).
        let nilFirstCtx = MutationExecutionContext(
            expectedIdentity: fixture.complete.identity, pinnedState: fixture.complete
        ) { nil }
        XCTAssertThrowsError(try fixture.engine.executeExitSwitch(
            plan: plan,
            plugin: fixture.yamabiko,
            instance: fixture.inst,
            confirmedExternalWrite: true,
            context: nilFirstCtx
        )) { XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict) }

        // Second reload (pre-write) returning nil also fails closed before sending bytes.
        let calls = LockedBox(0)
        let nilSecondCtx = MutationExecutionContext(
            expectedIdentity: fixture.complete.identity, pinnedState: fixture.complete
        ) {
            var count = 0
            calls.modify { $0 += 1; count = $0 }
            return count == 1 ? fixture.complete : nil
        }
        XCTAssertThrowsError(try fixture.engine.executeExitSwitch(
            plan: plan,
            plugin: fixture.yamabiko,
            instance: fixture.inst,
            confirmedExternalWrite: true,
            context: nilSecondCtx
        )) { XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict) }
        XCTAssertEqual(fixture.postHits.get(), 0)

        // Default engine with nil acceptanceStore must fail closed on yamabiko mutations & availability (R4-P1-05).
        let defaultEngine = CapabilityEngine(prover: PassProver())
        let avail = defaultEngine.availableCapabilities(
            plugin: fixture.yamabiko, instance: fixture.inst, hasVerifiedIdentity: true, pinnedState: fixture.complete
        )
        XCTAssertEqual(avail.first { $0.operationId == "exits.select" }?.supported, false)
        XCTAssertThrowsError(try defaultEngine.planExitSwitch(
            plugin: fixture.yamabiko, instance: fixture.inst, exitName: "us2", pinnedState: fixture.complete
        )) { XCTAssertEqual(($0 as? PiplyError)?.code, .capabilityUnsupported) }
    }

    func testCLIFlowsRejectsNullRequiredFlowsArray() throws {
        let nullSrv = try RoutingTCPHTTPServer { _ in
            FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data(#"{"flows":null}"#.utf8))
        }
        defer { nullSrv.close() }
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        let addRes = CLIRouter.execute(
            arguments: [
                "add", "--id", "nf1", "--plugin", "yamabiko", "--config-mode", "template",
                "--socks", "127.0.0.1:47891", "--control", "127.0.0.1:\(nullSrv.port)", "--executable", "/usr/bin/true"
            ],
            environment: env
        )
        XCTAssertEqual(addRes.exitCode, 0)
        let flowsRes = CLIRouter.execute(arguments: ["flows", "nf1", "--json"], environment: env)
        XCTAssertNotEqual(flowsRes.exitCode, 0)
        XCTAssertTrue(flowsRes.stdout.contains("\"ok\":false"))
    }
}

private extension CapabilityAndLeaseRound3Tests {
    func makeAcceptedFixture() throws -> (RoutingTCPHTTPServer, ReceiptFixture) {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let yamabiko = try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")
        let postHits = LockedBox(0)
        let srv = try makeFixtureServer(postHits: postHits)
        let candidateBin = root.appendingPathComponent("cand-r4")
        try AtomicFileWriter.writePrivate(Data("binary-r4".utf8), to: candidateBin)
        let inst = InstanceDefinition(
            id: "r4c1",
            name: "R4C1",
            pluginId: "yamabiko",
            configSource: .externalConfig(ExternalConfigSource(path: "/tmp/dummy.toml")),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 47919),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: srv.port))
        )
        let complete = makeState(
            inst: inst, plugin: yamabiko, exe: candidateBin.path, launchId: "l-r4", mode: "externalConfig"
        )
        let store = UpgradeAcceptanceStore(paths: paths)
        let sha = try XCTUnwrap(UpgradeAcceptanceStore.fileSHA256Hex(atPath: candidateBin.path))
        try store.saveReceipt(UpgradeAcceptanceReceipt(
            pluginId: "yamabiko",
            candidatePath: candidateBin.path,
            candidateSHA256: sha,
            manifestSHA256: yamabiko.manifestSHA256,
            wireVersion: "8",
            versionHeader: "yamabiko v7 wire=8"
        ))
        let engine = CapabilityEngine(prover: PassProver(), acceptanceStore: store)
        let fixture = ReceiptFixture(
            store: store,
            engine: engine,
            yamabiko: yamabiko,
            inst: inst,
            complete: complete,
            candidateBin: candidateBin,
            postHits: postHits
        )
        return (srv, fixture)
    }

    func makeFixtureServer(postHits: LockedBox<Int>) throws -> RoutingTCPHTTPServer {
        try RoutingTCPHTTPServer { req in
            if req.hasPrefix("GET /status ") {
                let body = #"{"active":"us1","exits":["us1","us2"]}"#
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data(body.utf8))
            }
            if req.hasPrefix("GET /flows ") {
                let body = #"{"flows":["scalar-row",{"id":"f1","name":123}]}"#
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data(body.utf8))
            }
            if req.hasPrefix("POST /switch") {
                postHits.modify { $0 += 1 }
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data("{}".utf8))
            }
            return FakeHTTPResponse(statusCode: 404, contentType: "text/plain", body: Data("nf".utf8))
        }
    }

    func makeState(
        inst: InstanceDefinition,
        plugin: LoadedPlugin,
        exe: String,
        launchId: String?,
        mode: String?
    ) -> RuntimePidState {
        RuntimePidState(
            instanceId: inst.id,
            state: .running,
            operationId: "op1",
            generation: 1,
            owner: "app",
            pid: getpid(),
            pgid: getpgid(0),
            sid: getsid(0),
            uid: getuid(),
            executablePath: exe,
            expectedExecutablePath: exe,
            startTimeEpochUs: 1,
            logPath: "/tmp/r3.log",
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: plugin.source,
            manifestSHA256: plugin.manifestSHA256,
            startedAtEpochSec: 1,
            launchId: launchId,
            pinnedConfigMode: mode,
            pinnedEndpointsResolved: launchId != nil,
            pinnedMetricsEndpoint: nil,
            pinnedControlEndpoint: inst.controlEndpoint,
            executableSHA256: UpgradeAcceptanceStore.fileSHA256Hex(atPath: exe)
        )
    }
}

private struct PassProver: PeerIdentityProving {
    func verifyConnectedPeer(fd: Int32, endpoint: LocalEndpoint, expectedIdentity: ProcessIdentity) throws {}
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var val: T
    init(_ initial: T) { val = initial }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return val }
    func modify(_ body: (inout T) -> Void) { lock.lock(); body(&val); lock.unlock() }
}
