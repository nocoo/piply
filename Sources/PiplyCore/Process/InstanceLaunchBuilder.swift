import Foundation

public struct PreparedLaunch: Sendable {
    public let spawnRequest: GatedSpawnRequest
    public let startingRecord: RuntimePidState
}

public struct InstanceLaunchBuilder: Sendable {
    public let paths: ConfigPaths
    public let ownerTag: String

    public init(paths: ConfigPaths, ownerTag: String) {
        self.paths = paths
        self.ownerTag = ownerTag
    }

    public func validatePreSpawn(instance: InstanceDefinition, plugin: LoadedPlugin) throws {
        try instance.validate()
        let mode = instance.configSource.modeKey
        guard plugin.manifest.runtime.configModes.contains(mode) else {
            throw PiplyError(
                code: .invalidArgs,
                message: "Plugin '\(plugin.manifest.id)' does not support config mode '\(mode)'."
            )
        }
        if case let .externalConfig(ext) = instance.configSource {
            try FileSecurity.validatePrivateRegularFile(at: URL(fileURLWithPath: ext.path))
        }
    }

    public func prepare(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        exePath: String,
        generation: Int
    ) throws -> PreparedLaunch {
        let logURL = paths.logFileURL(for: instance.id)
        let sink = plugin.manifest.runtime.logSink
        if sink.mode == .hostManagedFile {
            let maxBytes = UInt64(sink.maxRetainedBytes ?? Int(LogSinkManager.defaultMaxRotatedBytes))
            try LogSinkManager.rotateBeforeStart(logURL: logURL, maxBytes: maxBytes)
        }
        let logOffset = LogSinkManager.currentFileSize(at: logURL)
        let (configPath, renderedPath) = try prepareConfig(
            instance: instance,
            plugin: plugin,
            generation: generation
        )
        let args = try buildArguments(
            instance: instance,
            plugin: plugin,
            exePath: exePath,
            configPath: configPath,
            logPath: logURL.path
        )
        let discardStdio = sink.mode == .nativeRotatingFile && (sink.discardStdio ?? true)
        let request = GatedSpawnRequest(
            executablePath: exePath,
            arguments: args,
            workingDirectory: paths.runtimeDirectoryURL.path,
            environment: minimalChildEnvironment(),
            logPath: logURL.path,
            discardStdio: discardStdio
        )
        let starting = RuntimePidState(
            instanceId: instance.id,
            state: .starting,
            operationId: UUID().uuidString.lowercased(),
            generation: generation,
            owner: ownerTag,
            pid: nil,
            pgid: nil,
            sid: nil,
            uid: nil,
            executablePath: nil,
            expectedExecutablePath: exePath,
            startTimeEpochUs: nil,
            logPath: logURL.path,
            logStartOffset: logOffset,
            renderedConfigPath: renderedPath,
            pluginSource: plugin.source,
            manifestSHA256: plugin.manifestSHA256,
            startedAtEpochSec: Date().timeIntervalSince1970
        )
        return PreparedLaunch(spawnRequest: request, startingRecord: starting)
    }

    public func minimalChildEnvironment() -> [String: String] {
        let current = ProcessInfo.processInfo.environment
        var env: [String: String] = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "HOME": current["HOME"] ?? NSHomeDirectory(),
            "LANG": current["LANG"] ?? "en_US.UTF-8"
        ]
        if let tmp = current["TMPDIR"] {
            env["TMPDIR"] = tmp
        }
        return env
    }

    private func prepareConfig(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        generation: Int
    ) throws -> (String?, String?) {
        switch instance.configSource {
        case let .externalConfig(ext):
            return (ext.path, nil)
        case .none:
            return (nil, nil)
        case let .template(tplSource):
            guard let relPath = plugin.manifest.runtime.templateFile else {
                throw PiplyError(code: .invalidArgs, message: "Plugin '\(plugin.manifest.id)' has no templateFile.")
            }
            let tmplURL = try FileSecurity.validateContainedPath(
                plugin.directoryURL.appendingPathComponent(relPath),
                inside: plugin.directoryURL
            )
            let tmplText = try String(contentsOf: tmplURL, encoding: .utf8)
            var vars = tplSource.variables
            vars["socks_host"] = instance.socksEndpoint.host
            vars["socks_port"] = String(instance.socksEndpoint.port)
            if let metrics = instance.metricsEndpoint {
                vars["metrics_addr"] = metrics.displayString
            }
            if let ctrl = instance.controlEndpoint {
                switch ctrl {
                case let .loopbackTCP(hp): vars["control_addr"] = hp.displayString
                case let .unixSocket(path): vars["control_addr"] = "unix:\(path)"
                }
            }
            let rendered = try TemplateRenderer.render(
                template: tmplText,
                definitions: plugin.manifest.runtime.templateVariables ?? [],
                values: vars
            )
            let ext = plugin.manifest.runtime.renderedFileExtension ?? "conf"
            let outURL = paths.renderedConfigURL(for: instance.id, generation: generation, ext: ext)
            try AtomicFileWriter.writePrivate(Data(rendered.utf8), to: outURL)
            return (outURL.path, outURL.path)
        }
    }

    private func buildArguments(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        exePath: String,
        configPath: String?,
        logPath: String
    ) throws -> [String] {
        var vars: [String: String] = [
            "socks_host": instance.socksEndpoint.host,
            "socks_port": String(instance.socksEndpoint.port),
            "log_path": logPath
        ]
        if let configPath {
            vars["config_path"] = configPath
        }
        if case let .none(extraArgs) = instance.configSource {
            for (key, value) in extraArgs {
                vars[key] = value
            }
        }
        var rawArgs = plugin.manifest.runtime.args
        if plugin.manifest.runtime.logSink.mode == .nativeRotatingFile,
           let flagArgs = plugin.manifest.runtime.logSink.flagArgs {
            rawArgs.append(contentsOf: flagArgs)
        }
        let substituted = try TemplateRenderer.substituteArgs(args: rawArgs, variables: vars)
        return [exePath] + substituted
    }
}
