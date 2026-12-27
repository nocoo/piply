import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class CapabilityRound2Tests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-cap2-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testSignedIntExtremaBoundariesMixedObjectArrayAndOptionalNull() throws {
        let engine = CapabilityEngine()
        let op = try makeProjectionTestOp()
        let json = """
        {
          "min_i": -9223372036854775808,
          "max_i": 9223372036854775807,
          "safe_pos": 9007199254740991,
          "unsafe_pos": 9007199254740992,
          "safe_neg": -9007199254740991,
          "unsafe_neg": -9007199254740992,
          "opt_null": null,
          "nums": [-9223372036854775808, 9007199254740991, -9007199254740992],
          "hops": ["LEAK_SCALAR_SECRET", {"name": "hop-a"}, {"bad": 1}]
        }
        """
        let parsed = engine.parseAndProject(data: Data(json.utf8), op: op, includeSafeSchema: false)
        XCTAssertEqual(parsed.projected["minInt"], .string("-9223372036854775808"))
        XCTAssertEqual(parsed.projected["maxInt"], .string("9223372036854775807"))
        XCTAssertEqual(parsed.projected["safePos"], .int(9_007_199_254_740_991))
        XCTAssertEqual(parsed.projected["unsafePos"], .string("9007199254740992"))
        XCTAssertEqual(parsed.projected["safeNeg"], .int(-9_007_199_254_740_991))
        XCTAssertEqual(parsed.projected["unsafeNeg"], .string("-9007199254740992"))
        XCTAssertEqual(parsed.projected["nums"], .array([
            .string("-9223372036854775808"),
            .int(9_007_199_254_740_991),
            .string("-9007199254740992")
        ]))
        XCTAssertTrue(parsed.drifts.contains { $0.fieldKey == "optNull" && $0.kind == .nullValue })
        XCTAssertFalse(parsed.drifts.contains { $0.fieldKey == "optAbsent" })
        let encoded = String(data: try JSONEncoder().encode(parsed.projected), encoding: .utf8) ?? ""
        XCTAssertFalse(encoded.contains("LEAK_SCALAR_SECRET"))
        XCTAssertEqual(parsed.projected["hops"]?.array(at: [])?.count, 2)
        XCTAssertTrue(parsed.drifts.contains { $0.fieldKey == "hops" && $0.kind == .typeMismatch })
        XCTAssertTrue(parsed.drifts.contains { $0.fieldKey == "name" && $0.kind == .missingRequired })
    }

    func testPinnedEndpointAbsenceLaunchModeAndLaunchIdBinding() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let yamabiko = try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")
        let server = try RoutingTCPHTTPServer { req in
            let body = req.hasPrefix("GET /status ")
                ? "{\"active\":\"us1\",\"exits\":[\"us1\",\"us2\"]}"
                : "{\"ok\":true}"
            return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data(body.utf8))
        }
        defer { server.close() }

        let editedInst = InstanceDefinition(
            id: "pin1",
            name: "Pin 1",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 46101),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: server.port))
        )
        let pinnedNoCtrl = makePinnedState(plugin: yamabiko, launchId: "launch-a", controlPort: nil)
        let engine = try acceptedEngine(paths: paths, plugin: yamabiko, state: pinnedNoCtrl)
        XCTAssertThrowsError(try engine.invoke(
            plugin: yamabiko,
            instance: editedInst,
            operationId: "telemetry.status",
            policy: .passiveOnly,
            pinnedState: pinnedNoCtrl
        )) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .capabilityUnsupported)
        }

        let pinnedExt = makePinnedState(plugin: yamabiko, launchId: "launch-a", controlPort: server.port)
        let plan = try engine.planExitSwitch(
            plugin: yamabiko,
            instance: editedInst,
            exitName: "us2",
            pinnedState: pinnedExt
        )
        XCTAssertTrue(plan.requiresExternalPersistenceConfirmation)
        XCTAssertEqual(plan.pinnedLaunchId, "launch-a")

        let recreated = makePinnedState(plugin: yamabiko, launchId: "launch-b", controlPort: server.port)
        for badPinned in [recreated as RuntimePidState?, nil] {
            let ctx = MutationExecutionContext(expectedIdentity: pinnedExt.identity, pinnedState: badPinned)
            XCTAssertThrowsError(try engine.executeExitSwitch(
                plan: plan,
                plugin: yamabiko,
                instance: editedInst,
                confirmedExternalWrite: true,
                context: ctx
            )) { err in
                XCTAssertEqual((err as? PiplyError)?.code, .requestConflict)
            }
        }
    }

    func testFailedPrerequisitesInvalidJSONAndMissingClosedCount() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let yamabiko = try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")
        let server = try RoutingTCPHTTPServer { req in
            if req.hasPrefix("GET /status ") {
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data("not-json".utf8))
            }
            if req.hasPrefix("GET /flows ") {
                return FakeHTTPResponse(statusCode: 404, contentType: "text/plain", body: Data("disabled".utf8))
            }
            if req.hasPrefix("POST /flows/cut") {
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data("{}".utf8))
            }
            return FakeHTTPResponse(statusCode: 200, contentType: "", body: Data("{\"rtt_ms\":1}".utf8))
        }
        defer { server.close() }

        let inst = InstanceDefinition(
            id: "pre1",
            name: "Pre 1",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 46102),
            metricsEndpoint: HostPort(host: "127.0.0.1", port: server.port),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: server.port))
        )
        let pinnedPre = makePinnedState(
            instanceId: "pre1", plugin: yamabiko, launchId: "pre-launch-1", controlPort: server.port
        )
        let engine = try acceptedEngine(paths: paths, plugin: yamabiko, state: pinnedPre)
        let statusRes = try engine.invoke(
            plugin: yamabiko, instance: inst, operationId: "telemetry.status", policy: .passiveOnly
        )
        XCTAssertEqual(statusRes.outcome, .rejected)
        XCTAssertThrowsError(
            try engine.planExitSwitch(plugin: yamabiko, instance: inst, exitName: "us1", pinnedState: pinnedPre)
        )
        XCTAssertThrowsError(
            try engine.planFlowCut(plugin: yamabiko, instance: inst, pattern: "example.com", pinnedState: pinnedPre)
        ) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .capabilityUnsupported)
        }
        let manualPlan = makeManualFlowCutPlan()
        let cutRes = try engine.executeFlowCut(
            plan: manualPlan,
            plugin: yamabiko,
            instance: inst,
            confirmedGroupCut: true,
            context: MutationExecutionContext(expectedIdentity: pinnedPre.identity, pinnedState: pinnedPre)
        )
        XCTAssertTrue(cutRes.drifts.contains { $0.fieldKey == "closed" && $0.kind == .missingRequired })
    }

    func testUnsupportedTEBudgetExhaustedMissingMimeAndBadProbe() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let yamabiko = try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")
        let teSrv = try ScriptedTCPHTTPServer(chunks: [
            Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n".utf8)
        ])
        defer { teSrv.close() }
        XCTAssertThrowsError(try LocalHTTPTransport().send(
            request: LocalHTTPRequest(method: "GET", path: "/te"),
            endpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: teSrv.port))
        ))

        let slowSrv = try RoutingTCPHTTPServer { _ in
            Thread.sleep(forTimeInterval: 0.18)
            return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data("{\"rtt_ms\":1}".utf8))
        }
        defer { slowSrv.close() }
        let slowInst = InstanceDefinition(
            id: "slowdoc",
            name: "Slow Doc",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 46109),
            metricsEndpoint: HostPort(host: "127.0.0.1", port: slowSrv.port)
        )
        let doctorRep = CapabilityEngine().runPassiveDoctor(plugin: yamabiko, instance: slowInst, budgetSec: 0.12)
        XCTAssertTrue(doctorRep.budgetExhausted)

        let noMimeSrv = try ScriptedTCPHTTPServer(chunks: [
            Data("HTTP/1.1 200 OK\r\nContent-Length: 12\r\n\r\n{\"rtt_ms\":1}".utf8)
        ])
        defer { noMimeSrv.close() }
        let noMimeResp = try LocalHTTPTransport().send(
            request: LocalHTTPRequest(method: "GET", path: "/nomime"),
            endpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: noMimeSrv.port))
        )
        let metricsOp = try XCTUnwrap(yamabiko.manifest.operation(id: "telemetry.metrics"))
        let ctx = CapabilityEngine.InvocationResultContext(
            plugin: yamabiko,
            instance: slowInst,
            op: metricsOp,
            pinnedState: nil,
            includeSafeSchema: false,
            remainingMs: nil
        )
        XCTAssertTrue(
            CapabilityEngine().buildInvocationResult(ctx: ctx, response: noMimeResp)
                .drifts.contains { $0.kind == .unexpectedContentType }
        )
        try assertBadProbeRejected(paths: paths)
        try assertCLICutFlowsPreviewAndIndeterminate(paths: paths, yamabiko: yamabiko)
    }
}

