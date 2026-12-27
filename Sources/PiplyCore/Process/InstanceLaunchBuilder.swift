import Foundation

public struct PreparedLaunch: Sendable {
    public let spawnRequest: GatedSpawnRequest
    public let startingRecord: RuntimePidState
}

public struct InstanceLaunchBuilder: Sendable {
    public static let reservedVariables: Set<String> = [
        "socks_host", "socks_port", "socks_addr", "metrics_addr", "control_addr", "config_path", "log_path"
    ]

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
        let sink = plugin.manifest.runtime.logSink
        if sink.mode == .hostManagedFile && sink.detachedOutputPolicy != .discardAfterStart {
            throw PiplyError(
                code: .invalidArgs,
                message: "Host-managed log sink requires detachedOutputPolicy 'discardAfterStart'."
            )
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
            var rawMax = Int(LogSinkManager.defaultMaxRotatedBytes)
            if let configured = sink.maxRetainedBytes { rawMax = configured }
            try LogSinkManager.rotateBeforeStart(logURL: logURL, maxBytes: UInt64(max(1024, rawMax)))
        }
        let logOffset = LogSinkManager.currentFileSize(at: logURL)
        let (configPath, renderedPath) = try prepareConfig(
            instance: instance,
            plugin: plugin,
            generation: generation
        )
        let args: [String]
        do {
            args = try buildArguments(
                instance: instance,
                plugin: plugin,
                exePath: exePath,
                configPath: configPath,
                logPath: logURL.path
            )
        } catch {
            if let renderedPath {
                try? FileManager.default.removeItem(atPath: renderedPath)
            }
            throw error
        }
        let discardStdio = shouldDiscardStdio(sink: sink)
        let request = GatedSpawnRequest(
            executablePath: exePath,
            arguments: args,
            workingDirectory: paths.runtimeDirectoryURL.path,
            environment: minimalChildEnvironment(),
            logPath: logURL.path,
            discardStdio: discardStdio
        )
        let starting = makeStartingRecord(
            instance: instance,
            plugin: plugin,
            meta: LaunchRecordMeta(
                exePath: exePath,
                generation: generation,
                logPath: logURL.path,
                logOffset: logOffset,
                renderedPath: renderedPath
            )
        )
        return PreparedLaunch(spawnRequest: request, startingRecord: starting)
    }

    private struct LaunchRecordMeta {
        let exePath: String
        let generation: Int
        let logPath: String
        let logOffset: UInt64
        let renderedPath: String?
    }

    private func makeStartingRecord(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        meta: LaunchRecordMeta
    ) -> RuntimePidState {
        RuntimePidState(
            instanceId: instance.id,
            state: .starting,
            operationId: UUID().uuidString.lowercased(),
            generation: meta.generation,
            owner: ownerTag,
            pid: nil,
            pgid: nil,
            sid: nil,
            uid: nil,
            executablePath: nil,
            expectedExecutablePath: meta.exePath,
            startTimeEpochUs: nil,
            logPath: meta.logPath,
            logStartOffset: meta.logOffset,
            renderedConfigPath: meta.renderedPath,
            pluginSource: plugin.source,
            manifestSHA256: plugin.manifestSHA256,
            startedAtEpochSec: Date().timeIntervalSince1970,
            launchId: UUID().uuidString.lowercased(),
            pinnedConfigMode: instance.configSource.modeKey,
            pinnedEndpointsResolved: true,
            pinnedMetricsEndpoint: instance.metricsEndpoint,
            pinnedControlEndpoint: instance.controlEndpoint,
            executableSHA256: nil
        )
    }

    public func minimalChildEnvironment() -> [String: String] {
        let current = ProcessInfo.processInfo.environment
        var home = NSHomeDirectory()
        if let envHome = current["HOME"] { home = envHome }
        var lang = "en_US.UTF-8"
        if let envLang = current["LANG"] { lang = envLang }
        var env: [String: String] = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "HOME": home,
            "LANG": lang
        ]
        if let tmp = current["TMPDIR"] {
            env["TMPDIR"] = tmp
        }
        return env
    }

    private func shouldDiscardStdio(sink: LogSinkSpec) -> Bool {
        if sink.mode == .nativeRotatingFile {
            if let explicit = sink.discardStdio { return explicit }
            return true
        }
        return sink.detachedOutputPolicy == .discardAfterStart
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
            vars["socks_addr"] = instance.socksEndpoint.displayString
            if let metrics = instance.metricsEndpoint {
                vars["metrics_addr"] = metrics.displayString
            } else {
                vars.removeValue(forKey: "metrics_addr")
            }
            if let ctrl = instance.controlEndpoint {
                switch ctrl {
                case let .loopbackTCP(hp): vars["control_addr"] = hp.displayString
                case let .unixSocket(path): vars["control_addr"] = "unix:\(path)"
                }
            } else {
                vars.removeValue(forKey: "control_addr")
            }
            var defs: [TemplateVariable] = []
            if let declared = plugin.manifest.runtime.templateVariables { defs = declared }
            let rendered = try TemplateRenderer.render(
                template: tmplText,
                definitions: defs,
                values: vars
            )
            var ext = "conf"
            if let configuredExt = plugin.manifest.runtime.renderedFileExtension { ext = configuredExt }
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
        var vars: [String: String] = [:]
        if case let .none(extraArgs) = instance.configSource {
            for def in plugin.manifest.runtime.templateVariables ?? [] {
                if let fallback = def.defaultValue {
                    vars[def.name] = fallback
                }
            }
            for (key, value) in extraArgs {
                if Self.reservedVariables.contains(key) {
                    throw PiplyError(code: .invalidArgs, message: "Argument '\(key)' is reserved.")
                }
                vars[key] = value
            }
        }
        vars["socks_host"] = instance.socksEndpoint.host
        vars["socks_port"] = String(instance.socksEndpoint.port)
        vars["socks_addr"] = instance.socksEndpoint.displayString
        vars["log_path"] = logPath
        if let configPath {
            vars["config_path"] = configPath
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

struct ExecutableFileStat: Equatable, Sendable {
    let dev: dev_t
    let ino: ino_t
    let size: off_t
    let mtimeSec: Int
    let mtimeNsec: Int

    static func capture(atPath path: String) -> ExecutableFileStat? {
        let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        var info = stat()
        guard stat(resolved, &info) == 0 else { return nil }
        return ExecutableFileStat(
            dev: info.st_dev,
            ino: info.st_ino,
            size: info.st_size,
            mtimeSec: info.st_mtimespec.tv_sec,
            mtimeNsec: info.st_mtimespec.tv_nsec
        )
    }

    static func capturePreExec(
        atPath exePath: String,
        requiresDigest: Bool
    ) throws -> (stat: ExecutableFileStat, sha256: String?) {
        guard let preStat = capture(atPath: exePath) else {
            throw PiplyError(code: .permissionDenied, message: "Cannot stat executable '\(exePath)'.")
        }
        let sha = UpgradeAcceptanceStore.fileSHA256Hex(atPath: exePath)
        if requiresDigest && sha == nil {
            throw PiplyError(
                code: .permissionDenied,
                message: "Cannot read executable '\(exePath)' to compute required digest."
            )
        }
        return (preStat, sha)
    }
}
