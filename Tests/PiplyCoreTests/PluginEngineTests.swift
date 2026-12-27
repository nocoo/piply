import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class PluginEngineTests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-plg-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testBuiltInPluginsResolveViaBundleModuleWithoutOverride() throws {
        let resolved = try PluginResourceResolver.resolveBuiltInPluginsDirectory(
            env: ["PIPLY_TEST_MODE": "1"],
            bundleURL: nil,
            executableURL: nil
        )
        XCTAssertTrue(resolved.path.hasSuffix("/Plugins"))
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let registry = PluginRegistry(paths: paths)
        let list = try registry.discoverAll()
        let ids = Set(list.map(\.manifest.id))
        XCTAssertTrue(ids.contains("yamabiko"))
        XCTAssertTrue(ids.contains("ssh-socks"))

        let yamabiko = try XCTUnwrap(list.first { $0.manifest.id == "yamabiko" })
        XCTAssertEqual(yamabiko.source, .builtIn)
        XCTAssertTrue(yamabiko.isTrusted)
        XCTAssertNoThrow(try registry.requireTrustedForExecution(plugin: yamabiko, executablePath: "/usr/bin/true"))
        XCTAssertEqual(yamabiko.manifest.operation(id: "flows.cutById")?.supported, false)
        XCTAssertEqual(yamabiko.manifest.operation(id: "remoteConfig")?.supported, false)
        XCTAssertEqual(yamabiko.manifest.operation(id: "exits.probeTargets")?.effectClass, .activeProbe)
        XCTAssertEqual(yamabiko.manifest.operation(id: "telemetry.metrics")?.effectClass, .passiveRead)
        XCTAssertTrue(yamabiko.manifest.passiveReadOperations().contains { $0.id == "telemetry.metrics" })
    }

    func testPluginResourceResolverPriorityAndErrors() throws {
        let fakeApp = root.appendingPathComponent("Piply.app")
        let appPlugins = fakeApp.appendingPathComponent("Contents/Resources/Plugins")
        try FileManager.default.createDirectory(at: appPlugins, withIntermediateDirectories: true)
        let fromApp = try PluginResourceResolver.resolveBuiltInPluginsDirectory(
            env: [:],
            bundleURL: fakeApp,
            executableURL: nil
        )
        XCTAssertEqual(fromApp.path, appPlugins.standardizedFileURL.path)

        let fakeBinDir = root.appendingPathComponent("b1")
        let siblingPlugins = fakeBinDir.appendingPathComponent("Resources/Plugins")
        try FileManager.default.createDirectory(at: siblingPlugins, withIntermediateDirectories: true)
        let fromSibling = try PluginResourceResolver.resolveBuiltInPluginsDirectory(
            env: [:],
            bundleURL: nil,
            executableURL: fakeBinDir.appendingPathComponent("piply")
        )
        XCTAssertEqual(fromSibling.path, siblingPlugins.standardizedFileURL.path)

        let injected = root.appendingPathComponent("injected")
        try FileManager.default.createDirectory(at: injected, withIntermediateDirectories: true)
        let fromEnv = try PluginResourceResolver.resolveBuiltInPluginsDirectory(
            env: ["PIPLY_TEST_MODE": "1", "PIPLY_TEST_PLUGINS_DIR": injected.path],
            bundleURL: fakeApp,
            executableURL: nil
        )
        XCTAssertEqual(fromEnv.path, injected.standardizedFileURL.path)

        XCTAssertThrowsError(try PluginResourceResolver.resolveBuiltInPluginsDirectory(
            env: ["PIPLY_TEST_MODE": "1", "PIPLY_TEST_PLUGINS_DIR": "/tmp/does-not-exist-piply"],
            bundleURL: nil,
            executableURL: nil
        ))
    }

    func testUserPluginTrustAndExecutableResolution() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let synthDir = paths.pluginsDirectoryURL.appendingPathComponent("synth-relay")
        let binDir = synthDir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let localBin = binDir.appendingPathComponent("relay")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: localBin)
        chmod(localBin.path, 0o755)
        let manifestURL = synthDir.appendingPathComponent("manifest.json")
        try Data(Self.syntheticManifestJSON(summary: "v1").utf8).write(to: manifestURL)

        let registry = PluginRegistry(paths: paths, allowUserDiscoveryInTest: true)
        let initial = try registry.loadPlugin(id: "synth-relay")
        XCTAssertEqual(initial.source, .user)
        XCTAssertFalse(initial.isTrusted)
        XCTAssertThrowsError(
            try registry.requireTrustedForExecution(plugin: initial, executablePath: localBin.path)
        ) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .untrustedPlugin)
        }

        let resolvedExe = try registry.resolveExecutable(for: initial)
        XCTAssertEqual(resolvedExe, localBin.standardizedFileURL.resolvingSymlinksInPath().path)
        let overridden = try registry.resolveExecutable(for: initial, override: "/usr/bin/true")
        XCTAssertEqual(overridden, "/usr/bin/true")
        XCTAssertThrowsError(try registry.resolveExecutable(for: initial, override: "/no/such/bin"))

        try registry.trustUserPlugin(id: "synth-relay", resolvedExecutable: resolvedExe)
        let trusted = try registry.loadPlugin(id: "synth-relay")
        XCTAssertTrue(trusted.isTrusted)
        XCTAssertNoThrow(try registry.requireTrustedForExecution(plugin: trusted, executablePath: resolvedExe))
        XCTAssertThrowsError(try registry.requireTrustedForExecution(plugin: trusted, executablePath: "/bin/echo"))
        XCTAssertThrowsError(try registry.trustUserPlugin(id: "synth-relay", resolvedExecutable: "relative"))

        try Data(Self.syntheticManifestJSON(summary: "v2-drifted").utf8).write(to: manifestURL)
        let drifted = try registry.loadPlugin(id: "synth-relay")
        XCTAssertFalse(drifted.isTrusted)

        let ssh = try registry.loadPlugin(id: "ssh-socks")
        XCTAssertEqual(try registry.resolveExecutable(for: ssh), "/usr/bin/ssh")
        XCTAssertThrowsError(try registry.loadPlugin(id: "nonexistent-plugin"))
    }

    func testManifestStaticValidationRejectsBadSchemaAndRefs() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let registry = PluginRegistry(paths: paths)
        let badManifest = root.appendingPathComponent("bad.json")
        try Data("""
        {
          "schemaVersion": 2, "id": "bad", "name": "Bad", "summary": "Bad",
          "binary": { "executable": "/usr/bin/true" },
          "runtime": { "args": [], "configModes": ["none"], "logSink": { "mode": "hostManagedFile" } },
          "proxy": { "protocols": ["socks5"], "defaultHost": "127.0.0.1" },
          "health": { "probe": "socks5Handshake" }
        }
        """.utf8).write(to: badManifest)
        XCTAssertThrowsError(try registry.validateManifestFile(at: badManifest)) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .unsupportedSchemaVersion)
        }

        let badRef = root.appendingPathComponent("badref.json")
        try Data("""
        {
          "schemaVersion": 1, "id": "badref", "name": "BadRef", "summary": "BadRef",
          "binary": { "executable": "/usr/bin/true" },
          "runtime": { "args": [], "configModes": ["none"], "logSink": { "mode": "hostManagedFile" } },
          "proxy": { "protocols": ["socks5"], "defaultHost": "127.0.0.1" },
          "health": { "probe": "socks5Handshake" },
          "endpoints": {},
          "operations": [{
            "id": "telemetry.metrics", "endpointRef": "missing",
            "effectClass": "passiveRead", "supported": true,
            "method": "GET", "pathTemplate": "/"
          }]
        }
        """.utf8).write(to: badRef)
        XCTAssertThrowsError(try registry.validateManifestFile(at: badRef))
    }

    func testManifestStaticValidationRejectsTemplatePathEscape() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let registry = PluginRegistry(paths: paths)
        let escapeDir = root.appendingPathComponent("esc")
        try FileManager.default.createDirectory(at: escapeDir, withIntermediateDirectories: true)
        let escapeManifest = escapeDir.appendingPathComponent("manifest.json")
        try Data("""
        {
          "schemaVersion": 1, "id": "esc", "name": "Esc", "summary": "Esc",
          "binary": { "executable": "/usr/bin/true" },
          "runtime": {
            "args": [], "configModes": ["template"],
            "templateFile": "../../etc/hosts",
            "logSink": { "mode": "hostManagedFile" }
          },
          "proxy": { "protocols": ["socks5"], "defaultHost": "127.0.0.1" },
          "health": { "probe": "socks5Handshake" }
        }
        """.utf8).write(to: escapeManifest)
        XCTAssertThrowsError(try registry.validateManifestFile(at: escapeManifest)) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .permissionDenied)
        }
    }

    func testTemplateRendererEscapingAndArgSubstitution() throws {
        let tmpl = "host=\"{{socks_host}}\" port={{socks_port}} flag={{flag}} n={{num}} hp=\"{{hp}}\" l=\"{{label}}\""
        let defs = Self.sampleTemplateDefs()
        let rendered = try TemplateRenderer.render(
            template: tmpl,
            definitions: defs,
            values: [
                "socks_host": "127.0.0.1", "socks_port": "10808",
                "flag": "true", "num": "5", "hp": "127.0.0.1:19302", "label": "a\"b\\c"
            ]
        )
        XCTAssertTrue(rendered.contains("host=\"127.0.0.1\""))
        XCTAssertTrue(rendered.contains("l=\"a\\\"b\\\\c\""))

        let args = try TemplateRenderer.substituteArgs(
            args: ["-D", "{{host}}:{{port}}"],
            variables: ["host": "127.0.0.1", "port": "10808"]
        )
        XCTAssertEqual(args, ["-D", "127.0.0.1:10808"])
        XCTAssertThrowsError(try TemplateRenderer.substituteArgs(args: ["{{missing}}"], variables: [:]))
        XCTAssertThrowsError(try TemplateRenderer.substituteArgs(args: ["{{a}}"], variables: ["a": "x\ny"]))
    }

    func testTemplateRendererRejectsInvalidValuesAndUnknownPlaceholders() {
        let tmpl = "host=\"{{socks_host}}\" port={{socks_port}} flag={{flag}} n={{num}} l=\"{{label}}\""
        let defs = Self.sampleTemplateDefs()
        let invalidInputs: [[String: String]] = [
            ["socks_host": "127.0.0.1\nbad", "socks_port": "10808", "flag": "true", "num": "1"],
            ["socks_host": "127.0.0.1", "socks_port": "99999", "flag": "true", "num": "1"],
            ["socks_host": "127.0.0.1", "socks_port": "10808", "flag": "yes", "num": "1"],
            ["socks_host": "127.0.0.1", "socks_port": "10808", "flag": "true", "num": "nan"],
            ["socks_host": "127.0.0.1", "socks_port": "10808", "flag": "true", "num": "1", "label": "a\u{0007}"]
        ]
        for input in invalidInputs {
            XCTAssertThrowsError(try TemplateRenderer.render(template: tmpl, definitions: defs, values: input))
        }
        XCTAssertThrowsError(try TemplateRenderer.render(
            template: "bad = {{unknown_var}}",
            definitions: defs,
            values: ["socks_host": "127.0.0.1", "socks_port": "10808", "flag": "true", "num": "1"]
        ))
    }

    private static func sampleTemplateDefs() -> [TemplateVariable] {
        [
            TemplateVariable(name: "socks_host", type: .host, escape: .tomlString, required: true),
            TemplateVariable(name: "socks_port", type: .port, escape: TemplateEscape.none, required: true),
            TemplateVariable(name: "flag", type: .bool, escape: TemplateEscape.none, required: true),
            TemplateVariable(name: "num", type: .int, escape: TemplateEscape.none, required: true),
            TemplateVariable(name: "hp", type: .hostPort, escape: .yamlString, required: false, defaultValue: ""),
            TemplateVariable(name: "label", type: .string, escape: .jsonString, required: false, defaultValue: "def")
        ]
    }

    func testLogRedactorMasksSecretsAndExtractsSignals() {
        let redactor = LogRedactor(
            patterns: ["tsubasa://\\S+", "(?i)(password|token|secret)\\s*[=:]\\s*\\S+"],
            signals: [
                LogSignalRule(pattern: "the exit takes streams", badge: "Streams", severity: .ok),
                LogSignalRule(pattern: "PACKET MODE", badge: "Packet Mode", severity: .warning)
            ]
        )
        let dirty = "conn tsubasa://user:pass@1.2.3.4:443\u{001B}[31m token=topsecret\u{0007}\r\n"
            + "yamabiko: the exit takes streams"
        let clean = redactor.redactAndSanitize(dirty)
        XCTAssertFalse(clean.contains("user:pass"))
        XCTAssertFalse(clean.contains("topsecret"))
        XCTAssertFalse(clean.contains("\u{001B}"))
        XCTAssertFalse(clean.contains("\u{0007}"))
        XCTAssertTrue(clean.contains("[REDACTED]"))

        let badge = redactor.latestSignal(in: clean.components(separatedBy: .newlines))
        XCTAssertEqual(badge?.badge, "Streams")
        XCTAssertEqual(badge?.severity, .ok)
    }

    func testArgumentOnlyPluginResolvesManifestDefaultAtLaunch() throws {
        // Argument-only plugin editor-to-launch round trip resolves manifest defaults (R4-P2-06).
        let argDefs = [TemplateVariable(name: "ssh_target", type: .string, required: true, defaultValue: "jump.local")]
        let savedArgs = try TemplateRenderer.mergeAndValidateEditorVariables(
            definitions: argDefs,
            existing: [:],
            editedValues: [:],
            editedNames: []
        )
        XCTAssertTrue(savedArgs.isEmpty)
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let dir = paths.pluginsDirectoryURL.appendingPathComponent("arg-def", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifestJSON = """
        {"schemaVersion":1,"id":"arg-def","name":"ArgDef","summary":"ArgDef",
         "binary":{"executable":"/usr/bin/true","searchPaths":[],"versionArgs":[],"versionStreams":"stdout"},
         "runtime":{"args":["-D","{{socks_addr}}","{{ssh_target}}"],"configModes":["none"],
           "templateVariables":[{"name":"ssh_target","type":"string","required":true,"defaultValue":"jump.local"}],
           "logSink":{"mode":"hostManagedFile","maxRetainedBytes":1048576,"detachedOutputPolicy":"boundedTruncate"}},
         "proxy":{"protocols":["socks5"],"defaultHost":"127.0.0.1","supportsUDP":false},
         "health":{"probe":"socks5Handshake","readinessTimeoutSec":5,"logSignals":[]}}
        """
        try AtomicFileWriter.writePrivate(Data(manifestJSON.utf8), to: dir.appendingPathComponent("manifest.json"))
        let reg = PluginRegistry(paths: paths, allowUserDiscoveryInTest: true)
        let argPlugin = try reg.loadPlugin(id: "arg-def")
        let inst = InstanceDefinition(
            id: "arg1",
            name: "Arg 1",
            pluginId: "arg-def",
            configSource: .none(arguments: savedArgs),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 47962),
            executableOverride: "/usr/bin/true"
        )
        let prep = try InstanceLaunchBuilder(paths: paths, ownerTag: "cli").prepare(
            instance: inst,
            plugin: argPlugin,
            exePath: "/usr/bin/true",
            generation: 1
        )
        XCTAssertTrue(prep.spawnRequest.arguments.contains("jump.local"))
    }
}