private extension CapabilityRound2Tests {
    func assertCLICutFlowsPreviewAndIndeterminate(paths: ConfigPaths, yamabiko: LoadedPlugin) throws {
        let srv = try RoutingTCPHTTPServer { req in
            if req.hasPrefix("GET /flows ") {
                let body = #"{"flows":[{"id":"f1","name":"example.com"},{"id":"f2","name":"api.example.com"}]}"#
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data(body.utf8))
            }
            if req.hasPrefix("POST /flows/cut") {
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data("{}".utf8))
            }
            return FakeHTTPResponse(statusCode: 404, contentType: "text/plain", body: Data("nf".utf8))
        }
        defer { srv.close() }
        let inst = InstanceDefinition(
            id: "cutcli",
            name: "Cut CLI",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 46110),
            metricsEndpoint: HostPort(host: "127.0.0.1", port: srv.port),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: srv.port))
        )
        try InstanceStore(paths: paths).create(inst)
        try stageRunningCutFixture(paths: paths, inst: inst, yamabiko: yamabiko)
        let previewJSON = CLIRouter.execute(
            arguments: ["cut-flows", "cutcli", "--name", "example.com", "--json", "--config-dir", paths.rootURL.path]
        )
        XCTAssertEqual(previewJSON.exitCode, PiplyErrorCode.invalidArgs.exitCode)
        XCTAssertTrue(previewJSON.stdout.contains("\"matchedRows\""))
        XCTAssertTrue(previewJSON.stdout.contains("api.example.com"))

        let previewPlain = CLIRouter.execute(
            arguments: ["cut-flows", "cutcli", "--name", "example.com", "--config-dir", paths.rootURL.path]
        )
        XCTAssertEqual(previewPlain.exitCode, PiplyErrorCode.invalidArgs.exitCode)
        XCTAssertTrue(previewPlain.stderr.contains("api.example.com"))
        let ownerCtx = CLIContext(paths: paths)
        let appliedMissing = CLIRouter.execute(
            arguments: ["cut-flows", inst.id, "--name", "example.com", "--yes", "--json"],
            isOwnerServer: true,
            ownerContext: ownerCtx
        )
        XCTAssertEqual(appliedMissing.exitCode, PiplyErrorCode.indeterminate.exitCode)
        XCTAssertTrue(appliedMissing.stdout.contains("INDETERMINATE"))
    }

    func stageRunningCutFixture(paths: ConfigPaths, inst: InstanceDefinition, yamabiko: LoadedPlugin) throws {
        let myId = try XCTUnwrap(DarwinProcessInspector().liveIdentity(pid: getpid()))
        let pidState = RuntimePidState(
            instanceId: inst.id,
            state: .running,
            operationId: "cli-cut-op",
            generation: 1,
            owner: "app",
            pid: myId.pid,
            pgid: myId.pgid,
            sid: myId.sid,
            uid: myId.uid,
            executablePath: myId.executablePath,
            expectedExecutablePath: myId.executablePath,
            startTimeEpochUs: myId.startTimeEpochUs,
            logPath: paths.logFileURL(for: inst.id).path,
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: yamabiko.source,
            manifestSHA256: yamabiko.manifestSHA256,
            startedAtEpochSec: 1,
            launchId: "cli-cut-1",
            pinnedConfigMode: "template",
            pinnedEndpointsResolved: true,
            pinnedMetricsEndpoint: inst.metricsEndpoint,
            pinnedControlEndpoint: inst.controlEndpoint,
            executableSHA256: UpgradeAcceptanceStore.fileSHA256Hex(atPath: myId.executablePath)
        )
        try AtomicFileWriter.writePrivate(try JSONEncoder().encode(pidState), to: paths.pidStateURL(for: inst.id))
        let binSHA = try XCTUnwrap(UpgradeAcceptanceStore.fileSHA256Hex(atPath: myId.executablePath))
        try UpgradeAcceptanceStore(paths: paths).saveReceipt(UpgradeAcceptanceReceipt(
            pluginId: "yamabiko",
            candidatePath: myId.executablePath,
            candidateSHA256: binSHA,
            manifestSHA256: yamabiko.manifestSHA256,
            wireVersion: "5",
            versionHeader: "yamabiko 0.9 (wire=5)",
            launchId: "cli-cut-1",
            generation: 1
        ))
    }
    func makeManualFlowCutPlan() -> FlowCutPlan {
        FlowCutPlan(
            instanceId: "pre1",
            pattern: "example.com",
            exactMatchCount: 1,
            suffixMatchCount: 0,
            matchedRows: [],
            scopeDescription: "scope",
            pinnedGeneration: 1,
            pinnedLaunchId: "pre-launch-1"
        )
    }

    func assertBadProbeRejected(paths: ConfigPaths) throws {
        try paths.ensureDirectories()
        let badDir = paths.pluginsDirectoryURL.appendingPathComponent("bp", isDirectory: true)
        try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
        chmod(badDir.path, 0o700)
        let badProbe = """
        {"schemaVersion":1,"id":"bp","name":"BP","summary":"BP",
         "binary":{"executable":"/usr/bin/true","searchPaths":["/usr/bin/true"],
           "versionArgs":["-v"],"versionStreams":"stdout"},
         "runtime":{"args":[],"configModes":["none"],
           "logSink":{"mode":"hostManagedFile","detachedOutputPolicy":"discardAfterStart"}},
         "proxy":{"protocols":["socks5"],"defaultHost":"127.0.0.1","supportsUDP":false},
         "health":{"probe":"bogusProbe","readinessTimeoutSec":2,"logSignals":[]},"endpoints":{},"operations":[]}
        """
        try AtomicFileWriter.writePrivate(Data(badProbe.utf8), to: badDir.appendingPathComponent("manifest.json"))
        let badRefDir = paths.pluginsDirectoryURL.appendingPathComponent("bref", isDirectory: true)
        try FileManager.default.createDirectory(at: badRefDir, withIntermediateDirectories: true)
        chmod(badRefDir.path, 0o700)
        let badRef = """
        {"schemaVersion":1,"id":"bref","name":"BR","summary":"BR",
         "binary":{"executable":"/usr/bin/true","searchPaths":["/usr/bin/true"],
           "versionArgs":["-v"],"versionStreams":"stdout"},
         "runtime":{"args":[],"configModes":["none"],
           "logSink":{"mode":"hostManagedFile","detachedOutputPolicy":"discardAfterStart"}},
         "proxy":{"protocols":["socks5"],"defaultHost":"127.0.0.1","supportsUDP":false},
         "health":{"probe":"processAlive","readinessTimeoutSec":2,"logSignals":[]},
         "endpoints":{"admin":{"transport":"loopbackTcp","host":"127.0.0.1","portField":"metricsEndpoint"}},
         "operations":[{"id":"x.read","endpointRef":"admin","effectClass":"passiveRead",
           "supported":true,"method":"GET","pathTemplate":"/x"}]}
        """
        try AtomicFileWriter.writePrivate(Data(badRef.utf8), to: badRefDir.appendingPathComponent("manifest.json"))
        let disc = try PluginRegistry(paths: paths, allowUserDiscoveryInTest: true).discoverWithDiagnostics()
        XCTAssertTrue(disc.diagnostics.contains { $0.pluginDirectory == "bp" })
        XCTAssertTrue(disc.diagnostics.contains { $0.pluginDirectory == "bref" })
    }

    func makeProjectionTestOp() throws -> PluginOperationSpec {
        let json = """
        {
          "id": "test.proj", "endpointRef": "metrics", "effectClass": "passiveRead",
          "supported": true, "method": "GET", "pathTemplate": "/",
          "projection": [
            {"key":"minInt","paths":["min_i"],"valueType":"int","required":true},
            {"key":"maxInt","paths":["max_i"],"valueType":"int","required":true},
            {"key":"safePos","paths":["safe_pos"],"valueType":"int","required":true},
            {"key":"unsafePos","paths":["unsafe_pos"],"valueType":"int","required":true},
            {"key":"safeNeg","paths":["safe_neg"],"valueType":"int","required":true},
            {"key":"unsafeNeg","paths":["unsafe_neg"],"valueType":"int","required":true},
            {"key":"optNull","paths":["opt_null"],"valueType":"string","required":false},
            {"key":"optAbsent","paths":["opt_absent"],"valueType":"string","required":false},
            {"key":"nums","paths":["nums"],"valueType":"array","required":false},
            {"key":"hops","paths":["hops"],"valueType":"array","required":false,
             "itemProjection":[{"key":"name","paths":["name"],"valueType":"string","required":true}]}
          ]
        }
        """
        return try JSONDecoder().decode(PluginOperationSpec.self, from: Data(json.utf8))
    }

    func acceptedEngine(
        paths: ConfigPaths,
        plugin: LoadedPlugin,
        state: RuntimePidState
    ) throws -> CapabilityEngine {
        try makeAcceptedCapabilityEngine(
            paths: paths,
            plugin: plugin,
            executablePath: state.executablePath ?? "/usr/bin/true",
            prover: AlwaysPassProver()
        )
    }

    func makePinnedState(
        instanceId: String = "pin1",
        plugin: LoadedPlugin,
        launchId: String,
        controlPort: Int?
    ) -> RuntimePidState {
        RuntimePidState(
            instanceId: instanceId,
            state: .running,
            operationId: "op1",
            generation: 1,
            owner: "app",
            pid: getpid(),
            pgid: getpgid(0),
            sid: getsid(0),
            uid: getuid(),
            executablePath: "/usr/bin/true",
            expectedExecutablePath: "/usr/bin/true",
            startTimeEpochUs: 1,
            logPath: "/tmp/a.log",
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: plugin.source,
            manifestSHA256: plugin.manifestSHA256,
            startedAtEpochSec: 1,
            launchId: launchId,
            pinnedConfigMode: "externalConfig",
            pinnedEndpointsResolved: true,
            pinnedMetricsEndpoint: nil,
            pinnedControlEndpoint: controlPort.map { .loopbackTCP(HostPort(host: "127.0.0.1", port: $0)) },
            executableSHA256: UpgradeAcceptanceStore.fileSHA256Hex(atPath: "/usr/bin/true")
        )
    }
}

private struct AlwaysPassProver: PeerIdentityProving {
    func verifyConnectedPeer(fd: Int32, endpoint: LocalEndpoint, expectedIdentity: ProcessIdentity) throws {}
}
