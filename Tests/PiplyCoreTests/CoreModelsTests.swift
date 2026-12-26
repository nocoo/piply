import Foundation
@testable import PiplyCore
import XCTest

final class CoreModelsTests: XCTestCase {
    func testErrorExitCodesAndDescriptions() {
        let err1 = PiplyError(code: .notFound, message: "missing")
        XCTAssertEqual(err1.exitCode, 1)
        XCTAssertTrue(err1.description.contains("NOT_FOUND"))
        XCTAssertEqual(PiplyError(code: .runtimeError, message: "x").exitCode, 1)
        XCTAssertEqual(PiplyError(code: .indeterminate, message: "x").exitCode, 1)
        XCTAssertEqual(PiplyError(code: .corruptData, message: "x").exitCode, 1)
        XCTAssertEqual(PiplyError(code: .invalidArgs, message: "x").exitCode, 2)
        XCTAssertEqual(PiplyError(code: .ambiguousTarget, message: "x").exitCode, 2)
        XCTAssertEqual(PiplyError(code: .capabilityUnsupported, message: "x").exitCode, 2)
        XCTAssertEqual(PiplyError(code: .socketPathTooLong, message: "x").exitCode, 2)
        XCTAssertEqual(PiplyError(code: .requestConflict, message: "x").exitCode, 2)
        XCTAssertEqual(PiplyError(code: .unsupportedSchemaVersion, message: "x").exitCode, 2)
        XCTAssertEqual(PiplyError(code: .untrustedPlugin, message: "x").exitCode, 3)
        XCTAssertEqual(PiplyError(code: .forbiddenBind, message: "x").exitCode, 3)
        XCTAssertEqual(PiplyError(code: .permissionDenied, message: "x").exitCode, 3)
        XCTAssertEqual(PiplyError(code: .identityUnverified, message: "x").exitCode, 3)
        XCTAssertEqual(PiplyError(code: .gracefulTimeout, message: "x").exitCode, 4)
        XCTAssertEqual(PiplyError(code: .portConflict, message: "x").exitCode, 5)
    }

    func testConfigAndInstanceValidationGuards() {
        var cfg = PiplyConfig()
        XCTAssertNoThrow(try cfg.validate())
        cfg.schemaVersion = 99
        XCTAssertThrowsError(try cfg.validate())
        cfg.schemaVersion = 0
        XCTAssertThrowsError(try cfg.validate())
        XCTAssertThrowsError(try PiplyConfig(portPool: PortPoolConfig(startPort: 80, endPort: 100)).validate())
        XCTAssertThrowsError(try PiplyConfig(logBufferLines: 10).validate())
        XCTAssertThrowsError(try PiplyConfig(logBufferMaxBytes: 100).validate())
        XCTAssertThrowsError(try PiplyConfig(probeTimeoutMs: 10).validate())

        XCTAssertEqual(ConfigSource.externalConfig(ExternalConfigSource(path: "/tmp/a")).modeKey, "externalConfig")
        XCTAssertEqual(ConfigSource.template(TemplateConfigSource(variables: [:])).modeKey, "template")
        XCTAssertEqual(ConfigSource.none(arguments: [:]).modeKey, "none")

        let badBind = InstanceDefinition(
            id: "lan1",
            name: "LAN",
            pluginId: "yamabiko",
            configSource: .none(arguments: [:]),
            socksEndpoint: HostPort(host: "0.0.0.0", port: 10820),
            bindPolicy: .loopbackOnly
        )
        XCTAssertThrowsError(try badBind.validate())

        let badMetrics = InstanceDefinition(
            id: "lan2",
            name: "LAN2",
            pluginId: "yamabiko",
            configSource: .none(arguments: [:]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 10821),
            metricsEndpoint: HostPort(host: "0.0.0.0", port: 19309)
        )
        XCTAssertThrowsError(try badMetrics.validate())

        let badExt = InstanceDefinition(
            id: "rel1",
            name: "Rel",
            pluginId: "yamabiko",
            configSource: .externalConfig(ExternalConfigSource(path: "relative.toml")),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 10822)
        )
        XCTAssertThrowsError(try badExt.validate())

        let emptyName = InstanceDefinition(
            id: "empty1",
            name: "   ",
            pluginId: "yamabiko",
            configSource: .none(arguments: [:]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 10823)
        )
        XCTAssertThrowsError(try emptyName.validate())