extension PluginEngineTests {
    func testConfigPreviewExtractsAllowlistedFieldsAndExcludesSecrets() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let reg = PluginRegistry(paths: paths)
        let yamabiko = try reg.loadPlugin(id: "yamabiko")
        let tomlURL = root.appendingPathComponent("sample-us1.toml")
        let sampleToml = """
        password = "super-secret-value"
        exits = ["us1=203.0.113.10:443"]
        active = "us1"
        transport = "udp"
        look = "quic"
        look-name = "example.org"
        paths = 4
        [fec]
        enabled = true
        [obfs]
        enabled = false
        """
        try AtomicFileWriter.writePrivate(Data(sampleToml.utf8), to: tomlURL)
        let extInst = InstanceDefinition(
            id: "y1",
            name: "Y1",
            pluginId: "yamabiko",
            configSource: .externalConfig(ExternalConfigSource(path: tomlURL.path)),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 47964)
        )
        let extPreview = ConfigPreviewExtractor.extract(instance: extInst, plugin: yamabiko)
        XCTAssertEqual(extPreview.first(where: \.isEndpoint)?.value, "203.0.113.10:443")
        XCTAssertEqual(extPreview.first { $0.key == "transport" }?.value, "udp")
        XCTAssertEqual(extPreview.first { $0.key == "fec" }?.value, "true")
        XCTAssertFalse(extPreview.contains { $0.value.contains("super-secret-value") })
        let ssh = try reg.loadPlugin(id: "ssh-socks")
        let kvInst = InstanceDefinition(
            id: "kv1",
            name: "KV 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "edge.local", "auth_token": "secret123"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 47963)
        )
        let kvPreview = ConfigPreviewExtractor.extract(instance: kvInst, plugin: ssh)
        XCTAssertEqual(kvPreview.map(\.key), ["ssh_target"])
        XCTAssertEqual(kvPreview.first?.isEndpoint, true)
    }
}

