import CryptoKit
import Foundation

public struct PluginDiscoveryDiagnostic: Sendable, Codable, Equatable {
    public let pluginDirectory: String
    public let error: String
}

public struct PluginDiscoveryResult: Sendable, Equatable {
    public let plugins: [LoadedPlugin]
    public let diagnostics: [PluginDiscoveryDiagnostic]
}

public struct PluginRegistry: Sendable {
    private static let allowedConfigModes: Set<String> = ["externalConfig", "template", "none"]
    private static let allowedBodyModes: Set<String> = ["none", "jsonObject"]

    public let paths: ConfigPaths
    private let allowUserDiscoveryInTest: Bool
    private let env: [String: String]
    private let writeLease: OwnerWriteLease?

    public init(
        paths: ConfigPaths,
        allowUserDiscoveryInTest: Bool = false,
        env: [String: String] = ProcessInfo.processInfo.environment,
        writeLease: OwnerWriteLease? = nil
    ) {
        self.paths = paths
        self.allowUserDiscoveryInTest = allowUserDiscoveryInTest
        self.env = env
        self.writeLease = writeLease
    }

    public func discoverWithDiagnostics() throws -> PluginDiscoveryResult {
        let builtInDir = try PluginResourceResolver.resolveBuiltInPluginsDirectory(env: env)
        let trustFile = (try? TrustStore(paths: paths).load()) ?? TrustRegistryFile()
        var byId: [String: LoadedPlugin] = [:]
        var diagnostics: [PluginDiscoveryDiagnostic] = []

        for plugin in try scanDirectory(builtInDir, source: .builtIn, trust: trustFile, diagnostics: nil) {
            byId[plugin.manifest.id] = plugin
        }

        let scanUser = !paths.isTestMode || allowUserDiscoveryInTest
        if scanUser && FileManager.default.fileExists(atPath: paths.pluginsDirectoryURL.path) {
            let userPlugins = try scanDirectory(
                paths.pluginsDirectoryURL,
                source: .user,
                trust: trustFile,
                diagnostics: &diagnostics
            )
            for plugin in userPlugins {
                byId[plugin.manifest.id] = plugin
            }
        }
        return PluginDiscoveryResult(
            plugins: byId.values.sorted { $0.manifest.id < $1.manifest.id },
            diagnostics: diagnostics
        )
    }

    public func discoverAll() throws -> [LoadedPlugin] {
        try discoverWithDiagnostics().plugins
    }

    public func loadPlugin(id: String) throws -> LoadedPlugin {
        try InstanceDefinition.validateIdentifier(id, label: "plugin id")
        let scanUser = !paths.isTestMode || allowUserDiscoveryInTest
        if scanUser {
            let userManifest = paths.pluginsDirectoryURL
                .appendingPathComponent(id, isDirectory: true)
                .appendingPathComponent("manifest.json")
            if FileManager.default.fileExists(atPath: userManifest.path) {
                let data = try Data(contentsOf: userManifest)
                let manifest = try decodeAndValidate(data: data, pluginDir: userManifest.deletingLastPathComponent())
                let trustFile = (try? TrustStore(paths: paths).load()) ?? TrustRegistryFile()
                return buildLoadedPlugin(
                    manifest: manifest,
                    data: data,
                    manifestURL: userManifest,
                    source: .user,
                    trust: trustFile
                )
            }
        }
        let all = try discoverAll()
        guard let found = all.first(where: { $0.manifest.id == id }) else {
            throw PiplyError(code: .notFound, message: "Plugin '\(id)' not found.")
        }
        return found
    }

    public func validateManifestFile(at url: URL) throws -> PluginManifest {
        let data = try Data(contentsOf: url)
        return try decodeAndValidate(data: data, pluginDir: url.deletingLastPathComponent())
    }

    public func trustUserPlugin(id: String, resolvedExecutable: String) throws {
        let plugin = try loadPlugin(id: id)
        guard resolvedExecutable.hasPrefix("/") else {
            throw PiplyError(code: .invalidArgs, message: "Trusted executable must be an absolute path.")
        }
        let entry = PluginTrustEntry(
            pluginId: id,
            manifestSHA256: plugin.manifestSHA256,
            resolvedExecutable: resolvedExecutable,
            trustedAtEpochSec: Date().timeIntervalSince1970
        )
        try TrustStore(paths: paths, writeLease: writeLease).saveEntry(entry)
    }

    public func requireTrustedForExecution(plugin: LoadedPlugin, executablePath: String) throws {
        if plugin.source == .builtIn { return }
        guard plugin.isTrusted, plugin.trustedExecutable == executablePath else {
            throw PiplyError(
                code: .untrustedPlugin,
                message: "User plugin '\(plugin.manifest.id)' requires explicit trust for current manifest and binary."
            )
        }
    }

