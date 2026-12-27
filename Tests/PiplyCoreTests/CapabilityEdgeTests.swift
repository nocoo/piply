import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class CapabilityEdgeTests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-cedge-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testLocalHTTPTransportMalformedResponsesAndModelEquatable() throws {
        let req1 = LocalHTTPRequest(method: "GET", path: "/a", headers: [("X-Test", "1")])
        let req2 = LocalHTTPRequest(method: "GET", path: "/a", headers: [("X-Test", "1")])
        XCTAssertEqual(req1, req2)

        let transport = LocalHTTPTransport()
        // Multi-chunk Content-Length happy path.
        let okSrv = try ScriptedTCPHTTPServer(chunks: [
            Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 10\r\n\r\nhello".utf8),
            Data("world".utf8)
        ])
        defer { okSrv.close() }
        let okResp = try transport.send(
            request: LocalHTTPRequest(method: "GET", path: "/", timeoutMs: 1500, maxResponseBytes: 64),
            endpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: okSrv.port))
        )
        XCTAssertEqual(okResp.contentType, "application/json")
        XCTAssertEqual(String(bytes: okResp.body, encoding: .utf8), "helloworld")

        // Malformed status line, invalid Content-Length, bad chunk size, bad chunk terminator, EOF cap.
        let badPayloads: [[Data]] = [
            [Data("GARBAGE\r\n\r\n".utf8)],
            [Data("HTTP/1.1 200 OK\r\nContent-Length: nope\r\n\r\n".utf8)],
            [Data("HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\nshort".utf8)],
            [Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nZZ\r\n".utf8)],
            [Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nabXX".utf8)],
            [Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nff\r\n".utf8)],
            [Data("HTTP/1.1 200 OK\r\n\r\n".utf8) + Data(repeating: 65, count: 100)]
        ]
        for chunks in badPayloads {
            let srv = try ScriptedTCPHTTPServer(chunks: chunks)
            defer { srv.close() }
            XCTAssertThrowsError(try transport.send(
                request: LocalHTTPRequest(method: "GET", path: "/", timeoutMs: 1000, maxResponseBytes: 32),
                endpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: srv.port))
            ))
        }
    }

    func testPeerIdentityProverUnixSuccessAndAllFailureBranches() throws {
        let inspector = DarwinProcessInspector()
        let prover = DarwinPeerIdentityProver(inspector: inspector)
        let myIdent = try XCTUnwrap(inspector.liveIdentity(pid: getpid()))

        let sockPath = root.appendingPathComponent("ok.sock").path
        let unixSrv = try ScriptedUnixHTTPServer(
            path: sockPath,
            response: Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8)
        )
        defer { unixSrv.close() }
        let unixEp = LocalEndpoint.unixSocket(sockPath)
        let resp = try LocalHTTPTransport().send(
            request: LocalHTTPRequest(method: "POST", path: "/quit", timeoutMs: 1500, maxResponseBytes: 64),
            endpoint: unixEp
        ) { fd in
            try prover.verifyConnectedPeer(fd: fd, endpoint: unixEp, expectedIdentity: myIdent)
        }
        XCTAssertEqual(resp.statusCode, 200)

        // Synthetic inspector covering nil creds, wrong UID, nil tuple, unestablished TCP, and drift.
        let emptyProver = DarwinPeerIdentityProver(inspector: MockPeerInspector(mode: .empty))
        XCTAssertThrowsError(try emptyProver.verifyConnectedPeer(fd: -1, endpoint: unixEp, expectedIdentity: myIdent))
        let badUidProver = DarwinPeerIdentityProver(inspector: MockPeerInspector(mode: .wrongUID))
        XCTAssertThrowsError(try badUidProver.verifyConnectedPeer(fd: -1, endpoint: unixEp, expectedIdentity: myIdent))

        let tcpEp = LocalEndpoint.loopbackTCP(HostPort(host: "127.0.0.1", port: 9999))
        let noTuple = DarwinPeerIdentityProver(inspector: MockPeerInspector(mode: .noTuple(myIdent)))
        XCTAssertThrowsError(try noTuple.verifyConnectedPeer(fd: -1, endpoint: tcpEp, expectedIdentity: myIdent))
        let drift = DarwinPeerIdentityProver(inspector: MockPeerInspector(mode: .drift(myIdent)))
        XCTAssertThrowsError(try drift.verifyConnectedPeer(fd: -1, endpoint: tcpEp, expectedIdentity: myIdent))
    }

    func testCapabilityEngineActiveProbeSensitiveReadDriftsAndDoctorModes() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let plugin = try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")

        let metricsSrv = try RoutingTCPHTTPServer { _ in
            FakeHTTPResponse(
                statusCode: 200,
                contentType: "application/json",
                body: Data("{\"bytes_up\":-5,\"secured\":\"yes\",\"hops\":[]}".utf8)
            )
        }
        defer { metricsSrv.close() }
        let ctrlSrv = try makeEdgeControlServer()
        defer { ctrlSrv.close() }

        let inst = InstanceDefinition(
            id: "edge1",
            name: "Edge 1",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 46101),
            metricsEndpoint: HostPort(host: "127.0.0.1", port: metricsSrv.port),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: ctrlSrv.port))
        )
        let engine = CapabilityEngine()

        // Active probe + sensitive read explicitly invoked.
        let nodes = try engine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "exits.probeTargets",
            policy: .explicitActiveProbe
        )
        XCTAssertEqual(nodes.outcome, .ok)
        let logs = try engine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "remoteLogs",
            inputs: ["cursor": "c1"],
            policy: .explicitSensitiveRead
        )
        XCTAssertEqual(logs.projected["last"], .string("c2"))

        // Passive doctor reports drift (metrics), invalid (status bad JSON), and unexpected status (flows 503).
        let doctor = engine.runPassiveDoctor(plugin: plugin, instance: inst, budgetSec: 5.0)
        XCTAssertTrue(doctor.results.contains { $0.operationId == "telemetry.metrics" && $0.status == .drift })
        XCTAssertTrue(doctor.results.contains { $0.operationId == "telemetry.status" && $0.status == .invalid })
        let exhausted = engine.runPassiveDoctor(plugin: plugin, instance: inst, budgetSec: -1.0)
        XCTAssertTrue(exhausted.budgetExhausted)
    }

    func testCapabilityEngineValidationErrorPaths() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let plugin = try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")
        let noCtrl = InstanceDefinition(
            id: "noctrl",
            name: "No Ctrl",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 46102)
        )
        let engine = CapabilityEngine()

        // Unknown op, missing endpoint, missing identity on mutation, missing required query input.
        XCTAssertThrowsError(try engine.invoke(
            plugin: plugin,
            instance: noCtrl,
            operationId: "nope",
            policy: .passiveOnly
        ))
        XCTAssertThrowsError(try engine.invoke(
            plugin: plugin,
            instance: noCtrl,
            operationId: "telemetry.status",
            policy: .passiveOnly
        ))
        let withCtrl = InstanceDefinition(
            id: "wctrl",
            name: "W Ctrl",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 46103),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: 1))
        )
        let myIdent = try XCTUnwrap(DarwinProcessInspector().liveIdentity(pid: getpid()))
        let acceptedEngine = try makeAcceptedCapabilityEngine(
            paths: paths,
            plugin: plugin,
            executablePath: myIdent.executablePath
        )
        assertMutationGuards(engine: acceptedEngine, plugin: plugin, instance: withCtrl, identity: myIdent)

        let unavail = engine.runPassiveDoctor(plugin: plugin, instance: noCtrl, budgetSec: 5.0)
        XCTAssertTrue(unavail.results.allSatisfy { $0.status == .unavailable })
        let connRefused = engine.runPassiveDoctor(plugin: plugin, instance: withCtrl, budgetSec: 5.0)
        XCTAssertTrue(connRefused.results.allSatisfy { $0.status == .unavailable })
    }

    private func assertMutationGuards(
        engine: CapabilityEngine,
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        identity: ProcessIdentity
    ) {
        let runningState = makeRunningPidState(instance: instance, plugin: plugin, identity: identity)
        let mismatchedIdentity = ProcessIdentity(
            pid: identity.pid + 1,
            pgid: identity.pgid,
            sid: identity.sid,
            uid: identity.uid,
            startTimeEpochUs: identity.startTimeEpochUs + 1,
            executablePath: identity.executablePath
        )
        XCTAssertThrowsError(try engine.invoke(
            plugin: plugin,
            instance: instance,
            operationId: "exits.select",
            inputs: ["exitName": "us1"],
            policy: .explicitMutation,
            expectedIdentity: mismatchedIdentity,
            pinnedState: runningState
        )) { err in XCTAssertEqual((err as? PiplyError)?.code, .identityUnverified) }
        XCTAssertThrowsError(try engine.invoke(
            plugin: plugin,
            instance: instance,
            operationId: "exits.select",
            inputs: [:],
            policy: .explicitMutation,
            expectedIdentity: identity,
            pinnedState: runningState
        )) { err in XCTAssertEqual((err as? PiplyError)?.code, .invalidArgs) }
    }

    private func makeRunningPidState(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        identity: ProcessIdentity
    ) -> RuntimePidState {
        RuntimePidState(
            instanceId: instance.id,
            state: .running,
            operationId: "op-edge",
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
            launchId: "launch-edge",
            pinnedConfigMode: "template",
            pinnedEndpointsResolved: true,
            pinnedMetricsEndpoint: nil,
            pinnedControlEndpoint: instance.controlEndpoint,
            executableSHA256: UpgradeAcceptanceStore.fileSHA256Hex(atPath: identity.executablePath)
        )
    }

    private func makeEdgeControlServer() throws -> RoutingTCPHTTPServer {
        try RoutingTCPHTTPServer { req in
            if req.hasPrefix("GET /nodes ") {
                let body = Data("{\"nodes\":[]}".utf8)
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: body)
            }
            if req.hasPrefix("GET /logs?after=c1 ") {
                let body = Data("{\"lines\":[\"line1\"],\"last\":\"c2\"}".utf8)
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: body)
            }
            if req.hasPrefix("GET /status ") {
                let body = Data("{bad json".utf8)
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: body)
            }
            return FakeHTTPResponse(statusCode: 503, contentType: "text/plain", body: Data("err".utf8))
        }
    }
}

