import Foundation

public struct PluginSummaryItem: Sendable, Codable {
    public let id: String
    public let name: String
    public let source: PluginSourceKind
    public let isTrusted: Bool
    public let manifestSHA256: String
}

public struct DoctorReport: Sendable, Codable {
    public let version: String
    public let configRoot: String
    public let socketPathValid: Bool
    public let onlineOwnerReachable: Bool
    public let pluginCount: Int
    public let instanceCount: Int
}

enum CLICapabilityCommands {
    static func listExits(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try CLICommands.requireInstance(ctx: ctx, parsed: parsed, index: 1)
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        let res = try ctx.capabilityEngine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "telemetry.status",
            policy: .passiveOnly
        )
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "exits", data: res)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "active=\(res.projected["activeExit"] ?? .null)\n")
    }

    static func switchExit(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try CLICommands.requireInstance(ctx: ctx, parsed: parsed, index: 1)
        guard parsed.positionals.count > 2 else {
            throw PiplyError(code: .invalidArgs, message: "switch requires <instance-id> <exit-name>.")
        }
        let exitName = parsed.positionals[2]
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        if plugin.manifest.operation(id: "exits.select")?.mayPersistExternalConfig == true,
           case .externalConfig = inst.configSource,
           !parsed.hasFlag("--yes") {
            throw PiplyError(
                code: .invalidArgs,
                message: "Switching exits on an externalConfig instance may persist to disk; re-run with --yes."
            )
        }
        let ident = CLICommands.verifiedIdentity(ctx: ctx, instanceId: inst.id)
        let res = try ctx.capabilityEngine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "exits.select",
            inputs: ["exitName": exitName],
            policy: .explicitMutation,
            expectedIdentity: ident
        )
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "switch", data: res)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "switch \(inst.id) -> \(exitName): \(res.outcome.rawValue)\n")
    }

    static func listFlows(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try CLICommands.requireInstance(ctx: ctx, parsed: parsed, index: 1)
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        let res = try ctx.capabilityEngine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "flows.list",
            policy: .passiveOnly
        )
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "flows", data: res)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "flows outcome=\(res.outcome.rawValue)\n")
    }

    static func cutFlows(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try CLICommands.requireInstance(ctx: ctx, parsed: parsed, index: 1)
        guard let name = parsed.singleValue("--name"),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PiplyError(code: .invalidArgs, message: "cut-flows requires non-empty --name <pattern>.")
        }
        guard parsed.hasFlag("--yes") else {
            throw PiplyError(
                code: .invalidArgs,
                message: "cut-flows closes exact host and .name suffix matches; re-run with --yes."
            )
        }
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        let ident = CLICommands.verifiedIdentity(ctx: ctx, instanceId: inst.id)
        let res = try ctx.capabilityEngine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "flows.cutByName",
            inputs: ["name": name],
            policy: .explicitMutation,
            expectedIdentity: ident
        )
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "cut-flows", data: res)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "cut-flows \(name): \(res.outcome.rawValue)\n")
    }

    static func probeTargets(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try CLICommands.requireInstance(ctx: ctx, parsed: parsed, index: 1)
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        let res = try ctx.capabilityEngine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "exits.probeTargets",
            policy: .explicitActiveProbe
        )
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "probe-targets", data: res)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "probe-targets outcome=\(res.outcome.rawValue)\n")
    }

    static func handlePlugin(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let sub = parsed.positionals.count > 1 ? parsed.positionals[1] : ""
        switch sub {
        case "list": return try listPlugins(ctx: ctx, parsed: parsed)
        case "show": return try showPlugin(ctx: ctx, parsed: parsed)
        case "validate": return try validatePlugin(ctx: ctx, parsed: parsed)
        case "trust": return try trustPlugin(ctx: ctx, parsed: parsed)
        case "doctor": return try doctorPlugin(ctx: ctx, parsed: parsed)
        default: throw PiplyError(code: .invalidArgs, message: "Unknown plugin subcommand '\(sub)'.")
        }
    }

    static func handleConfig(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let sub = parsed.positionals.count > 1 ? parsed.positionals[1] : "show"
        switch sub {
        case "path": return configPath(ctx: ctx, parsed: parsed)
        case "show": return try configShow(ctx: ctx, parsed: parsed)
        case "get": return try configGet(ctx: ctx, parsed: parsed)
        case "set": return try configSet(ctx: ctx, parsed: parsed)
        default: throw PiplyError(code: .invalidArgs, message: "Unknown config subcommand '\(sub)'.")
        }
    }

    static func runDoctor(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let sockValid = (try? ControlSocketSecurity.validateSocketPath(ctx.paths.socketURL)) != nil
        let online = sockValid && ControlSocketClient().ping(socketURL: ctx.paths.socketURL, timeoutSec: 0.3)
        let plugins = try ctx.registry.discoverAll()
        let instances = try ctx.instanceStore.list()
        let report = DoctorReport(
            version: PiplyVersion.current,
            configRoot: ctx.paths.rootURL.path,
            socketPathValid: sockValid,
            onlineOwnerReachable: online,
            pluginCount: plugins.count,
            instanceCount: instances.count
        )
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "doctor", data: report)
        }
        return CLIExecutionResult(
            exitCode: 0,
            stdout: "piply \(report.version) root=\(report.configRoot) plugins=\(report.pluginCount)\n"
        )
    }

    static func queryRequestStatus(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        guard parsed.positionals.count > 1 else {
            throw PiplyError(code: .invalidArgs, message: "request-status requires <request-id>.")
        }
        let targetId = parsed.positionals[1]
        let req = ControlRPCRequest(command: "request.status", arguments: [targetId])
        do {
            let resp = try ControlSocketClient().send(
                request: req,
                socketURL: ctx.paths.socketURL,
                timeoutSec: 2.0
            )
            return CLIExecutionResult(exitCode: resp.exitCode, stdout: resp.stdout + "\n", stderr: resp.stderr)
        } catch {
            throw PiplyError(code: .runtimeError, message: "Unable to query online owner: \(error)")
        }
    }
}

