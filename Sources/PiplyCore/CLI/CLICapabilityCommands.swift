import Foundation

enum CLICapabilityCommands {
    static func listExits(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try CLICommands.requireInstance(ctx: ctx, parsed: parsed, index: 1)
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        let pinned = try? ctx.supervisor.readPidState(instanceId: inst.id)
        let res = try ctx.capabilityEngine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "telemetry.status",
            policy: .passiveOnly,
            pinnedState: pinned
        )
        return formatCapabilityResult(
            command: "exits",
            res: res,
            parsed: parsed,
            plainText: "active=\(res.projected["activeExit"] ?? .null)\n"
        )
    }

    static func switchExit(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try CLICommands.requireInstance(ctx: ctx, parsed: parsed, index: 1)
        guard parsed.positionals.count > 2 else {
            throw PiplyError(code: .invalidArgs, message: "switch requires <instance-id> <exit-name>.")
        }
        let exitName = parsed.positionals[2]
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        let pinned = try? ctx.supervisor.readPidState(instanceId: inst.id)
        let plan = try ctx.capabilityEngine.planExitSwitch(
            plugin: plugin,
            instance: inst,
            exitName: exitName,
            pinnedState: pinned
        )
        let ident = CLICommands.verifiedIdentity(ctx: ctx, instanceId: inst.id)
        let freshPinned = try? ctx.supervisor.readPidState(instanceId: inst.id)
        let res = try ctx.capabilityEngine.executeExitSwitch(
            plan: plan,
            plugin: plugin,
            instance: inst,
            confirmedExternalWrite: parsed.hasFlag("--yes"),
            expectedIdentity: ident,
            pinnedState: freshPinned
        )
        let suffix = res.outcome == .pendingRestart ? "pendingRestart (restart required)" : res.outcome.rawValue
        return formatCapabilityResult(
            command: "switch",
            res: res,
            parsed: parsed,
            plainText: "switch \(inst.id) -> \(exitName): \(suffix)\n"
        )
    }

    static func listFlows(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try CLICommands.requireInstance(ctx: ctx, parsed: parsed, index: 1)
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        let pinned = try? ctx.supervisor.readPidState(instanceId: inst.id)
        let res = try ctx.capabilityEngine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "flows.list",
            policy: .passiveOnly,
            pinnedState: pinned
        )
        return formatCapabilityResult(
            command: "flows",
            res: res,
            parsed: parsed,
            plainText: "flows outcome=\(res.outcome.rawValue)\n"
        )
    }

    static func cutFlows(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try CLICommands.requireInstance(ctx: ctx, parsed: parsed, index: 1)
        guard let name = parsed.singleValue("--name"),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PiplyError(code: .invalidArgs, message: "cut-flows requires non-empty --name <pattern>.")
        }
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        let pinned = try? ctx.supervisor.readPidState(instanceId: inst.id)
        let plan = try ctx.capabilityEngine.planFlowCut(
            plugin: plugin,
            instance: inst,
            pattern: name,
            pinnedState: pinned
        )
        if !parsed.hasFlag("--yes") {
            let msg = "Group flow cut for '\(plan.pattern)' "
                + "(\(plan.exactMatchCount) exact, \(plan.suffixMatchCount) suffix) requires --yes confirmation."
            if parsed.jsonOutput {
                let errPayload = CLIErrorPayload(code: PiplyErrorCode.invalidArgs.rawValue, message: msg)
                let env = CLIEnvelope(ok: false, command: "cut-flows", data: plan, error: errPayload)
                return CLIExecutionResult(
                    exitCode: PiplyErrorCode.invalidArgs.exitCode,
                    stdout: CLIFormatter.encodeJSON(env) + "\n"
                )
            }
            let preview = plan.matchedRows.prefix(5).map { "  - \($0.id) \($0.name) (\($0.matchKind))" }
                .joined(separator: "\n")
            let details = preview.isEmpty ? "" : "\n\(preview)"
            return CLIExecutionResult(
                exitCode: PiplyErrorCode.invalidArgs.exitCode,
                stdout: "",
                stderr: "[\(PiplyErrorCode.invalidArgs.rawValue)] \(msg)\n\(plan.scopeDescription)\(details)\n"
            )
        }
        let ident = CLICommands.verifiedIdentity(ctx: ctx, instanceId: inst.id)
        let freshPinned = try? ctx.supervisor.readPidState(instanceId: inst.id)
        let res = try ctx.capabilityEngine.executeFlowCut(
            plan: plan,
            plugin: plugin,
            instance: inst,
            confirmedGroupCut: true,
            expectedIdentity: ident,
            pinnedState: freshPinned
        )
        let closedLabel = res.projected["closed"]?.int(at: []).map(String.init) ?? "unknown"
        return formatCapabilityResult(
            command: "cut-flows",
            res: res,
            parsed: parsed,
            plainText: "cut-flows \(name): \(res.outcome.rawValue) closed=\(closedLabel)\n"
        )
    }

    static func probeTargets(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try CLICommands.requireInstance(ctx: ctx, parsed: parsed, index: 1)
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        let pinned = try? ctx.supervisor.readPidState(instanceId: inst.id)
        let res = try ctx.capabilityEngine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: "exits.probeTargets",
            policy: .explicitActiveProbe,
            pinnedState: pinned
        )
        return formatCapabilityResult(
            command: "probe-targets",
            res: res,
            parsed: parsed,
            plainText: "probe-targets outcome=\(res.outcome.rawValue)\n"
        )
    }

    static func handlePlugin(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let sub = parsed.positionals.count > 1 ? parsed.positionals[1] : ""
        switch sub {
        case "list":
            try parsed.validateGrammar(minPositionals: 2, maxPositionals: 2)
            return try listPlugins(ctx: ctx, parsed: parsed)
        case "show":
            try parsed.validateGrammar(minPositionals: 3, maxPositionals: 3)
            return try showPlugin(ctx: ctx, parsed: parsed)
        case "validate":
            try parsed.validateGrammar(minPositionals: 3, maxPositionals: 3)
            return try validatePlugin(ctx: ctx, parsed: parsed)
        case "trust":
            try parsed.validateGrammar(
                allowedValueFlags: ["--executable"], allowedBoolFlags: ["--yes"], minPositionals: 3, maxPositionals: 3
            )
            return try trustPlugin(ctx: ctx, parsed: parsed)
        case "doctor":
            try parsed.validateGrammar(allowedValueFlags: ["--instance"], minPositionals: 3, maxPositionals: 3)
            return try doctorPlugin(ctx: ctx, parsed: parsed)
        default: throw PiplyError(code: .invalidArgs, message: "Unknown plugin subcommand '\(sub)'.")
        }
    }

    static func handleConfig(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let sub = parsed.positionals.count > 1 ? parsed.positionals[1] : "show"
        switch sub {
        case "path":
            try parsed.validateGrammar(minPositionals: 2, maxPositionals: 2)
            return configPath(ctx: ctx, parsed: parsed)
        case "show":
            try parsed.validateGrammar(minPositionals: 1, maxPositionals: 2)
            return try configShow(ctx: ctx, parsed: parsed)
        case "get":
            try parsed.validateGrammar(minPositionals: 3, maxPositionals: 3)
            return try configGet(ctx: ctx, parsed: parsed)
        case "set":
            try parsed.validateGrammar(minPositionals: 4, maxPositionals: 4)
            return try configSet(ctx: ctx, parsed: parsed)
        default: throw PiplyError(code: .invalidArgs, message: "Unknown config subcommand '\(sub)'.")
        }
    }

    static func runDoctor(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let envDiag = EnvironmentDiagnosticsSnapshot.inspect(paths: ctx.paths)
        let plugins = try ctx.registry.discoverAll()
        let instances = try ctx.instanceStore.list()
        let report = DoctorReport(
            version: PiplyVersion.current,
            configRoot: envDiag.configRoot,
            rootDirectoryMode: envDiag.rootDirectoryMode,
            rootDirectoryPrivate: envDiag.rootDirectoryPrivate,
            socketPathValid: envDiag.socketPathValid,
            socketExists: envDiag.socketExists,
            onlineOwnerReachable: envDiag.onlineOwnerReachable,
            cliSymlinkStatus: envDiag.cliSymlinkStatus,
            pluginCount: plugins.count,
            instanceCount: instances.count
        )
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "doctor", data: report)
        }
        return CLIExecutionResult(
            exitCode: 0,
            stdout: "piply \(report.version) root=\(report.configRoot) mode=\(report.rootDirectoryMode) "
                + "cliLink=\(report.cliSymlinkStatus) plugins=\(report.pluginCount) "
                + "online=\(report.onlineOwnerReachable)\n"
        )
    }

    static func queryRequestStatus(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        guard parsed.positionals.count > 1 else {
            throw PiplyError(code: .invalidArgs, message: "request-status requires <request-id>.")
        }
        let targetId = parsed.positionals[1]
        var args = [targetId]
        if parsed.jsonOutput { args.append("--json") }
        let req = ControlRPCRequest(command: "request.status", arguments: args)
        do {
            let resp = try ControlSocketClient().send(
                request: req,
                socketURL: ctx.paths.socketURL,
                timeoutSec: 2.0
            )
            let out = resp.stdout.hasSuffix("\n") ? resp.stdout : resp.stdout + "\n"
            return CLIExecutionResult(exitCode: resp.exitCode, stdout: out, stderr: resp.stderr)
        } catch {
            throw PiplyError(code: .runtimeError, message: "Unable to query online owner: \(error)")
        }
    }
}

