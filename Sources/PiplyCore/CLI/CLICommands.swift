import Foundation

public struct CLIContext: Sendable {
    public let paths: ConfigPaths
    public let configStore: ConfigStore
    public let instanceStore: InstanceStore
    public let trustStore: TrustStore
    public let registry: PluginRegistry
    public let supervisor: InstanceSupervisor
    public let capabilityEngine: CapabilityEngine
    public let inspector: any ProcessInspecting

    public init(paths: ConfigPaths, ownerTag: String = "cli") {
        self.paths = paths
        self.configStore = ConfigStore(paths: paths)
        self.instanceStore = InstanceStore(paths: paths)
        self.trustStore = TrustStore(paths: paths)
        let reg = PluginRegistry(paths: paths)
        self.registry = reg
        let insp = DarwinProcessInspector()
        self.inspector = insp
        self.supervisor = InstanceSupervisor(paths: paths, registry: reg, inspector: insp, ownerTag: ownerTag)
        self.capabilityEngine = CapabilityEngine(prover: DarwinPeerIdentityProver(inspector: insp))
    }
}

public struct InstanceInspectPayload: Sendable, Codable {
    public let snapshot: InstanceRuntimeSnapshot
    public let capabilities: [CapabilityAvailability]
    public let telemetry: [String: CapabilityInvocationResult]
}

public struct BatchActionItem: Sendable, Codable {
    public let instanceId: String
    public let ok: Bool
    public let pid: Int32?
    public let error: String?
}