private extension CLICapabilityCommands {
    static func trustPlugin(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        guard parsed.positionals.count > 2 else {
            throw PiplyError(code: .invalidArgs, message: "plugin trust requires <plugin-id>.")
        }
        guard parsed.hasFlag("--yes") else {
            throw PiplyError(code: .invalidArgs, message: "plugin trust requires --yes confirmation.")
        }
        let plugin = try ctx.registry.loadPlugin(id: parsed.positionals[2])
        let exe = try ctx.registry.resolveExecutable(for: plugin, override: parsed.singleValue("--executable"))
        try ctx.registry.trustUserPlugin(id: plugin.manifest.id, resolvedExecutable: exe)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(
                command: "plugin trust",
                data: ["pluginId": plugin.manifest.id, "sha256": plugin.manifestSHA256, "executable": exe]
            )
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Trusted plugin \(plugin.manifest.id).\n")
    }

    static func doctorPlugin(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        guard parsed.positionals.count > 2 else {
            throw PiplyError(code: .invalidArgs, message: "plugin doctor requires <plugin-id>.")
        }
        let plugin = try ctx.registry.loadPlugin(id: parsed.positionals[2])
        let inst: InstanceDefinition
        if let instId = parsed.singleValue("--instance") {
            guard let found = try ctx.instanceStore.get(id: instId) else {
                throw PiplyError(code: .notFound, message: "Instance '\(instId)' not found.")
            }
            inst = found
        } else if let first = try ctx.instanceStore.list().first(where: { $0.pluginId == plugin.manifest.id }) {
            inst = first
        } else {
            throw PiplyError(code: .notFound, message: "No instance configured for plugin '\(plugin.manifest.id)'.")
        }
        let report = ctx.capabilityEngine.runPassiveDoctor(plugin: plugin, instance: inst, budgetSec: 9.0)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "plugin doctor", data: report)
        }
        let lines = report.results.map { "\($0.operationId): \($0.status.rawValue)" }
        return CLIExecutionResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    static func readConfigKey(cfg: PiplyConfig, key: String) throws -> String {
        switch key {
        case "quitPolicy": return cfg.quitPolicy.rawValue
        case "launchAtLogin": return String(cfg.launchAtLogin)
        case "portPool.startPort": return String(cfg.portPool.startPort)
        case "portPool.endPort": return String(cfg.portPool.endPort)
        case "logBufferLines": return String(cfg.logBufferLines)
        case "logBufferMaxBytes": return String(cfg.logBufferMaxBytes)
        case "probeTimeoutMs": return String(cfg.probeTimeoutMs)
        default: throw PiplyError(code: .invalidArgs, message: "Unknown config key '\(key)'.")
        }
    }

    static func listPlugins(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let items = try ctx.registry.discoverAll().map {
            PluginSummaryItem(
                id: $0.manifest.id,
                name: $0.manifest.name,
                source: $0.source,
                isTrusted: $0.isTrusted,
                manifestSHA256: $0.manifestSHA256
            )
        }
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "plugin list", data: items)
        }
        let lines = items.map { "\($0.id)\t\($0.source.rawValue)\ttrusted=\($0.isTrusted)" }
        return CLIExecutionResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    static func showPlugin(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        guard parsed.positionals.count > 2 else {
            throw PiplyError(code: .invalidArgs, message: "plugin show requires <plugin-id>.")
        }
        let plugin = try ctx.registry.loadPlugin(id: parsed.positionals[2])
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "plugin show", data: plugin.manifest)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "\(plugin.manifest.id): \(plugin.manifest.summary)\n")
    }

    static func validatePlugin(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        guard parsed.positionals.count > 2 else {
            throw PiplyError(code: .invalidArgs, message: "plugin validate requires <manifest-or-dir-path>.")
        }
        let url = URL(fileURLWithPath: parsed.positionals[2])
        let manifestURL = url.lastPathComponent == "manifest.json" ? url : url.appendingPathComponent("manifest.json")
        let manifest = try ctx.registry.validateManifestFile(at: manifestURL)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "plugin validate", data: manifest)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Valid plugin manifest: \(manifest.id)\n")
    }

    static func configPath(ctx: CLIContext, parsed: ParsedCLIArgs) -> CLIExecutionResult {
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "config path", data: ["path": ctx.paths.configFileURL.path])
        }
        return CLIExecutionResult(exitCode: 0, stdout: ctx.paths.configFileURL.path + "\n")
    }

    static func configShow(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let cfg = try ctx.configStore.load()
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "config show", data: cfg)
        }
        return CLIExecutionResult(exitCode: 0, stdout: CLIFormatter.encodeJSON(cfg) + "\n")
    }

    static func configGet(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        guard parsed.positionals.count > 2 else {
            throw PiplyError(code: .invalidArgs, message: "config get requires <key>.")
        }
        let cfg = try ctx.configStore.load()
        let key = parsed.positionals[2]
        let val = try readConfigKey(cfg: cfg, key: key)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "config get", data: ["key": key, "value": val])
        }
        return CLIExecutionResult(exitCode: 0, stdout: val + "\n")
    }

    static func configSet(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        guard parsed.positionals.count > 3 else {
            throw PiplyError(code: .invalidArgs, message: "config set requires <key> <value>.")
        }
        var cfg = try ctx.configStore.load()
        try applyConfigKey(cfg: &cfg, key: parsed.positionals[2], value: parsed.positionals[3])
        try ctx.configStore.save(cfg)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "config set", data: cfg)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Updated \(parsed.positionals[2]).\n")
    }

    static func applyConfigKey(cfg: inout PiplyConfig, key: String, value: String) throws {
        switch key {
        case "quitPolicy":
            cfg.quitPolicy = try parseEnum(QuitPolicy.self, value: value, key: key)
        case "launchAtLogin":
            cfg.launchAtLogin = try parseBool(value)
        case "portPool.startPort":
            cfg.portPool.startPort = try parseInt(value)
        case "portPool.endPort":
            cfg.portPool.endPort = try parseInt(value)
        case "logBufferLines":
            cfg.logBufferLines = try parseInt(value)
        case "logBufferMaxBytes":
            cfg.logBufferMaxBytes = try parseInt(value)
        case "probeTimeoutMs":
            cfg.probeTimeoutMs = try parseInt(value)
        default:
            throw PiplyError(code: .invalidArgs, message: "Unknown config key '\(key)'.")
        }
    }

    static func parseEnum<T: RawRepresentable>(_ type: T.Type, value: String, key: String) throws -> T
    where T.RawValue == String {
        guard let parsed = T(rawValue: value) else {
            throw PiplyError(code: .invalidArgs, message: "Invalid \(key) '\(value)'.")
        }
        return parsed
    }

    static func parseBool(_ value: String) throws -> Bool {
        guard let flag = Bool(value) else {
            throw PiplyError(code: .invalidArgs, message: "Invalid bool '\(value)'.")
        }
        return flag
    }

    static func parseInt(_ value: String) throws -> Int {
        guard let num = Int(value) else {
            throw PiplyError(code: .invalidArgs, message: "Invalid int '\(value)'.")
        }
        return num
    }
}
