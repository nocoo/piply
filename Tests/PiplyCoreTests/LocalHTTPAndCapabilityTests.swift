import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class LocalHTTPAndCapabilityTests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-cap-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testLocalHTTPTransportHandlesContentLengthChunkedEOFAndUnix() throws {
        let transport = LocalHTTPTransport()
        let chunkedServer = try ScriptedTCPHTTPServer(chunks: [
            Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: application/json\r\n\r\n".utf8),
            Data("4;ext=1\r\n{\"a\"".utf8),
            Data("\r\n5\r\n:123}\r\n0\r\n\r\n".utf8)
        ])
        defer { chunkedServer.close() }
        let r1 = try transport.send(
            request: LocalHTTPRequest(method: "GET", path: "/chunk", timeoutMs: 2000, maxResponseBytes: 1024),
            endpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: chunkedServer.port))
        )
        XCTAssertEqual(r1.statusCode, 200)
        XCTAssertEqual(String(bytes: r1.body, encoding: .utf8), "{\"a\":123}")

        let sockPath = root.appendingPathComponent("ctrl.sock").path
        let unixServer = try ScriptedUnixHTTPServer(
            path: sockPath,
            response: Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nstopping".utf8)
        )
        defer { unixServer.close() }
        let r2 = try transport.send(
            request: LocalHTTPRequest(method: "POST", path: "/quit", timeoutMs: 2000, maxResponseBytes: 1024),
            endpoint: .unixSocket(sockPath)
        )
        XCTAssertEqual(r2.statusCode, 200)
        XCTAssertEqual(String(bytes: r2.body, encoding: .utf8), "stopping")
        XCTAssertTrue(unixServer.capturedRequest().contains("Host: localhost\r\n"))
    }

    func testLocalHTTPTransportGuardsNonLoopbackRedirectSizeCapAndPreWrite() throws {
        let transport = LocalHTTPTransport()
        XCTAssertThrowsError(try transport.send(
            request: LocalHTTPRequest(method: "GET", path: "/", timeoutMs: 500, maxResponseBytes: 1024),
            endpoint: .loopbackTCP(HostPort(host: "192.168.1.5", port: 8080))
        )) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .forbiddenBind)
        }

        let redirSrv = try ScriptedTCPHTTPServer(chunks: [
            Data("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/evil\r\nContent-Length: 0\r\n\r\n".utf8)
        ])
        defer { redirSrv.close() }
        let redirResp = try transport.send(
            request: LocalHTTPRequest(method: "GET", path: "/", timeoutMs: 1000, maxResponseBytes: 1024),
            endpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: redirSrv.port))
        )
        XCTAssertEqual(redirResp.statusCode, 302)

        let bigSrv = try ScriptedTCPHTTPServer(chunks: [
            Data("HTTP/1.1 200 OK\r\nContent-Length: 200\r\n\r\n".utf8) + Data(repeating: 65, count: 200)
        ])
        defer { bigSrv.close() }
        XCTAssertThrowsError(try transport.send(
            request: LocalHTTPRequest(method: "GET", path: "/", timeoutMs: 1000, maxResponseBytes: 64),
            endpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: bigSrv.port))
        ))

        let zeroByteSrv = try ScriptedTCPHTTPServer(chunks: [
            Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8)
        ])
        defer { zeroByteSrv.close() }
        XCTAssertThrowsError(try transport.send(
            request: LocalHTTPRequest(method: "POST", path: "/switch?exit=us2", timeoutMs: 1000, maxResponseBytes: 128),
            endpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: zeroByteSrv.port))
        ) { _ in
            throw PiplyError(code: .identityUnverified, message: "peer proof failed")
        }) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .identityUnverified)
        }
        XCTAssertEqual(zeroByteSrv.capturedRequest(), "")
    }

    func testDarwinPeerIdentityProverVerifiesTCPAndUnixAndFailsClosed() throws {
        let inspector = DarwinProcessInspector()
        let prover = DarwinPeerIdentityProver(inspector: inspector)
        let myIdent = try XCTUnwrap(inspector.liveIdentity(pid: getpid()))
        let wrongIdent = ProcessIdentity(
            pid: myIdent.pid,
            pgid: myIdent.pgid,
            sid: myIdent.sid,
            uid: myIdent.uid,
            startTimeEpochUs: myIdent.startTimeEpochUs + 1,
            executablePath: myIdent.executablePath
        )

        let tcpSrv = try ScriptedTCPHTTPServer(chunks: [Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8)])
        defer { tcpSrv.close() }
        let tcpEndpoint = LocalEndpoint.loopbackTCP(HostPort(host: "127.0.0.1", port: tcpSrv.port))
        let transport = LocalHTTPTransport()
        let okResp = try transport.send(
            request: LocalHTTPRequest(method: "POST", path: "/quit", timeoutMs: 1500, maxResponseBytes: 128),
            endpoint: tcpEndpoint
        ) { fd in
            try prover.verifyConnectedPeer(fd: fd, endpoint: tcpEndpoint, expectedIdentity: myIdent)
        }
        XCTAssertEqual(okResp.statusCode, 200)

        let sockPath = root.appendingPathComponent("id.sock").path
        let unixSrv = try ScriptedUnixHTTPServer(
            path: sockPath,
            response: Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8)
        )
        defer { unixSrv.close() }
        let unixEndpoint = LocalEndpoint.unixSocket(sockPath)
        XCTAssertThrowsError(try transport.send(
            request: LocalHTTPRequest(method: "POST", path: "/quit", timeoutMs: 1500, maxResponseBytes: 128),
            endpoint: unixEndpoint
        ) { fd in
            try prover.verifyConnectedPeer(fd: fd, endpoint: unixEndpoint, expectedIdentity: wrongIdent)
        }) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .identityUnverified)
        }
        XCTAssertEqual(unixSrv.capturedRequest(), "")
    }

    func testCapabilityEnginePassiveDoctorEffectGuardsAndSafeRawSchema() throws {
        let plugin = try loadYamabikoPlugin()
        let metricsServer = try RoutingTCPHTTPServer { _ in
            let body = """
            {"rtt_ms":42.5,"loss_pct":0.0,"btlbw_mbps":85.2,"secured":true,\
            "hops":[{"name":"h1","secretHopKey":"HOP-SECRET-999"}],\
            "secretBlob":{"dyn.host.internal":"top-secret-token-value"}}
            """
            return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data(body.utf8))
        }
        defer { metricsServer.close() }
        let controlServer = try RoutingTCPHTTPServer { reqLine in
            if reqLine.hasPrefix("GET /status ") {
                let body = "{\"active\":\"us1\",\"version\":\"312.25\",\"exits\":[\"us1\",\"us2\"],"
                    + "\"stats\":{\"rtt_ms\":12.0,\"secretStat\":\"STAT-SECRET-888\"}}"
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data(body.utf8))
            }
            return FakeHTTPResponse(statusCode: 404, contentType: "text/plain", body: Data("disabled".utf8))
        }
        defer { controlServer.close() }
        let inst = makeYamabikoInstance(
            id: "y1",
            socksPort: 46001,
            metricsPort: metricsServer.port,
            controlPort: controlServer.port
        )
        let engine = CapabilityEngine()
        let doctor = engine.runPassiveDoctor(plugin: plugin, instance: inst, budgetSec: 5.0)
        // flows.list has autoSweep: false (P2-07), so automatic doctor sweep runs only metrics + status.
        XCTAssertEqual(doctor.results.count, 2)
        XCTAssertEqual(controlServer.recordedPaths().sorted(), ["/status"])

        let caps = engine.availableCapabilities(plugin: plugin, instance: inst, hasVerifiedIdentity: false)
        XCTAssertTrue(caps.contains { $0.operationId == "flows.cutById" && !$0.supported })
        XCTAssertTrue(caps.contains { $0.operationId == "exits.select" && !$0.supported })
        XCTAssertThrowsError(try engine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "exits.probeTargets",
            policy: .passiveOnly
        )) { err in XCTAssertEqual((err as? PiplyError)?.code, .capabilityUnsupported) }

        let rawMetrics = try engine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "telemetry.metrics",
            policy: .passiveOnly,
            includeSafeSchema: true
        )
        XCTAssertEqual(rawMetrics.projected["rttMs"], .double(42.5))
        let encoded = String(bytes: try JSONEncoder().encode(rawMetrics), encoding: .utf8) ?? ""
        XCTAssertFalse(encoded.contains("top-secret-token-value") || encoded.contains("HOP-SECRET-999"))
        XCTAssertFalse(encoded.contains("dyn.host.internal"))
        XCTAssertTrue(rawMetrics.schemaSummary.contains { $0.path == "secretBlob" && $0.valueType == "object" })
    }

    func testCapabilityEngineMutationsReconcileAndUnsupportedOps() throws {
        let plugin = try loadYamabikoPlugin()
        let myIdent = try XCTUnwrap(DarwinProcessInspector().liveIdentity(pid: getpid()))
        let controlServer = try makeMutationControlServer()
        defer { controlServer.close() }
        let inst = makeYamabikoInstance(id: "y2", socksPort: 46002, metricsPort: nil, controlPort: controlServer.port)
        let pinned = makeRunningPidState(instance: inst, plugin: plugin, identity: myIdent)
        let engine = try makeAcceptedEngine(plugin: plugin, exePath: myIdent.executablePath)
        let sw = try engine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "exits.select",
            inputs: ["exitName": "us 2"],
            policy: .explicitMutation,
            expectedIdentity: myIdent,
            pinnedState: pinned
        )
        XCTAssertEqual(sw.outcome, .pendingRestart)
        XCTAssertEqual(sw.reconciled?["activeExit"], .string("us1"))
        assertUnsupported(engine, plugin: plugin, inst: inst, opId: "flows.cutById", policy: .explicitMutation)
        assertUnsupported(engine, plugin: plugin, inst: inst, opId: "remoteConfig", policy: .explicitSensitiveRead)

        XCTAssertThrowsError(try engine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "flows.cutByName",
            inputs: ["name": ""],
            policy: .explicitMutation,
            expectedIdentity: myIdent,
            pinnedState: pinned
        )) { err in XCTAssertEqual((err as? PiplyError)?.code, .invalidArgs) }

        let cut = try engine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "flows.cutByName",
            inputs: ["name": "example.com"],
            policy: .explicitMutation,
            expectedIdentity: myIdent,
            pinnedState: pinned
        )
        XCTAssertEqual(cut.outcome, .applied)
        XCTAssertEqual(cut.projected["closed"], .int(3))
        let quit = try engine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "lifecycle.gracefulQuit",
            policy: .explicitMutation,
            expectedIdentity: myIdent,
            pinnedState: pinned,
            mutationContext: .gracefulQuitWhileStopping
        )
        XCTAssertEqual(quit.outcome, .applied)
    }

    func testCapabilityEngineSupportsNonYamabikoSyntheticPluginWithJSONBody() throws {
        let plugin = try makeSyntheticJSONPlugin()
        let srv = try RoutingTCPHTTPServer { _ in
            FakeHTTPResponse(
                statusCode: 200,
                contentType: "application/json",
                body: Data("{\"nested\":{\"selected\":\"eu-west\"}}".utf8)
            )
        }
        defer { srv.close() }
        let inst = InstanceDefinition(
            id: "s1",
            name: "S1",
            pluginId: "synth-proxy",
            configSource: .none(arguments: [:]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 46009),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: srv.port))
        )
        let myIdent = try XCTUnwrap(DarwinProcessInspector().liveIdentity(pid: getpid()))
        let pinned = makeRunningPidState(instance: inst, plugin: plugin, identity: myIdent)
        let res = try CapabilityEngine().invoke(
            plugin: plugin,
            instance: inst,
            operationId: "exits.select",
            inputs: ["exitName": "eu-west"],
            policy: .explicitMutation,
            expectedIdentity: myIdent,
            pinnedState: pinned
        )
        XCTAssertEqual(res.outcome, .applied)
        XCTAssertEqual(res.projected["selected"], .string("eu-west"))
        XCTAssertTrue(srv.lastRawRequest().contains("\"target\":\"eu-west\""))
    }
}