enum CLICommands {
    static func listInstances(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let instances = try ctx.instanceStore.list()
        let snapshots = instances.map { ctx.supervisor.snapshot(instance: $0) }
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "ls", data: snapshots)
        }
        if snapshots.isEmpty {
            return CLIExecutionResult(exitCode: 0, stdout: "No instances configured.\n")
        }
        let lines = snapshots.map { snap -> String in
            let pidStr = snap.pid.map { String($0) } ?? "-"
            let badge = snap.logSignal.map { " [\($0.badge)]" } ?? ""
            return "\(snap.instance.id)\t\(snap.observedState.rawValue)\tpid=\(pidStr)"
                + "\t\(snap.instance.socksEndpoint.displayString)\(badge)"
        }
        return CLIExecutionResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    static func inspectInstance(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try requireInstance(ctx: ctx, parsed: parsed, index: 1)
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        let snap = ctx.supervisor.snapshot(instance: inst)
        let hasIdent = verifiedIdentity(ctx: ctx, instanceId: inst.id) != nil
        let caps = ctx.capabilityEngine.availableCapabilities(
            plugin: plugin,
            instance: inst,
            hasVerifiedIdentity: hasIdent
        )
        let raw = parsed.hasFlag("--raw")
        var telemetry: [String: CapabilityInvocationResult] = [:]
        if snap.observedState == .running {
            for op in plugin.manifest.passiveReadOperations() where op.id.hasPrefix("telemetry.") {
                if let res = try? ctx.capabilityEngine.invoke(
                    plugin: plugin,
                    instance: inst,
                    operationId: op.id,
                    policy: .passiveOnly,
                    includeSafeSchema: raw
                ) {
                    telemetry[op.id] = res
                }
            }
        }
        let payload = InstanceInspectPayload(snapshot: snap, capabilities: caps, telemetry: telemetry)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "inspect", data: payload)
        }
        let summary = "id=\(inst.id) state=\(snap.observedState.rawValue) "
            + "socks=\(inst.socksEndpoint.displayString) capabilities=\(caps.count)\n"
        return CLIExecutionResult(exitCode: 0, stdout: summary)
    }

    static func startInstances(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        if parsed.hasFlag("--all") {
            let instances = try ctx.instanceStore.list()
            var items: [BatchActionItem] = []
            var hadError = false
            for inst in instances {
                do {
                    let rec = try ctx.supervisor.start(instanceId: inst.id)
                    items.append(BatchActionItem(instanceId: inst.id, ok: true, pid: rec.pid, error: nil))
                } catch {
                    hadError = true
                    items.append(BatchActionItem(instanceId: inst.id, ok: false, pid: nil, error: "\(error)"))
                }
            }
            let code: Int32 = hadError ? 1 : 0
            if parsed.jsonOutput {
                let env = CLIEnvelope(ok: !hadError, command: "start", data: items)
                return CLIExecutionResult(exitCode: code, stdout: CLIFormatter.encodeJSON(env) + "\n")
            }
            return CLIExecutionResult(exitCode: code, stdout: "Started \(items.filter(\.ok).count)/\(items.count).\n")
        }
        let inst = try requireInstance(ctx: ctx, parsed: parsed, index: 1)
        let rec = try ctx.supervisor.start(instanceId: inst.id)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "start", data: rec)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Started \(inst.id) (pid=\(rec.pid ?? 0)).\n")
    }

    static func stopInstances(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let timeoutSec = parsed.singleValue("--timeout").flatMap(Int.init)
        if parsed.hasFlag("--all") {
            let instances = try ctx.instanceStore.list()
            var items: [BatchActionItem] = []
            for inst in instances {
                try stopOne(ctx: ctx, inst: inst, timeoutSec: timeoutSec)
                items.append(BatchActionItem(instanceId: inst.id, ok: true, pid: nil, error: nil))
            }
            if parsed.jsonOutput {
                return CLIFormatter.successJSON(command: "stop", data: items)
            }
            return CLIExecutionResult(exitCode: 0, stdout: "Stopped \(items.count) instance(s).\n")
        }
        let inst = try requireInstance(ctx: ctx, parsed: parsed, index: 1)
        try stopOne(ctx: ctx, inst: inst, timeoutSec: timeoutSec)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "stop", data: ["instanceId": inst.id, "state": "stopped"])
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Stopped \(inst.id).\n")
    }

    static func restartInstance(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try requireInstance(ctx: ctx, parsed: parsed, index: 1)
        let timeoutSec = parsed.singleValue("--timeout").flatMap(Int.init)
        try stopOne(ctx: ctx, inst: inst, timeoutSec: timeoutSec)
        let rec = try ctx.supervisor.start(instanceId: inst.id)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "restart", data: rec)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Restarted \(inst.id) (pid=\(rec.pid ?? 0)).\n")
    }

    static func addInstance(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        guard let id = parsed.singleValue("--id"),
              let pluginId = parsed.singleValue("--plugin"),
              let mode = parsed.singleValue("--config-mode"),
              let socksRaw = parsed.singleValue("--socks") else {
            throw PiplyError(
                code: .invalidArgs,
                message: "add requires --id, --plugin, --config-mode, and --socks."
            )
        }
        _ = try ctx.registry.loadPlugin(id: pluginId)
        let source = try parseConfigSource(mode: mode, parsed: parsed)
        let socks = try HostPort.parse(socksRaw)
        let metrics = try parsed.singleValue("--metrics").map { try HostPort.parse($0) }
        let control = try parsed.singleValue("--control").map { try LocalEndpoint.parse($0) }
        let bindPolicy = try parseBindPolicy(parsed.singleValue("--bind-policy"))
        let inst = InstanceDefinition(
            id: id,
            name: parsed.singleValue("--name") ?? id,
            pluginId: pluginId,
            configSource: source,
            socksEndpoint: socks,
            metricsEndpoint: metrics,
            controlEndpoint: control,
            bindPolicy: bindPolicy,
            executableOverride: parsed.singleValue("--executable")
        )
        try ctx.instanceStore.upsert(inst)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "add", data: inst)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Saved instance \(inst.id).\n")
    }

    static func setInstance(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        var inst = try requireInstance(ctx: ctx, parsed: parsed, index: 1)
        if let name = parsed.singleValue("--name") { inst.name = name }
        if let socksRaw = parsed.singleValue("--socks") { inst.socksEndpoint = try HostPort.parse(socksRaw) }
        if let mRaw = parsed.singleValue("--metrics") { inst.metricsEndpoint = try HostPort.parse(mRaw) }
        if let cRaw = parsed.singleValue("--control") { inst.controlEndpoint = try LocalEndpoint.parse(cRaw) }
        if let pol = parsed.singleValue("--bind-policy") { inst.bindPolicy = try parseBindPolicy(pol) }
        if let exe = parsed.singleValue("--executable") { inst.executableOverride = exe }
        try ctx.instanceStore.upsert(inst)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "set", data: inst)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Updated instance \(inst.id).\n")
    }

    static func removeInstance(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try requireInstance(ctx: ctx, parsed: parsed, index: 1)
        guard parsed.hasFlag("--yes") else {
            throw PiplyError(code: .invalidArgs, message: "rm requires --yes confirmation.")
        }
        try stopOne(ctx: ctx, inst: inst, timeoutSec: 3)
        _ = try ctx.instanceStore.remove(id: inst.id)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "rm", data: ["removed": inst.id])
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Removed instance \(inst.id).\n")
    }

    static func probeInstances(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let targets: [InstanceDefinition] = parsed.hasFlag("--all")
            ? try ctx.instanceStore.list()
            : [try requireInstance(ctx: ctx, parsed: parsed, index: 1)]
        let connectTarget = try parsed.singleValue("--connect-target").map { try HostPort.parse($0) }
        let echoTarget = try parsed.singleValue("--echo-target").map { try HostPort.parse($0) }
        let verifier = SOCKS5Verifier(ownershipChecker: ctx.inspector)
        var reports: [String: SOCKS5ProbeReport] = [:]
        var allOK = true
        for inst in targets {
            let pid = ctx.supervisor.snapshot(instance: inst).pid
            let opts = SOCKS5ProbeOptions(
                timeoutMs: 5000,
                connectTarget: connectTarget,
                echoTarget: echoTarget
            )
            let rep = verifier.probe(endpoint: inst.socksEndpoint, expectedPid: pid, options: opts)
            reports[inst.id] = rep
            if !rep.isHealthy { allOK = false }
        }
        let code: Int32 = allOK ? 0 : 1
        if parsed.jsonOutput {
            let env = CLIEnvelope(ok: allOK, command: "probe", data: reports)
            return CLIExecutionResult(exitCode: code, stdout: CLIFormatter.encodeJSON(env) + "\n")
        }
        let summary = reports.keys.sorted().map { id -> String in
            let passed = reports[id]?.isHealthy == true ? "ok" : "failed"
            return "\(id): \(passed)"
        }.joined(separator: "\n")
        return CLIExecutionResult(exitCode: code, stdout: summary + "\n")
    }

    static func readLogs(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try requireInstance(ctx: ctx, parsed: parsed, index: 1)
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        let maxLines = parsed.singleValue("-n").flatMap(Int.init)
            ?? parsed.singleValue("--lines").flatMap(Int.init) ?? 100
        let redactor = LogRedactor(
            patterns: plugin.manifest.runtime.logRedactPatterns ?? [],
            signals: plugin.manifest.health.logSignals ?? []
        )
        let tail = try LogSinkManager.readTail(
            logURL: ctx.paths.logFileURL(for: inst.id),
            maxLines: max(1, min(maxLines, 2000)),
            redactor: redactor
        )
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "logs", data: tail)
        }
        let text = tail.lines.isEmpty ? "" : tail.lines.joined(separator: "\n") + "\n"
        return CLIExecutionResult(exitCode: 0, stdout: text)
    }

    static func requireInstance(ctx: CLIContext, parsed: ParsedCLIArgs, index: Int) throws -> InstanceDefinition {
        guard parsed.positionals.count > index else {
            throw PiplyError(code: .invalidArgs, message: "Missing instance ID argument.")
        }
        let id = parsed.positionals[index]
        guard let inst = try ctx.instanceStore.get(id: id) else {
            throw PiplyError(code: .notFound, message: "Instance '\(id)' not found.")
        }
        return inst
    }

    static func verifiedIdentity(ctx: CLIContext, instanceId: String) -> ProcessIdentity? {
        guard let rec = try? ctx.supervisor.readPidState(instanceId: instanceId),
              let ident = rec.identity,
              let live = ctx.inspector.liveIdentity(pid: ident.pid),
              live.matchesStableIdentity(ident) else {
            return nil
        }
        return ident
    }

    static func stopOne(ctx: CLIContext, inst: InstanceDefinition, timeoutSec: Int?) throws {
        let plugin = try? ctx.registry.loadPlugin(id: inst.pluginId)
        let preferOp = plugin?.manifest.runtime.gracefulShutdown?.preferOperation
        let effectiveTimeout = timeoutSec ?? plugin?.manifest.runtime.gracefulShutdown?.timeoutSec ?? 3
        try ctx.supervisor.stop(instanceId: inst.id, timeoutSec: effectiveTimeout) { state in
            guard let plugin, let opId = preferOp, let ident = state.identity else { return false }
            let res = try? ctx.capabilityEngine.invoke(
                plugin: plugin,
                instance: inst,
                operationId: opId,
                policy: .explicitMutation,
                expectedIdentity: ident
            )
            return res?.outcome == .applied
        }
    }

    private static func parseConfigSource(mode: String, parsed: ParsedCLIArgs) throws -> ConfigSource {
        switch mode {
        case "external":
            guard let path = parsed.singleValue("--config-file") else {
                throw PiplyError(code: .invalidArgs, message: "external mode requires --config-file <path>.")
            }
            return .externalConfig(ExternalConfigSource(path: path))
        case "template":
            return .template(TemplateConfigSource(variables: try parseKeyValues(parsed.allValues("--var"))))
        case "none":
            return .none(arguments: try parseKeyValues(parsed.allValues("--arg")))
        default:
            throw PiplyError(code: .invalidArgs, message: "Invalid --config-mode '\(mode)'; external|template|none.")
        }
    }

    private static func parseKeyValues(_ items: [String]) throws -> [String: String] {
        var out: [String: String] = [:]
        for item in items {
            guard let eq = item.firstIndex(of: "=") else {
                throw PiplyError(code: .invalidArgs, message: "Expected key=value pair, got '\(item)'.")
            }
            let key = String(item[..<eq])
            let val = String(item[item.index(after: eq)...])
            out[key] = val
        }
        return out
    }

    private static func parseBindPolicy(_ raw: String?) throws -> BindPolicy {
        guard let raw else { return .loopbackOnly }
        guard let policy = BindPolicy(rawValue: raw) else {
            throw PiplyError(code: .invalidArgs, message: "Invalid --bind-policy '\(raw)'.")
        }
        return policy
    }
}
