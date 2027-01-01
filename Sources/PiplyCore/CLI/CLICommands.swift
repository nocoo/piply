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
    public let onStreamLine: (@Sendable (String) -> Void)?

    public init(
        paths: ConfigPaths,
        ownerTag: String = "cli",
        supervisor: InstanceSupervisor? = nil,
        inspector: any ProcessInspecting = DarwinProcessInspector(),
        writeLease: OwnerWriteLease? = nil,
        onStreamLine: (@Sendable (String) -> Void)? = nil
    ) {
        self.paths = paths
        self.configStore = ConfigStore(paths: paths, writeLease: writeLease)
        self.instanceStore = InstanceStore(paths: paths, writeLease: writeLease)
        self.trustStore = TrustStore(paths: paths, writeLease: writeLease)
        let reg = PluginRegistry(paths: paths, writeLease: writeLease)
        self.registry = reg
        self.inspector = inspector
        self.onStreamLine = onStreamLine
        self.supervisor = supervisor ?? InstanceSupervisor(
            paths: paths,
            registry: reg,
            inspector: inspector,
            ownerTag: ownerTag,
            writeLease: writeLease
        )
        self.capabilityEngine = CapabilityEngine(
            prover: DarwinPeerIdentityProver(inspector: inspector),
            acceptanceStore: UpgradeAcceptanceStore(paths: paths),
            writeLease: writeLease
        )
    }
}

/// Redacted diagnostic representation of an instance: strips raw template/argument values (P1-13).
public struct DiagnosticConfigSummary: Sendable, Codable, Equatable {
    public let mode: String
    public let externalPath: String?
    public let configuredKeys: [String]

    public init(from source: ConfigSource) {
        self.mode = source.modeKey
        switch source {
        case let .externalConfig(ext):
            self.externalPath = ext.path
            self.configuredKeys = []
        case let .template(tpl):
            self.externalPath = nil
            self.configuredKeys = tpl.variables.keys.sorted()
        case let .none(args):
            self.externalPath = nil
            self.configuredKeys = args.keys.sorted()
        }
    }
}

public struct DiagnosticInstanceSnapshot: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let pluginId: String
    public let configSummary: DiagnosticConfigSummary
    public let socksEndpoint: HostPort
    public let metricsEndpoint: HostPort?
    public let controlEndpoint: LocalEndpoint?
    public let bindPolicy: BindPolicy
    public let autoStart: Bool
    public let desiredState: DesiredState
    public let executableOverride: String?
    public let observedState: ObservedState
    public let recordState: PidRecordState?
    public let pid: Int32?
    public let generation: Int?
    public let launchId: String?
    public let manifestSHA256: String?
    public let executableSHA256: String?
    public let owner: String?
    public let logSignal: LogSignalRule?
    public let uptimeSec: Int?
    public let restartCount: Int
    public let health: InstanceHealthStatus
    public let latencyMs: Double?
    public let consecutiveFailures: Int
    public let lastError: String?
    public let binaryOutdated: Bool
    public let healthCheck: HealthCheckConfig?

    public init(from snap: InstanceRuntimeSnapshot) {
        self.id = snap.instance.id
        self.name = snap.instance.name
        self.pluginId = snap.instance.pluginId
        self.configSummary = DiagnosticConfigSummary(from: snap.instance.configSource)
        self.socksEndpoint = snap.instance.socksEndpoint
        self.metricsEndpoint = snap.instance.metricsEndpoint
        self.controlEndpoint = snap.instance.controlEndpoint
        self.bindPolicy = snap.instance.bindPolicy
        self.autoStart = snap.instance.autoStart
        self.desiredState = snap.instance.desiredState
        self.executableOverride = snap.instance.executableOverride
        self.observedState = snap.observedState
        self.recordState = snap.recordState
        self.pid = snap.pid
        self.generation = snap.generation
        self.launchId = snap.launchId
        self.manifestSHA256 = snap.manifestSHA256
        self.executableSHA256 = snap.executableSHA256
        self.owner = snap.owner
        self.logSignal = snap.logSignal
        self.uptimeSec = snap.uptimeSec
        self.restartCount = snap.restartCount
        self.health = snap.health
        self.latencyMs = snap.latencyMs
        self.consecutiveFailures = snap.consecutiveFailures
        self.lastError = snap.lastError
        self.binaryOutdated = snap.binaryOutdated
        self.healthCheck = snap.instance.healthCheck
    }
}