private extension CLICapabilityCommands {
    /// Centralized capability outcome mapper: never reports unsupported, rejected, or mismatched writes as ok/0 (P1-15).
    static func formatCapabilityResult(
        command: String,
        res: CapabilityInvocationResult,
        parsed: ParsedCLIArgs,
        plainText: String
    ) -> CLIExecutionResult {
        if res.outcome == .unsupported {
            return formatCapabilityError(
                command: command,
                code: .capabilityUnsupported,
                message: "Operation '\(res.operationId)' is unsupported by the running endpoint.",
                data: res,
                jsonOutput: parsed.jsonOutput
            )
        }
        if res.outcome == .rejected {
            return formatCapabilityError(
                command: command,
                code: .runtimeError,
                message: "Operation '\(res.operationId)' was rejected (HTTP \(res.statusCode ?? 0)).",
                data: res,
                jsonOutput: parsed.jsonOutput
            )
        }
        if res.drifts.contains(where: { $0.kind == .reconcileMismatch || $0.kind == .invalidPayload }) {
            return formatCapabilityError(
                command: command,
                code: .indeterminate,
                message: "Operation '\(res.operationId)' produced invalid or mismatched confirmation.",
                data: res,
                jsonOutput: parsed.jsonOutput
            )
        }
        if res.effectClass == .mutation && res.drifts.contains(where: { $0.kind == .missingRequired }) {
            return formatCapabilityError(
                command: command,
                code: .indeterminate,
                message: "Operation '\(res.operationId)' applied without required confirmation evidence.",
                data: res,
                jsonOutput: parsed.jsonOutput
            )
        }
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: command, data: res)
        }
        return CLIExecutionResult(exitCode: 0, stdout: plainText)
    }

    static func formatCapabilityError(
        command: String,
        code: PiplyErrorCode,
        message: String,
        data: CapabilityInvocationResult,
        jsonOutput: Bool
    ) -> CLIExecutionResult {
        if jsonOutput {
            let errPayload = CLIErrorPayload(code: code.rawValue, message: message)
            let env = CLIEnvelope(ok: false, command: command, data: data, error: errPayload)
            return CLIExecutionResult(exitCode: code.exitCode, stdout: CLIFormatter.encodeJSON(env) + "\n")
        }
        return CLIExecutionResult(exitCode: code.exitCode, stdout: "", stderr: "[\(code.rawValue)] \(message)\n")
    }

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
            guard found.pluginId == plugin.manifest.id else {
                throw PiplyError(
                    code: .invalidArgs,
                    message: "Instance '\(instId)' belongs to plugin '\(found.pluginId)', not '\(plugin.manifest.id)'."
                )
            }
            inst = found
        } else if let first = try ctx.instanceStore.list().first(where: { $0.pluginId == plugin.manifest.id }) {
            inst = first
        } else {
            throw PiplyError(code: .notFound, message: "No instance configured for plugin '\(plugin.manifest.id)'.")
        }
        let pinned = try? ctx.supervisor.readPidState(instanceId: inst.id)
        let report = ctx.capabilityEngine.runPassiveDoctor(
            plugin: plugin,
            instance: inst,
            pinnedState: pinned,
            budgetSec: 9.0
        )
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
        let key = parsed.positionals[2]
        let value = parsed.positionals[3]
        let cfg = try ctx.configStore.modify { current in
            try applyConfigKey(cfg: &current, key: key, value: value)
        }
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "config set", data: cfg)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Updated \(key).\n")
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
            throw PiplyError(code: .invalidArgs, message: "Invalid value '\(value)' for \(key).")
        }
        return parsed
    }

    static func parseBool(_ value: String) throws -> Bool {
        if value == "true" { return true }
        if value == "false" { return false }
        throw PiplyError(code: .invalidArgs, message: "Expected true or false, got '\(value)'.")
    }

    static func parseInt(_ value: String) throws -> Int {
        guard let num = Int(value) else {
            throw PiplyError(code: .invalidArgs, message: "Expected integer, got '\(value)'.")
        }
        return num
    }
}
