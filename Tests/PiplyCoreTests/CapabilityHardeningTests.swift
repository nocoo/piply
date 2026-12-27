import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class CapabilityHardeningTests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-chard-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testHTTPFramingTrailersSmugglingGuardsAndValueFreeErrors() throws {
        let transport = LocalHTTPTransport()
        let trailerSrv = try ScriptedTCPHTTPServer(chunks: [
            Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: application/json\r\n\r\n".utf8),
            Data("2\r\n{}\r\n0\r\nX-Trailer: ok\r\n\r\n".utf8)
        ])
        defer { trailerSrv.close() }
        let resp = try transport.send(
            request: LocalHTTPRequest(method: "GET", path: "/", timeoutMs: 1500, maxResponseBytes: 1024),
            endpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: trailerSrv.port))
        )
        XCTAssertEqual(resp.statusCode, 200)
        XCTAssertEqual(resp.body, Data("{}".utf8))

        let smugglingPayloads: [[Data]] = [
            [Data("SECRET-STATUS-LINE\r\n\r\n".utf8)],
            [Data("HTTP/1.1 200 OK\r\nBadHeaderNoColon\r\n\r\n".utf8)],
            [Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 4\r\n\r\nok".utf8)],
            [Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 2\r\n\r\n0\r\n\r\n".utf8)],
            [Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n".utf8)]
        ]
        for chunks in smugglingPayloads {
            let srv = try ScriptedTCPHTTPServer(chunks: chunks)
            defer { srv.close() }
            XCTAssertThrowsError(try transport.send(
                request: LocalHTTPRequest(method: "GET", path: "/", timeoutMs: 1000, maxResponseBytes: 1024),
                endpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: srv.port))
            )) { err in
                XCTAssertFalse("\(err)".contains("SECRET-STATUS-LINE"))
            }
        }
    }

    func testPinnedGenerationMimeDriftAndOpaqueIds() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let yamabiko = try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")
        let ctrlSrv = try makePinControlServer()
        defer { ctrlSrv.close() }
        let inst = InstanceDefinition(
            id: "pin1",
            name: "Pin 1",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 46201),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: 1))
        )
        let ctrlEndpoint = LocalEndpoint.loopbackTCP(HostPort(host: "127.0.0.1", port: ctrlSrv.port))
        let engine = CapabilityEngine()
        XCTAssertThrowsError(try engine.invoke(
            plugin: yamabiko,
            instance: inst,
            operationId: "telemetry.status",
            policy: .passiveOnly,
            pinnedState: makePidState(instanceId: "pin1", sha: "wrong-sha", control: ctrlEndpoint)
        )) { err in XCTAssertEqual((err as? PiplyError)?.code, .requestConflict) }

        let goodPin = makePidState(instanceId: "pin1", sha: yamabiko.manifestSHA256, control: ctrlEndpoint)
        let mimeDriftRes = try engine.invoke(
            plugin: yamabiko,
            instance: inst,
            operationId: "telemetry.status",
            policy: .passiveOnly,
            pinnedState: goodPin
        )
        XCTAssertTrue(mimeDriftRes.drifts.contains { $0.kind == .unexpectedContentType })

        let flowsRes = try engine.invoke(
            plugin: yamabiko,
            instance: inst,
            operationId: "flows.list",
            policy: .passiveOnly,
            pinnedState: goodPin
        )
        let flowsJSON = String(bytes: try JSONEncoder().encode(flowsRes), encoding: .utf8) ?? ""
        XCTAssertTrue(flowsJSON.contains("\"9007199254740993\""))
        XCTAssertFalse(flowsJSON.contains("DO-NOT-LEAK"))
    }

    func testSharedExitSwitchAndFlowCutPlansEnforceCandidatesCountsAndReconcile() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let yamabiko = try PluginRegistry(paths: paths).loadPlugin(id: "yamabiko")
        let myIdent = try XCTUnwrap(DarwinProcessInspector().liveIdentity(pid: getpid()))
        let srv = try makePlanControlServer()
        defer { srv.close() }
        let extInst = InstanceDefinition(
            id: "ext1",
            name: "Ext 1",
            pluginId: "yamabiko",
            configSource: .externalConfig(ExternalConfigSource(path: "/tmp/dummy.toml")),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 46202),
            controlEndpoint: .loopbackTCP(HostPort(host: "127.0.0.1", port: srv.port))
        )
        let engine = try makeAcceptedCapabilityEngine(
            paths: paths,
            plugin: yamabiko,
            executablePath: myIdent.executablePath
        )
        let pinned = makeRunningState(instance: extInst, plugin: yamabiko, identity: myIdent)
        let mutCtx = MutationExecutionContext(expectedIdentity: myIdent, pinnedState: pinned)
        XCTAssertThrowsError(
            try engine.planExitSwitch(plugin: yamabiko, instance: extInst, exitName: "unknown", pinnedState: pinned)
        ) {
            XCTAssertEqual(($0 as? PiplyError)?.code, .invalidArgs)
        }
        let plan = try engine.planExitSwitch(plugin: yamabiko, instance: extInst, exitName: "us2", pinnedState: pinned)
        XCTAssertTrue(plan.requiresExternalPersistenceConfirmation)
        XCTAssertThrowsError(try engine.executeExitSwitch(
            plan: plan, plugin: yamabiko, instance: extInst, confirmedExternalWrite: false, context: mutCtx
        ))
        let swRes = try engine.executeExitSwitch(
            plan: plan, plugin: yamabiko, instance: extInst, confirmedExternalWrite: true, context: mutCtx
        )
        XCTAssertTrue(swRes.drifts.contains { $0.kind == .reconcileMismatch })

        let cutPlan = try engine.planFlowCut(
            plugin: yamabiko, instance: extInst, pattern: "example.com", pinnedState: pinned
        )
        XCTAssertEqual(cutPlan.exactMatchCount, 1)
        XCTAssertEqual(cutPlan.suffixMatchCount, 1)
        XCTAssertEqual(cutPlan.totalMatchCount, 2)
        let roundTripped = try JSONDecoder().decode(FlowCutPlan.self, from: JSONEncoder().encode(cutPlan))
        XCTAssertEqual(roundTripped, cutPlan)
        let cutRes = try engine.executeFlowCut(
            plan: cutPlan, plugin: yamabiko, instance: extInst, confirmedGroupCut: true, context: mutCtx
        )
        XCTAssertEqual(cutRes.projected["closed"], .int(2))
    }

    func testSinglePassTemplateAndIsolatedBadUserPluginDiscovery() throws {
        let defs = [
            TemplateVariable(name: "a", type: .string, required: true),
            TemplateVariable(name: "b", type: .string, required: true)
        ]
        let out = try TemplateRenderer.render(
            template: "{{a}}-{{b}}",
            definitions: defs,
            values: ["a": "{{b}}", "b": "X"]
        )
        XCTAssertEqual(out, "{{b}}-X")
        XCTAssertThrowsError(
            try TemplateRenderer.render(template: "{{a}}", definitions: defs, values: ["a": "", "b": "X"])
        )
        XCTAssertThrowsError(
            try TemplateRenderer.render(template: "{{a}}", definitions: [defs[0], defs[0]], values: [:])
        )

        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let brokenDir = paths.pluginsDirectoryURL.appendingPathComponent("broken-user")
        try FileManager.default.createDirectory(at: brokenDir, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: brokenDir.appendingPathComponent("manifest.json"))

        let reg = PluginRegistry(paths: paths, allowUserDiscoveryInTest: true)
        let discovered = try reg.discoverWithDiagnostics()
        XCTAssertTrue(discovered.plugins.contains { $0.manifest.id == "yamabiko" })
        XCTAssertEqual(discovered.diagnostics.count, 1)
        XCTAssertThrowsError(try reg.loadPlugin(id: "broken-user"))
    }

    func testMultiAliasFallbackArrayPathAndNullRequiredDrift() throws {
        let engine = CapabilityEngine()
        let specAlias = ProjectionFieldSpec(key: "moved", paths: ["bad_first", "good_second"], valueType: .string)
        let specArr = ProjectionFieldSpec(key: "rtts", paths: ["hops[].rtt_ms"], valueType: .array)
        let specReqNull = ProjectionFieldSpec(key: "req", paths: ["req"], valueType: .string, required: true)
        let raw = Data("{\"bad_first\":123,\"good_second\":\"ok\",\"hops\":[{\"rtt_ms\":10.5}],\"req\":null}".utf8)
        let fakeOp = PluginOperationSpec(
            id: "test.op",
            endpointRef: nil,
            effectClass: .passiveRead,
            supported: true,
            autoSweep: true,
            unsupportedReason: nil,
            method: "GET",
            pathTemplate: "/",
            queryBindings: nil,
            bodyBinding: nil,
            acceptedStatuses: nil,
            responseContentType: "application/json",
            projection: [specAlias, specArr, specReqNull],
            timeoutMs: 1000,
            maxResponseBytes: 1024,
            reconcileOperation: nil,
            requiresGroupConfirmation: nil,
            matchScopeDescription: nil,
            mayPersistExternalConfig: nil
        )
        let parsed = engine.parseAndProject(data: raw, op: fakeOp, includeSafeSchema: false)
        XCTAssertEqual(parsed.projected["moved"], .string("ok"))
        XCTAssertEqual(parsed.projected["rtts"], .array([.double(10.5)]))
        XCTAssertTrue(parsed.drifts.contains { $0.kind == .nullValue && $0.fieldKey == "req" })
    }

    func testOperationPlanGuardsAndGenerationConflict() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let registry = PluginRegistry(paths: paths)
        let ssh = try registry.loadPlugin(id: "ssh-socks")
        let yamabiko = try registry.loadPlugin(id: "yamabiko")
        let inst = InstanceDefinition(
            id: "g1",
            name: "G1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "h"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 46209)
        )
        let engine = CapabilityEngine()
        XCTAssertThrowsError(try engine.planExitSwitch(plugin: ssh, instance: inst, exitName: "", pinnedState: nil))
        XCTAssertThrowsError(try engine.planExitSwitch(plugin: ssh, instance: inst, exitName: "us1", pinnedState: nil))
        XCTAssertThrowsError(try engine.planFlowCut(plugin: ssh, instance: inst, pattern: "", pinnedState: nil))
        XCTAssertThrowsError(try engine.planFlowCut(plugin: ssh, instance: inst, pattern: "a.com", pinnedState: nil))

        let gen1 = makePidState(instanceId: "g1", sha: yamabiko.manifestSHA256, control: .unixSocket("/tmp/x.sock"))
        var gen2 = gen1
        gen2.generation = 2
        assertPlanConflicts(engine: engine, plugin: yamabiko, inst: inst, gen1: gen1, gen2: gen2)
    }

    private func assertPlanConflicts(
        engine: CapabilityEngine,
        plugin: LoadedPlugin,
        inst: InstanceDefinition,
        gen1: RuntimePidState,
        gen2: RuntimePidState
    ) {
        let swPlan = ExitSwitchPlan(
            instanceId: "g1",
            exitName: "us1",
            currentActiveExit: nil,
            candidateExits: ["us1"],
            requiresExternalPersistenceConfirmation: false,
            pinnedConfigMode: "template",
            pinnedGeneration: 1,
            pinnedLaunchId: "launch-1"
        )
        let ctx1 = MutationExecutionContext(expectedIdentity: nil, pinnedState: gen1)
        let ctx2 = MutationExecutionContext(expectedIdentity: nil, pinnedState: gen2)
        XCTAssertThrowsError(try engine.executeExitSwitch(
            plan: swPlan, plugin: plugin, instance: inst, confirmedExternalWrite: true, context: ctx2
        )) { XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict) }
        let cutPlan = FlowCutPlan(
            instanceId: "g1",
            pattern: "a.com",
            exactMatchCount: 1,
            suffixMatchCount: 0,
            matchedRows: [],
            scopeDescription: "scope",
            pinnedGeneration: 1,
            pinnedLaunchId: "launch-1"
        )
        XCTAssertThrowsError(try engine.executeFlowCut(
            plan: cutPlan, plugin: plugin, instance: inst, confirmedGroupCut: false, context: ctx1
        ))
        XCTAssertThrowsError(try engine.executeFlowCut(
            plan: cutPlan, plugin: plugin, instance: inst, confirmedGroupCut: true, context: ctx2
        )) { XCTAssertEqual(($0 as? PiplyError)?.code, .requestConflict) }
    }

    func testRegistrySemanticValidationRejectsBadLimitsRegexAndDuplicates() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let registry = PluginRegistry(paths: paths)
        let basePrefix = "{\"schemaVersion\":1,\"id\":\"b1\",\"name\":\"B\",\"summary\":\"B\","
            + "\"binary\":{\"executable\":\"/usr/bin/true\"},"
        let baseSuffix = "\"proxy\":{\"protocols\":[\"socks5\"],\"defaultHost\":\"127.0.0.1\"},"
            + "\"health\":{\"probe\":\"socks5Handshake\"}}"
        let runtimeCases = [
            "\"runtime\":{\"args\":[],\"configModes\":[\"bad\"],\"logSink\":{\"mode\":\"hostManagedFile\"}},",
            "\"runtime\":{\"args\":[],\"configModes\":[\"none\"],"
                + "\"logSink\":{\"mode\":\"hostManagedFile\",\"maxRetainedBytes\":10}},",
            "\"runtime\":{\"args\":[],\"configModes\":[\"none\"],"
                + "\"logRedactPatterns\":[\"[unclosed\"],\"logSink\":{\"mode\":\"hostManagedFile\"}},",
            "\"runtime\":{\"args\":[],\"configModes\":[\"none\"],"
                + "\"templateVariables\":[{\"name\":\"x\",\"type\":\"string\"},{\"name\":\"x\",\"type\":\"string\"}],"
                + "\"logSink\":{\"mode\":\"hostManagedFile\"}},"
        ]
        for (idx, rt) in runtimeCases.enumerated() {
            let url = root.appendingPathComponent("sem-\(idx).json")
            try Data((basePrefix + rt + baseSuffix).utf8).write(to: url)
            XCTAssertThrowsError(try registry.validateManifestFile(at: url))
        }
    }
}

