import CryptoKit
import Foundation

public struct PluginRegistry: Sendable {
    public let paths: ConfigPaths
    private let allowUserDiscoveryInTest: Bool
    private let env: [String: String]

    public init(
        paths: ConfigPaths,
        allowUserDiscoveryInTest: Bool = false,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.paths = paths
        self.allowUserDiscoveryInTest = allowUserDiscoveryInTest
        self.env = env
    }

    public func discoverAll() throws -> [LoadedPlugin] {
        let builtInDir = try PluginResourceResolver.resolveBuiltInPluginsDirectory(env: env)
        let trustFile = (try? TrustStore(paths: paths).load()) ?? TrustRegistryFile()
        var byId: [String: LoadedPlugin] = [:]

        for plugin in try scanDirectory(builtInDir, source: .builtIn, trust: trustFile) {
            byId[plugin.manifest.id] = plugin
        }

        let scanUser = !paths.isTestMode || allowUserDiscoveryInTest
        if scanUser && FileManager.default.fileExists(atPath: paths.pluginsDirectoryURL.path) {
            for plugin in try scanDirectory(paths.pluginsDirectoryURL, source: .user, trust: trustFile) {
                byId[plugin.manifest.id] = plugin
            }
        }

        return byId.values.sorted { $0.manifest.id < $1.manifest.id }
    }

    public func loadPlugin(id: String) throws -> LoadedPlugin {
        try InstanceDefinition.validateIdentifier(id, label: "plugin id")
        let all = try discoverAll()
        guard let found = all.first(where: { $0.manifest.id == id }) else {
            throw PiplyError(code: .notFound, message: "Plugin '\(id)' not found.")
        }
        return found
    }

    public func validateManifestFile(at url: URL) throws -> PluginManifest {
        let data = try Data(contentsOf: url)
        let manifest = try decodeAndValidate(data: data, pluginDir: url.deletingLastPathComponent())
        return manifest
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
        try TrustStore(paths: paths).saveEntry(entry)
    }

    public func requireTrustedForExecution(plugin: LoadedPlugin, executablePath: String) throws {
        if plugin.source == .builtIn {
            return
        }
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

    private func resolveFromSearchPaths(spec: PluginBinarySpec, pluginDir: URL) -> String? {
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

    private func scanDirectory(
        _ baseDir: URL,
        source: PluginSourceKind,
        trust: TrustRegistryFile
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
            let data = try Data(contentsOf: manifestURL)
            let manifest = try decodeAndValidate(data: data, pluginDir: entry)
            let digest = sha256Hex(data)
            let trustEntry = trust.entries[manifest.id]
            let trusted = source == .builtIn || trustEntry?.manifestSHA256 == digest
            results.append(LoadedPlugin(
                manifest: manifest,
                source: source,
                directoryURL: entry.standardizedFileURL,
                manifestURL: manifestURL.standardizedFileURL,
                manifestSHA256: digest,
                isTrusted: trusted,
                trustedExecutable: source == .builtIn ? nil : trustEntry?.resolvedExecutable
            ))
        }
        return results
    }

    private func decodeAndValidate(data: Data, pluginDir: URL) throws -> PluginManifest {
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
            throw PiplyError(
                code: .invalidArgs,
                message: "Invalid plugin manifest JSON: \(error.localizedDescription)"
            )
        }
        try validateManifestSemantics(manifest, pluginDir: pluginDir)
        return manifest
    }

    private func validateManifestSemantics(_ manifest: PluginManifest, pluginDir: URL) throws {
        guard manifest.schemaVersion == PluginManifest.supportedSchemaVersion else {
            throw PiplyError(code: .unsupportedSchemaVersion, message: "Unsupported manifest schemaVersion.")
        }
        try InstanceDefinition.validateIdentifier(manifest.id, label: "plugin id")
        guard !manifest.binary.executable.isEmpty, !manifest.runtime.configModes.isEmpty else {
            throw PiplyError(code: .invalidArgs, message: "Plugin '\(manifest.id)' has empty executable/configModes.")
        }
        if let templateFile = manifest.runtime.templateFile {
            let target = pluginDir.appendingPathComponent(templateFile)
            _ = try FileSecurity.validateContainedPath(target, inside: pluginDir)
        }
        try validateOperations(manifest)
    }

    private func validateOperations(_ manifest: PluginManifest) throws {
        let endpointKeys = Set((manifest.endpoints ?? [:]).keys)
        for operation in manifest.operations ?? [] where operation.supported {
            if let ref = operation.endpointRef {
                guard endpointKeys.contains(ref) else {
                    throw PiplyError(
                        code: .invalidArgs,
                        message: "Operation '\(operation.id)' references unknown endpoint '\(ref)'."
                    )
                }
            }
            guard let method = operation.method, method == "GET" || method == "POST",
                  let path = operation.pathTemplate, path.hasPrefix("/") else {
                throw PiplyError(
                    code: .invalidArgs,
                    message: "Supported operation '\(operation.id)' requires valid method and pathTemplate."
                )
            }
        }
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