    public func resolveExecutable(
        for plugin: LoadedPlugin,
        override: String? = nil,
        searchEnvPath: String? = nil
    ) throws -> String {
        if let override, !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: expanded) else {
                throw PiplyError(code: .notFound, message: "Executable override not found: '\(expanded)'.")
            }
            return URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
        }
        let spec = plugin.manifest.binary
        if spec.executable.hasPrefix("/") {
            guard FileManager.default.isExecutableFile(atPath: spec.executable) else {
                throw PiplyError(code: .notFound, message: "Executable not found: '\(spec.executable)'.")
            }
            return URL(fileURLWithPath: spec.executable).standardizedFileURL.resolvingSymlinksInPath().path
        }
        if let resolved = resolveFromSearchPaths(spec: spec, pluginDir: plugin.directoryURL) {
            return resolved
        }
        let pathStr = searchEnvPath ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        for dir in pathStr.split(separator: ":").map(String.init) where !dir.isEmpty {
            let candidate = "\(dir)/\(spec.executable)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate).standardizedFileURL.resolvingSymlinksInPath().path
            }
        }
        throw PiplyError(
            code: .notFound,
            message: "Executable '\(spec.executable)' for plugin '\(plugin.manifest.id)' not found."
        )
    }
}

private extension PluginRegistry {
    func resolveFromSearchPaths(spec: PluginBinarySpec, pluginDir: URL) -> String? {
        for raw in spec.searchPaths ?? [] {
            let candidate: String
            if raw.hasPrefix("/") || raw.hasPrefix("~") {
                candidate = (raw as NSString).expandingTildeInPath
            } else {
                let relURL = pluginDir.appendingPathComponent(raw)
                guard let contained = try? FileSecurity.validateContainedPath(relURL, inside: pluginDir) else {
                    continue
                }
                candidate = contained.path
            }
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate).standardizedFileURL.resolvingSymlinksInPath().path
            }
        }
        return nil
    }

    func scanDirectory(
        _ baseDir: URL,
        source: PluginSourceKind,
        trust: TrustRegistryFile,
        diagnostics: UnsafeMutablePointer<[PluginDiscoveryDiagnostic]>?
    ) throws -> [LoadedPlugin] {
        let entries = try FileManager.default.contentsOfDirectory(
            at: baseDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        var results: [LoadedPlugin] = []
        for entry in entries {
            let values = try entry.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else { continue }
            let manifestURL = entry.appendingPathComponent("manifest.json")
            guard FileManager.default.fileExists(atPath: manifestURL.path) else { continue }
            do {
                let data = try Data(contentsOf: manifestURL)
                let manifest = try decodeAndValidate(data: data, pluginDir: entry)
                results.append(buildLoadedPlugin(
                    manifest: manifest,
                    data: data,
                    manifestURL: manifestURL,
                    source: source,
                    trust: trust
                ))
            } catch {
                if source == .user, let diagnostics {
                    diagnostics.pointee.append(PluginDiscoveryDiagnostic(
                        pluginDirectory: entry.lastPathComponent,
                        error: "\(error)"
                    ))
                    continue
                }
                throw error
            }
        }
        return results
    }

    func buildLoadedPlugin(
        manifest: PluginManifest,
        data: Data,
        manifestURL: URL,
        source: PluginSourceKind,
        trust: TrustRegistryFile
    ) -> LoadedPlugin {
        let dir = manifestURL.deletingLastPathComponent()
        let digest = sha256Hex(data)
        let trustEntry = trust.entries[manifest.id]
        let trusted = source == .builtIn || trustEntry?.manifestSHA256 == digest
        return LoadedPlugin(
            manifest: manifest,
            source: source,
            directoryURL: dir.standardizedFileURL,
            manifestURL: manifestURL.standardizedFileURL,
            manifestSHA256: digest,
            isTrusted: trusted,
            trustedExecutable: source == .builtIn ? nil : trustEntry?.resolvedExecutable
        )
    }

    func decodeAndValidate(data: Data, pluginDir: URL) throws -> PluginManifest {
        struct VersionProbe: Decodable { let schemaVersion: Int }
        if let probe = try? JSONDecoder().decode(VersionProbe.self, from: data),
           probe.schemaVersion > PluginManifest.supportedSchemaVersion {
            throw PiplyError(
                code: .unsupportedSchemaVersion,
                message: "Plugin manifest schemaVersion \(probe.schemaVersion) is unsupported."
            )
        }
        let manifest: PluginManifest
        do {
            manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
        } catch {
            throw PiplyError(code: .invalidArgs, message: "Invalid plugin manifest JSON.")
        }
        try validateManifestSemantics(manifest, pluginDir: pluginDir)
        return manifest
    }

    func validateManifestSemantics(_ manifest: PluginManifest, pluginDir: URL) throws {
        guard manifest.schemaVersion == PluginManifest.supportedSchemaVersion else {
            throw PiplyError(code: .unsupportedSchemaVersion, message: "Unsupported manifest schemaVersion.")
        }
        try InstanceDefinition.validateIdentifier(manifest.id, label: "plugin id")
        guard !manifest.binary.executable.isEmpty, !manifest.runtime.configModes.isEmpty else {
            throw PiplyError(code: .invalidArgs, message: "Plugin '\(manifest.id)' has empty executable/configModes.")
        }
        for mode in manifest.runtime.configModes where !Self.allowedConfigModes.contains(mode) {
            throw PiplyError(code: .invalidArgs, message: "Plugin '\(manifest.id)' has invalid configMode '\(mode)'.")
        }
        if let templateFile = manifest.runtime.templateFile {
            let target = pluginDir.appendingPathComponent(templateFile)
            _ = try FileSecurity.validateContainedPath(target, inside: pluginDir)
        }
        try validateRuntimeLimitsAndPatterns(manifest)
        try validateOperations(manifest)
    }

    func validateRuntimeLimitsAndPatterns(_ manifest: PluginManifest) throws {
        if let vars = manifest.runtime.templateVariables {
            var seen: Set<String> = []
            for variable in vars {
                guard seen.insert(variable.name).inserted else {
                    throw PiplyError(
                        code: .invalidArgs,
                        message: "Plugin '\(manifest.id)' declares duplicate templateVariable '\(variable.name)'."
                    )
                }
            }
        }
        if let retained = manifest.runtime.logSink.maxRetainedBytes, retained < 1024 {
            throw PiplyError(code: .invalidArgs, message: "logSink.maxRetainedBytes must be >= 1024.")
        }
        if let timeout = manifest.health.readinessTimeoutSec, timeout <= 0 {
            throw PiplyError(code: .invalidArgs, message: "health.readinessTimeoutSec must be > 0.")
        }
        let probe = manifest.health.probe
        guard probe == "socks5Handshake" || probe == "processAlive" else {
            throw PiplyError(code: .invalidArgs, message: "Unsupported health.probe '\(probe)'.")
        }
        for pat in manifest.runtime.logRedactPatterns ?? [] {
            try validateRegex(pat, label: "logRedactPatterns")
        }
        for pat in manifest.runtime.nonRetryableLogPatterns ?? [] {
            try validateRegex(pat, label: "nonRetryableLogPatterns")
        }
        for sig in manifest.health.logSignals ?? [] {
            try validateRegex(sig.pattern, label: "health.logSignals")
        }
    }

    func validateRegex(_ pattern: String, label: String) throws {
        do {
            _ = try NSRegularExpression(pattern: pattern)
        } catch {
            throw PiplyError(code: .invalidArgs, message: "Invalid regex in \(label).")
        }
    }

    func validateOperations(_ manifest: PluginManifest) throws {
        let ops = manifest.operations ?? []
        var opById: [String: PluginOperationSpec] = [:]
        for op in ops {
            guard opById[op.id] == nil else {
                throw PiplyError(code: .invalidArgs, message: "Duplicate operation id '\(op.id)'.")
            }
            opById[op.id] = op
        }
        let endpointKeys = Set((manifest.endpoints ?? [:]).keys)
        for op in ops where op.supported {
            try validateSupportedOperation(op, endpointKeys: endpointKeys, opById: opById)
        }
    }

    func validateSupportedOperation(
        _ op: PluginOperationSpec,
        endpointKeys: Set<String>,
        opById: [String: PluginOperationSpec]
    ) throws {
        guard let ref = op.endpointRef,
              endpointKeys.contains(ref),
              ref == "metrics" || ref == "control" else {
            throw PiplyError(
                code: .invalidArgs,
                message: "Operation '\(op.id)' must reference a declared executable endpoint ('metrics' or 'control')."
            )
        }
        guard let method = op.method, method == "GET" || method == "POST",
              let path = op.pathTemplate, path.hasPrefix("/") else {
            throw PiplyError(code: .invalidArgs, message: "Operation '\(op.id)' requires valid method/pathTemplate.")
        }
        if let binding = op.bodyBinding, !Self.allowedBodyModes.contains(binding.mode) {
            throw PiplyError(code: .invalidArgs, message: "Operation '\(op.id)' has invalid bodyBinding mode.")
        }
        if let timeout = op.timeoutMs, timeout <= 0 {
            throw PiplyError(code: .invalidArgs, message: "Operation '\(op.id)' timeoutMs must be > 0.")
        }
        if let cap = op.maxResponseBytes, cap <= 0 {
            throw PiplyError(code: .invalidArgs, message: "Operation '\(op.id)' maxResponseBytes must be > 0.")
        }
        if let recId = op.reconcileOperation {
            guard recId != op.id,
                  let target = opById[recId],
                  target.supported,
                  target.effectClass == .passiveRead else {
                throw PiplyError(
                    code: .invalidArgs,
                    message: "Operation '\(op.id)' reconcileOperation '\(recId)' must target a passiveRead op."
                )
            }
        }
    }

    func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