private extension LocalHTTPAndCapabilityTests {
    func makeAcceptedEngine(plugin: LoadedPlugin, exePath: String) throws -> CapabilityEngine {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        return try makeAcceptedCapabilityEngine(paths: paths, plugin: plugin, executablePath: exePath)
    }

    func makeRunningPidState(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        identity: ProcessIdentity
    ) -> RuntimePidState {
        RuntimePidState(
            instanceId: instance.id,
            state: .running,
            operationId: "op-local",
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
            launchId: "launch-local",
            pinnedConfigMode: "template",
            pinnedEndpointsResolved: true,
            pinnedMetricsEndpoint: instance.metricsEndpoint,
            pinnedControlEndpoint: instance.controlEndpoint,
            executableSHA256: UpgradeAcceptanceStore.fileSHA256Hex(atPath: identity.executablePath)
        )
    }

    func loadYamabikoPlugin() throws -> LoadedPlugin {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        return try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")
    }

    func makeYamabikoInstance(
        id: String,
        socksPort: Int,
        metricsPort: Int?,
        controlPort: Int
    ) -> InstanceDefinition {
        InstanceDefinition(
            id: id,
            name: id.uppercased(),
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: socksPort),
            metricsEndpoint: metricsPort.map { HostPort(host: "127.0.0.1", port: $0) },
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: controlPort))
        )
    }

    func assertUnsupported(
        _ engine: CapabilityEngine,
        plugin: LoadedPlugin,
        inst: InstanceDefinition,
        opId: String,
        policy: EffectPolicy,
        id: ProcessIdentity? = nil
    ) {
        XCTAssertThrowsError(try engine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: opId,
            policy: policy,
            expectedIdentity: id
        )) { err in XCTAssertEqual((err as? PiplyError)?.code, .capabilityUnsupported) }
    }

    func makeMutationControlServer() throws -> RoutingTCPHTTPServer {
        try RoutingTCPHTTPServer { reqLine in
            if reqLine.hasPrefix("POST /switch?exit=us%202 ") {
                return FakeHTTPResponse(statusCode: 202, contentType: "text/plain", body: Data("pending".utf8))
            }
            if reqLine.hasPrefix("GET /status ") {
                let body = "{\"active\":\"us1\",\"exits\":[\"us1\",\"us 2\"]}"
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data(body.utf8))
            }
            if reqLine.hasPrefix("POST /flows/cut?name=example.com ") {
                let body = Data("{\"closed\":3}".utf8)
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: body)
            }
            if reqLine.hasPrefix("GET /flows ") {
                let body = Data("{\"flows\":[]}".utf8)
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: body)
            }
            if reqLine.hasPrefix("POST /quit ") {
                return FakeHTTPResponse(statusCode: 200, contentType: "text/plain", body: Data("stopping".utf8))
            }
            return FakeHTTPResponse(statusCode: 404, contentType: "text/plain", body: Data("not found".utf8))
        }
    }

    func makeSyntheticJSONPlugin() throws -> LoadedPlugin {
        let synthDir = root.appendingPathComponent("synth")
        try FileManager.default.createDirectory(at: synthDir, withIntermediateDirectories: true)
        let manifestJSON = """
        {
          "schemaVersion": 1,
          "id": "synth-proxy",
          "name": "Synthetic Proxy",
          "summary": "Non-yamabiko plugin proving JSON body mutations.",
          "binary": { "executable": "/usr/bin/true" },
          "runtime": { "args": [], "configModes": ["none"], "logSink": { "mode": "hostManagedFile" } },
          "proxy": { "protocols": ["socks5"], "defaultHost": "127.0.0.1" },
          "health": { "probe": "socks5Handshake" },
          "endpoints": { "control": { "transport": "loopbackHttp", "optional": true } },
          "operations": [{
            "id": "exits.select",
            "endpointRef": "control",
            "effectClass": "mutation",
            "supported": true,
            "method": "POST",
            "pathTemplate": "/api/select",
            "bodyBinding": { "mode": "jsonObject", "fields": { "target": "exitName" } },
            "acceptedStatuses": [{ "code": 200, "outcome": "applied" }],
            "responseContentType": "application/json",
            "projection": [{ "key": "selected", "paths": ["nested.selected"], "valueType": "string", "required": true }]
          }]
        }
        """
        let manifestURL = synthDir.appendingPathComponent("manifest.json")
        try Data(manifestJSON.utf8).write(to: manifestURL)
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(manifestJSON.utf8))
        return LoadedPlugin(
            manifest: manifest,
            source: .user,
            directoryURL: synthDir,
            manifestURL: manifestURL,
            manifestSHA256: "abc",
            isTrusted: true,
            trustedExecutable: "/usr/bin/true"
        )
    }
}