private extension CapabilityHardeningTests {
    func makePinControlServer() throws -> RoutingTCPHTTPServer {
        try RoutingTCPHTTPServer { req in
            if req.hasPrefix("GET /flows ") {
                let body = """
                {"flows":[{"id":9007199254740993,"name":"api.example.com","secretField":"DO-NOT-LEAK"},\
                {"id":42,"name":"example.com"}]}
                """
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data(body.utf8))
            }
            return FakeHTTPResponse(
                statusCode: 200,
                contentType: "text/plain",
                body: Data("{\"active\":\"us1\",\"exits\":[\"us1\",\"us2\"]}".utf8)
            )
        }
    }

    func makePlanControlServer() throws -> RoutingTCPHTTPServer {
        try RoutingTCPHTTPServer { req in
            if req.hasPrefix("GET /status ") {
                let body = "{\"active\":\"us1\",\"exits\":[\"us1\",\"us2\"]}"
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data(body.utf8))
            }
            if req.hasPrefix("POST /switch") {
                return FakeHTTPResponse(
                    statusCode: 200,
                    contentType: "application/json",
                    body: Data("{\"moved\":\"us2\"}".utf8)
                )
            }
            if req.hasPrefix("GET /flows ") {
                let body = """
                {"flows":[{"id":1,"name":"example.com"},{"id":2,"name":"a.example.com"},{"id":3,"name":"other.org"}]}
                """
                return FakeHTTPResponse(statusCode: 200, contentType: "application/json", body: Data(body.utf8))
            }
            if req.hasPrefix("POST /flows/cut") {
                return FakeHTTPResponse(
                    statusCode: 200,
                    contentType: "application/json",
                    body: Data("{\"closed\":2}".utf8)
                )
            }
            return FakeHTTPResponse(statusCode: 404, contentType: "text/plain", body: Data())
        }
    }

    func makePidState(instanceId: String, sha: String, control: LocalEndpoint) -> RuntimePidState {
        RuntimePidState(
            instanceId: instanceId,
            state: .running,
            operationId: "op",
            generation: 1,
            owner: "app",
            pid: getpid(),
            pgid: getpgid(0),
            sid: getsid(0),
            uid: getuid(),
            executablePath: "/bin/self",
            expectedExecutablePath: "/bin/self",
            startTimeEpochUs: 1,
            logPath: "/tmp/p.log",
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: .builtIn,
            manifestSHA256: sha,
            startedAtEpochSec: 1,
            launchId: "launch-1",
            pinnedConfigMode: "template",
            pinnedEndpointsResolved: true,
            pinnedMetricsEndpoint: nil,
            pinnedControlEndpoint: control
        )
    }

    func makeRunningState(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        identity: ProcessIdentity
    ) -> RuntimePidState {
        RuntimePidState(
            instanceId: instance.id,
            state: .running,
            operationId: "op-1",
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
            launchId: "launch-1",
            pinnedConfigMode: "externalConfig",
            pinnedEndpointsResolved: true,
            pinnedMetricsEndpoint: instance.metricsEndpoint,
            pinnedControlEndpoint: instance.controlEndpoint,
            executableSHA256: UpgradeAcceptanceStore.fileSHA256Hex(atPath: identity.executablePath)
        )
    }
}