private extension PluginEngineTests {
    static func syntheticManifestJSON(summary: String) -> String {
        """
        {
          "schemaVersion": 1,
          "id": "synth-relay",
          "name": "Synthetic Relay",
          "summary": "\(summary)",
          "binary": {
            "executable": "relay",
            "searchPaths": ["bin/relay"],
            "versionArgs": ["--version"],
            "versionStreams": "stdout"
          },
          "runtime": {
            "args": ["--port", "{{socks_port}}"],
            "configModes": ["none"],
            "logSink": {
              "mode": "hostManagedFile",
              "maxRetainedBytes": 1048576,
              "detachedOutputPolicy": "boundedTruncate"
            }
          },
          "proxy": { "protocols": ["socks5"], "defaultHost": "127.0.0.1", "supportsUDP": false },
          "health": { "probe": "socks5Handshake", "readinessTimeoutSec": 5, "logSignals": [] },
          "endpoints": { "metrics": { "transport": "loopbackHttp", "optional": true } },
          "operations": [
            {
              "id": "telemetry.metrics",
              "endpointRef": "metrics",
              "effectClass": "passiveRead",
              "supported": true,
              "method": "GET",
              "pathTemplate": "/v1/metrics",
              "bodyBinding": { "mode": "none" },
              "acceptedStatuses": [{ "code": 200, "outcome": "ok" }],
              "responseContentType": "application/json",
              "timeoutMs": 1500,
              "maxResponseBytes": 65536,
              "projection": [{
                "key": "rttMs",
                "paths": ["nested.latency_ms"],
                "valueType": "double",
                "unit": "ms",
                "required": true
              }]
            }
          ]
        }
        """
    }
}