private final class MockPeerInspector: ProcessInspecting, @unchecked Sendable {
    enum Mode {
        case empty
        case wrongUID
        case noTuple(ProcessIdentity)
        case drift(ProcessIdentity)
    }

    private let mode: Mode
    private let lock = NSLock()
    private var liveCalls = 0

    init(mode: Mode) { self.mode = mode }

    func liveIdentity(pid: Int32) -> ProcessIdentity? {
        lock.lock()
        liveCalls += 1
        let call = liveCalls
        lock.unlock()
        switch mode {
        case .empty, .wrongUID:
            return nil
        case let .noTuple(ident):
            return ident
        case let .drift(ident):
            return call == 1 ? ident : nil
        }
    }

    func listeningSockets(pid: Int32) -> [ListeningSocketInfo] { [] }
    func isListenerOwned(endpoint: HostPort, expectedPid: Int32) -> Bool { false }
    func hasEstablishedTCPPeer(pid: Int32, expectedTuple: EstablishedTCPTuple) -> Bool {
        if case .drift = mode { return true }
        return false
    }

    func reversedPeerTCPTuple(clientFd: Int32) -> EstablishedTCPTuple? {
        if case .drift = mode {
            return EstablishedTCPTuple(
                family: AF_INET,
                localAddress: "127.0.0.1",
                localPort: 1,
                foreignAddress: "127.0.0.1",
                foreignPort: 2
            )
        }
        return nil
    }

    func unixPeerCredentials(fd: Int32) -> UnixPeerCredentials? {
        if case .wrongUID = mode { return UnixPeerCredentials(pid: 1, uid: getuid() + 1) }
        return nil
    }
}