public struct InstanceInspectPayload: Sendable, Codable {
    public let snapshot: DiagnosticInstanceSnapshot
    public let capabilities: [CapabilityAvailability]
    public let telemetry: [String: CapabilityInvocationResult]
}

public struct BatchActionItem: Sendable, Codable {
    public let instanceId: String
    public let ok: Bool
    public let pid: Int32?
    public let error: String?
    public let probe: SOCKS5ProbeReport?

    public init(
        instanceId: String,
        ok: Bool,
        pid: Int32?,
        error: String?,
        probe: SOCKS5ProbeReport? = nil
    ) {
        self.instanceId = instanceId
        self.ok = ok
        self.pid = pid
        self.error = error
        self.probe = probe
    }
}

public struct RestartWithProbePayload: Sendable, Codable {
    public let state: RuntimePidState
    public let probe: SOCKS5ProbeReport
}

enum CLICommands {
    static func listInstances(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let cmdName = parsed.positionals.isEmpty ? "ls" : parsed.positionals[0]
        var pluginsById: [String: LoadedPlugin] = [:]
        if let discovered = try? ctx.registry.discoverAll() {
            for plg in discovered { pluginsById[plg.manifest.id] = plg }
        }
        let instances = try ctx.instanceStore.list()
        let snapshots = instances.map { ctx.supervisor.snapshot(instance: $0, plugin: pluginsById[$0.pluginId]) }
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: cmdName, data: snapshots.map(DiagnosticInstanceSnapshot.init))
        }
        if snapshots.isEmpty {
            return CLIExecutionResult(exitCode: 0, stdout: "No instances configured.\n")
        }
        let lines = snapshots.map { snap -> String in
            let pidStr = snap.pid.map(String.init) ?? "-"
            var latStr = ""
            if let ms = snap.latencyMs { latStr = " \(Int(ms.rounded()))ms" }
            var flags = ""
            if let sig = snap.logSignal { flags += " [\(sig.badge)]" }
            if snap.binaryOutdated { flags += " [outdated]" }
            return "\(snap.instance.id)\t\(snap.observedState.rawValue)\thealth=\(snap.health.rawValue)\(latStr)"
                + "\tpid=\(pidStr)\t\(snap.instance.socksEndpoint.displayString)\(flags)"
        }
        return CLIExecutionResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    static func inspectInstance(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try requireInstance(ctx: ctx, parsed: parsed, index: 1)
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        let snap = ctx.supervisor.snapshot(instance: inst, plugin: plugin)
        let pinnedState = try? ctx.supervisor.readPidState(instanceId: inst.id)
        let hasIdent = verifiedIdentity(ctx: ctx, instanceId: inst.id) != nil
        let caps = ctx.capabilityEngine.availableCapabilities(
            plugin: plugin,
            instance: inst,
            hasVerifiedIdentity: hasIdent,
            pinnedState: pinnedState
        )
        let raw = parsed.hasFlag("--raw")
        var telemetry: [String: CapabilityInvocationResult] = [:]
        if snap.observedState == .running {
            for op in plugin.manifest.passiveReadOperations(autoSweepOnly: true) where op.id.hasPrefix("telemetry.") {
                if let res = try? ctx.capabilityEngine.invoke(
                    plugin: plugin,
                    instance: inst,
                    operationId: op.id,
                    policy: .passiveOnly,
                    pinnedState: pinnedState,
                    includeSafeSchema: raw
                ) {
                    telemetry[op.id] = res
                }
            }
        }
        let payload = InstanceInspectPayload(
            snapshot: DiagnosticInstanceSnapshot(from: snap),
            capabilities: caps,
            telemetry: telemetry
        )
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "inspect", data: payload)
        }
        let summary = "id=\(inst.id) state=\(snap.observedState.rawValue) "
            + "socks=\(inst.socksEndpoint.displayString) capabilities=\(caps.count)\n"
        return CLIExecutionResult(exitCode: 0, stdout: summary)
    }

    static func startInstances(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        try parsed.validateSingleOrAllTarget()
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
        try parsed.validateSingleOrAllTarget()
        let timeoutSec = try parsed.parsePositiveIntFlag("--timeout", min: 1, max: 120)
        if parsed.hasFlag("--all") {
            let instances = try ctx.instanceStore.list()
            var items: [BatchActionItem] = []
            var hadError = false
            for inst in instances {
                do {
                    try stopOne(ctx: ctx, inst: inst, timeoutSec: timeoutSec)
                    items.append(BatchActionItem(instanceId: inst.id, ok: true, pid: nil, error: nil))
                } catch {
                    hadError = true
                    items.append(BatchActionItem(instanceId: inst.id, ok: false, pid: nil, error: "\(error)"))
                }
            }
            let code: Int32 = hadError ? 1 : 0
            if parsed.jsonOutput {
                let env = CLIEnvelope(ok: !hadError, command: "stop", data: items)
                return CLIExecutionResult(exitCode: code, stdout: CLIFormatter.encodeJSON(env) + "\n")
            }
            return CLIExecutionResult(exitCode: code, stdout: "Stopped \(items.filter(\.ok).count)/\(items.count).\n")
        }
        let inst = try requireInstance(ctx: ctx, parsed: parsed, index: 1)
        try stopOne(ctx: ctx, inst: inst, timeoutSec: timeoutSec)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "stop", data: ["instanceId": inst.id, "state": "stopped"])
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Stopped \(inst.id).\n")
    }

    static func restartInstance(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        try parsed.validateSingleOrAllTarget()
        let timeoutSec = try parsed.parsePositiveIntFlag("--timeout", min: 1, max: 120)
        let waitProbe = parsed.hasFlag("--wait-probe")
        if parsed.hasFlag("--all") {
            return try restartAllInstances(ctx: ctx, timeoutSec: timeoutSec, waitProbe: waitProbe, parsed: parsed)
        }
        let inst = try requireInstance(ctx: ctx, parsed: parsed, index: 1)
        let rec = try restartOne(ctx: ctx, inst: inst, timeoutSec: timeoutSec)
        if waitProbe {
            return formatSingleRestartWithProbe(ctx: ctx, inst: inst, rec: rec, parsed: parsed)
        }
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
        let plugin = try ctx.registry.loadPlugin(id: pluginId)
        let source = try parseConfigSource(mode: mode, parsed: parsed)
        guard plugin.manifest.runtime.configModes.contains(source.modeKey) else {
            throw PiplyError(
                code: .invalidArgs,
                message: "Plugin '\(pluginId)' does not support config mode '\(source.modeKey)'."
            )
        }
        let socks = try HostPort.parse(socksRaw)
        let metrics = try parsed.singleValue("--metrics").map { try HostPort.parse($0) }
        let control = try parsed.singleValue("--control").map { try LocalEndpoint.parse($0) }
        let bindPolicy = try parseBindPolicy(parsed.singleValue("--bind-policy"))
        let healthCheck = try parseHealthCheck(existing: nil, parsed: parsed)
        let inst = InstanceDefinition(
            id: id,
            name: parsed.singleValue("--name") ?? id,
            pluginId: pluginId,
            configSource: source,
            socksEndpoint: socks,
            metricsEndpoint: metrics,
            controlEndpoint: control,
            bindPolicy: bindPolicy,
            autoStart: parsed.hasFlag("--auto-start"),
            executableOverride: parsed.singleValue("--executable"),
            healthCheck: healthCheck
        )
        try ctx.instanceStore.create(inst)
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "add", data: inst)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Saved instance \(inst.id).\n")
    }

    static func setInstance(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        guard parsed.positionals.count > 1 else {
            throw PiplyError(code: .invalidArgs, message: "Missing instance ID argument.")
        }
        let id = parsed.positionals[1]
        let updated = try ctx.instanceStore.modify(id: id) { inst in
            try applySetInstanceMutations(&inst, parsed: parsed)
        }
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "set", data: updated)
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Updated instance \(updated.id).\n")
    }

    static func removeInstance(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let inst = try requireInstance(ctx: ctx, parsed: parsed, index: 1)
        guard parsed.hasFlag("--yes") else {
            throw PiplyError(code: .invalidArgs, message: "rm requires --yes confirmation.")
        }
        let plugin = try? ctx.registry.loadPlugin(id: inst.pluginId)
        let preferOp = plugin?.manifest.runtime.gracefulShutdown?.preferOperation
        _ = try ctx.supervisor.stopAndRemove(instanceId: inst.id, timeoutSec: 3) { state in
            invokeGracefulQuit(ctx: ctx, inst: inst, plugin: plugin, preferOp: preferOp, state: state)
        }
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "rm", data: ["removed": inst.id])
        }
        return CLIExecutionResult(exitCode: 0, stdout: "Removed instance \(inst.id).\n")
    }

    static func probeInstances(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        try parsed.validateSingleOrAllTarget()
        let cmdName = parsed.positionals.isEmpty ? "probe" : parsed.positionals[0]
        let targets: [InstanceDefinition] = parsed.hasFlag("--all")
            ? try ctx.instanceStore.list()
            : [try requireInstance(ctx: ctx, parsed: parsed, index: 1)]
        var connectTarget: HostPort?
        if let rawConnect = parsed.singleValue("--connect-target") { connectTarget = try HostPort.parse(rawConnect) }
        var echoTarget: HostPort?
        if let rawEcho = parsed.singleValue("--echo-target") { echoTarget = try HostPort.parse(rawEcho) }
        let httpPath = parsed.singleValue("--http-path")
        var defaultTimeoutMs = 5000
        if let cfgTimeout = try? ctx.configStore.load().probeTimeoutMs { defaultTimeoutMs = cfgTimeout }
        var overrideTimeoutMs: Int?
        if let sec = try parsed.parsePositiveIntFlag("--timeout", min: 1, max: 120) { overrideTimeoutMs = sec * 1000 }
        var reports: [String: SOCKS5ProbeReport] = [:]
        var allOK = true
        for inst in targets {
            let rep = probeSingleInstance(
                ctx: ctx,
                inst: inst,
                connectOverride: connectTarget,
                echoOverride: echoTarget,
                httpPathOverride: httpPath,
                timeoutMsOverride: overrideTimeoutMs,
                defaultTimeoutMs: defaultTimeoutMs
            )
            reports[inst.id] = rep
            if !rep.isHealthy { allOK = false }
        }
        let code: Int32 = allOK ? 0 : 1
        if parsed.jsonOutput {
            let env = CLIEnvelope(ok: allOK, command: cmdName, data: reports)
            return CLIExecutionResult(exitCode: code, stdout: CLIFormatter.encodeJSON(env) + "\n")
        }
        let summary = reports.keys.sorted().map { id -> String in
            let passed = reports[id]?.isHealthy == true ? "ok" : "failed"
            return "\(id): \(passed)"
        }.joined(separator: "\n")
        return CLIExecutionResult(exitCode: code, stdout: summary + "\n")
    }

    static func readLogs(ctx: CLIContext, parsed: ParsedCLIArgs) throws -> CLIExecutionResult {
        let nLines = try parsed.parsePositiveIntFlag("-n", min: 1, max: 2000)
        let longLines = try parsed.parsePositiveIntFlag("--lines", min: 1, max: 2000)
        let tailLines = try parsed.parsePositiveIntFlag("--tail", min: 1, max: 2000)
        let maxLines = tailLines ?? longLines ?? nLines ?? 100
        let inst = try requireInstance(ctx: ctx, parsed: parsed, index: 1)
        let plugin = try ctx.registry.loadPlugin(id: inst.pluginId)
        var redactPatterns: [String] = []
        if let declared = plugin.manifest.runtime.logRedactPatterns { redactPatterns = declared }
        var logSignals: [LogSignalRule] = []
        if let declared = plugin.manifest.health.logSignals { logSignals = declared }
        let redactor = LogRedactor(patterns: redactPatterns, signals: logSignals)
        let logURL = ctx.paths.logFileURL(for: inst.id)
        if parsed.hasFlag("-f") || parsed.hasFlag("--follow") {
            return try followLogs(
                logURL: logURL,
                initialMaxLines: maxLines,
                redactor: redactor,
                parsed: parsed,
                onStreamLine: ctx.onStreamLine
            )
        }
        let tail = try LogSinkManager.readTail(
            logURL: logURL,
            maxLines: maxLines,
            maxBytes: 262_144,
            redactor: redactor
        )
        if parsed.jsonOutput {
            return CLIFormatter.successJSON(command: "logs", data: tail)
        }
        let text = tail.lines.isEmpty ? "" : tail.lines.joined(separator: "\n") + "\n"
        return CLIExecutionResult(exitCode: 0, stdout: text)
    }
}