        XCTAssertThrowsError(try InstanceDefinition.validateIdentifier("../bad", label: "id"))
        XCTAssertThrowsError(try InstanceDefinition.validateIdentifier("", label: "id"))
    }

    func testHostPortAndLocalEndpointParsing() throws {
        let ipv4 = try HostPort.parse("127.0.0.1:10808")
        XCTAssertEqual(ipv4.displayString, "127.0.0.1:10808")
        XCTAssertTrue(ipv4.isLoopback)

        let ipv6 = try HostPort.parse("[::1]:10809")
        XCTAssertEqual(ipv6.displayString, "[::1]:10809")
        XCTAssertTrue(ipv6.isLoopback)

        XCTAssertThrowsError(try HostPort.parse(""))
        XCTAssertThrowsError(try HostPort.parse("noport"))
        XCTAssertThrowsError(try HostPort.parse("127.0.0.1:abc"))
        XCTAssertThrowsError(try HostPort.parse("[::1:10808"))
        XCTAssertThrowsError(try HostPort.parse("[::1]10808"))
        XCTAssertThrowsError(try HostPort(host: "", port: 1080).validate())
        XCTAssertThrowsError(try HostPort(host: "127.0.0.1", port: 70000).validate())

        let tcpCtrl = try LocalEndpoint.parse("127.0.0.1:9301")
        XCTAssertEqual(tcpCtrl, .loopbackTCP(HostPort(host: "127.0.0.1", port: 9301)))
        let unixCtrl = try LocalEndpoint.parse("unix:/tmp/piply-ctrl.sock")
        XCTAssertEqual(unixCtrl, .unixSocket("/tmp/piply-ctrl.sock"))
        XCTAssertThrowsError(try LocalEndpoint.parse("0.0.0.0:9301"))
        XCTAssertThrowsError(try LocalEndpoint.parse("unix:relative.sock"))
        XCTAssertThrowsError(try LocalEndpoint.parse("unix:/tmp/" + String(repeating: "x", count: 100)))
    }

    func testJSONValueAccessorsRoundTripAndSafeMetadata() throws {
        let raw = Data("""
        {
          "rtt_ms": 12.5,
          "int_val": 42,
          "zero_val": 0,
          "null_val": null,
          "secured": true,
          "str_val": "ok",
          "tags": ["a", "b"],
          "secret_token": "super-secret-value",
          "dynamic_map": { "private-host.internal": { "key": "abc" } },
          "hops": [{ "hop": 0, "min_rtt_ms": 10.1 }]
        }
        """.utf8)
        let parsed = try JSONDecoder().decode(JSONValue.self, from: raw)
        let reencoded = try JSONEncoder().encode(parsed)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: reencoded)
        XCTAssertEqual(parsed, decoded)

        XCTAssertEqual(parsed.double(at: ["rtt_ms"]), 12.5)
        XCTAssertEqual(parsed.double(at: ["int_val"]), 42.0)
        XCTAssertEqual(parsed.uint64(at: ["int_val"]), 42)
        XCTAssertEqual(parsed.uint64(at: ["zero_val"]), 0)
        XCTAssertNil(parsed.uint64(at: ["str_val"]))
        XCTAssertEqual(parsed.int(at: ["int_val"]), 42)
        XCTAssertEqual(parsed.bool(at: ["secured"]), true)
        XCTAssertEqual(parsed.string(at: ["str_val"]), "ok")
        XCTAssertEqual(parsed.string(at: ["int_val"]), "42")
        XCTAssertEqual(parsed.stringArray(at: ["tags"]), ["a", "b"])
        XCTAssertEqual(parsed.array(at: ["hops"])?.count, 1)
        XCTAssertNotNil(parsed.object(at: ["dynamic_map"]))
        XCTAssertNil(parsed.double(at: ["missing"]))
        XCTAssertNil(parsed.value(at: ["str_val", "nested"]))

        let uintVal = JSONValue.uint(18_000_000_000_000_000_000)
        XCTAssertEqual(uintVal.typeTag, "number")
        XCTAssertEqual(uintVal.uint64(at: []), 18_000_000_000_000_000_000)
        XCTAssertEqual(uintVal.string(at: []), "18000000000000000000")
        XCTAssertEqual(JSONValue.null.safeSchemaMetadata(approvedRootKeys: []).rootType, "null")

        let meta = parsed.safeSchemaMetadata(approvedRootKeys: ["rtt_ms", "secured", "hops"])
        let encoded = String(data: try JSONEncoder().encode(meta), encoding: .utf8) ?? ""
        XCTAssertFalse(encoded.contains("super-secret-value"))
        XCTAssertFalse(encoded.contains("private-host.internal"))
        XCTAssertTrue(encoded.contains("secret_token"))
    }
}
