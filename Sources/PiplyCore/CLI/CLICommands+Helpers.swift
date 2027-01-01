import Foundation

extension CLICommands {
    /// Emits up to `initialMaxLines` bounded tail lines on entry (preserving incomplete trailing bytes
    /// in `carryover`), then streams complete appended lines while handling rotation/truncation (P2-15/R3-P2-03).
    static func followLogs(
        logURL: URL,
        initialMaxLines: Int = 100,
        redactor: LogRedactor,
        parsed: ParsedCLIArgs,
        onStreamLine: (@Sendable (String) -> Void)? = nil
    ) throws -> CLIExecutionResult {
        let maxEvents = (try parsed.parsePositiveIntFlag("--max-events", min: 1, max: 1000)) ?? 50
        let timeoutSec = (try parsed.parsePositiveIntFlag("--timeout", min: 1, max: 60)) ?? 3
        let deadline = Date().addingTimeInterval(Double(timeoutSec))
        var offset: UInt64 = 0
        var lastInode: UInt64?
        var carryover = Data()

        let initialLines = seedInitialFollowTail(
            logURL: logURL,
            maxLines: min(initialMaxLines, maxEvents),
            offset: &offset,
            lastInode: &lastInode,
            carryover: &carryover
        )
        var emitState = FollowEmitState(
            redactor: redactor,
            json: parsed.jsonOutput,
            maxEvents: maxEvents,
            onStreamLine: onStreamLine
        )
        emitState.emit(initialLines, offset: offset, inode: lastInode ?? 0)

        while emitState.emittedCount < maxEvents && Date() < deadline {
            let chunk = readIncrementalChunk(
                logURL: logURL,
                offset: &offset,
                lastInode: &lastInode,
                carryover: &carryover
            )
            if !chunk.isEmpty {
                carryover.append(chunk)
                let lines = extractCompleteLines(from: &carryover)
                emitState.emit(lines, offset: offset, inode: lastInode ?? 0)
            }
            if emitState.emittedCount >= maxEvents { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let out = emitState.emitted.isEmpty ? "" : emitState.emitted.joined(separator: "\n") + "\n"
        return CLIExecutionResult(exitCode: 0, stdout: out)
    }

    private struct FollowEmitState {
        let redactor: LogRedactor
        let json: Bool
        let maxEvents: Int
        let onStreamLine: (@Sendable (String) -> Void)?
        var emitted: [String] = []
        var emittedCount = 0

        mutating func emit(_ lines: [String], offset: UInt64, inode: UInt64) {
            for rawLine in lines where emittedCount < maxEvents {
                let clean = redactor.redactAndSanitize(rawLine)
                let formatted = formatFollowLine(clean, offset: offset, inode: inode, json: json)
                if let onStreamLine {
                    onStreamLine(formatted)
                } else {
                    emitted.append(formatted)
                }
                emittedCount += 1
            }
        }
    }

    private static func seedInitialFollowTail(
        logURL: URL,
        maxLines: Int,
        offset: inout UInt64,
        lastInode: inout UInt64?,
        carryover: inout Data
    ) -> [String] {
        guard FileManager.default.fileExists(atPath: logURL.path) else { return [] }
        let inode = LogSinkManager.currentInode(at: logURL)
        guard let handle = try? FileHandle(forReadingFrom: logURL) else { return [] }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        if inode != 0 { lastInode = inode }
        offset = fileSize
        guard fileSize > 0 else { return [] }
        let windowBytes: UInt64 = 262_144
        let startOffset = fileSize > windowBytes ? fileSize - windowBytes : 0
        try? handle.seek(toOffset: startOffset)
        var data = (try? handle.read(upToCount: Int(fileSize - startOffset))) ?? Data()
        if startOffset > 0, let firstNL = data.firstIndex(of: 0x0A) {
            data.removeSubrange(data.startIndex...firstNL)
        }
        let lines = extractCompleteLines(from: &data)
        carryover = data
        return maxLines > 0 ? Array(lines.suffix(maxLines)) : []
    }

    private static func readIncrementalChunk(
        logURL: URL,
        offset: inout UInt64,
        lastInode: inout UInt64?,
        carryover: inout Data
    ) -> Data {
        guard FileManager.default.fileExists(atPath: logURL.path) else { return Data() }
        let inode = LogSinkManager.currentInode(at: logURL)
        guard let handle = try? FileHandle(forReadingFrom: logURL) else { return Data() }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        let rotated = lastInode != nil && inode != 0 && lastInode != inode
        if rotated || offset > fileSize {
            offset = 0
            carryover.removeAll(keepingCapacity: true)
        }
        if inode != 0 { lastInode = inode }
        guard fileSize > offset else { return Data() }
        let toRead = Int(min(65_536, fileSize - offset))
        try? handle.seek(toOffset: offset)
        let data = (try? handle.read(upToCount: toRead)) ?? Data()
        offset += UInt64(data.count)
        return data
    }

    private static func extractCompleteLines(from carryover: inout Data) -> [String] {
        var lines: [String] = []
        while let nlIdx = carryover.firstIndex(of: 0x0A) {
            var slice = Data(carryover[carryover.startIndex..<nlIdx])
            carryover.removeSubrange(carryover.startIndex...nlIdx)
            if slice.last == 0x0D { slice.removeLast() }
            let text = String(bytes: slice, encoding: .utf8)
                ?? String(bytes: slice.map { $0 < 0x80 ? $0 : 0x3F }, encoding: .utf8)
                ?? ""
            lines.append(text)
        }
        if carryover.count > 262_144 {
            carryover = Data(carryover.suffix(65_536))
        }
        return lines
    }

    private static func formatFollowLine(
        _ line: String,
        offset: UInt64,
        inode: UInt64,
        json: Bool
    ) -> String {
        guard json else { return line }
        let ev: [String: JSONValue] = [
            "line": .string(line),
            "offset": .uint(offset),
            "inode": .uint(inode)
        ]
        return CLIFormatter.encodeJSON(CLIEnvelope(ok: true, command: "logs", data: ev))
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
            invokeGracefulQuit(ctx: ctx, inst: inst, plugin: plugin, preferOp: preferOp, state: state)
        }
    }

    static func restartOne(ctx: CLIContext, inst: InstanceDefinition, timeoutSec: Int?) throws -> RuntimePidState {
        let plugin = try? ctx.registry.loadPlugin(id: inst.pluginId)
        let preferOp = plugin?.manifest.runtime.gracefulShutdown?.preferOperation
        let effectiveTimeout = timeoutSec ?? plugin?.manifest.runtime.gracefulShutdown?.timeoutSec ?? 3
        return try ctx.supervisor.restart(instanceId: inst.id, timeoutSec: effectiveTimeout) { state in
            invokeGracefulQuit(ctx: ctx, inst: inst, plugin: plugin, preferOp: preferOp, state: state)
        }
    }

    static func invokeGracefulQuit(
        ctx: CLIContext,
        inst: InstanceDefinition,
        plugin: LoadedPlugin?,
        preferOp: String?,
        state: RuntimePidState
    ) -> Bool {
        guard let plugin, let opId = preferOp, let ident = state.identity else { return false }
        let res = try? ctx.capabilityEngine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: opId,
            policy: .explicitMutation,
            expectedIdentity: ident,
            pinnedState: state,
            mutationContext: .gracefulQuitWhileStopping
        )
        return res?.outcome == .applied
    }

    static func parseConfigSource(mode: String, parsed: ParsedCLIArgs) throws -> ConfigSource {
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

    static func parseKeyValues(_ items: [String]) throws -> [String: String] {
        var out: [String: String] = [:]
        for item in items {
            guard let eq = item.firstIndex(of: "=") else {
                throw PiplyError(code: .invalidArgs, message: "Expected key=value pair, got '\(item)'.")
            }
            out[String(item[..<eq])] = String(item[item.index(after: eq)...])
        }
        return out
    }

    static func parseBindPolicy(_ raw: String?) throws -> BindPolicy {
        guard let raw else { return .loopbackOnly }
        guard let policy = BindPolicy(rawValue: raw) else {
            throw PiplyError(code: .invalidArgs, message: "Invalid --bind-policy '\(raw)'.")
        }
        return policy
    }

    static func hasAnyHealthCheckFlag(_ parsed: ParsedCLIArgs) -> Bool {
        parsed.singleValue("--health-target") != nil
            || parsed.singleValue("--health-http-path") != nil
            || parsed.singleValue("--health-interval") != nil
            || parsed.singleValue("--health-timeout") != nil
            || parsed.singleValue("--health-failures") != nil
    }

    static func parseHealthCheck(
        existing: HealthCheckConfig?,
        parsed: ParsedCLIArgs
    ) throws -> HealthCheckConfig? {
        guard hasAnyHealthCheckFlag(parsed) else { return existing }
        let target: HostPort
        if let rawTarget = parsed.singleValue("--health-target") {
            target = try HostPort.parse(rawTarget)
        } else if let prev = existing?.target {
            target = prev
        } else {
            throw PiplyError(
                code: .invalidArgs,
                message: "Health check configuration requires --health-target <host:port>."
            )
        }
        var httpPath = existing?.httpPath
        if let rawPath = parsed.singleValue("--health-http-path") { httpPath = rawPath }
        var interval = existing?.intervalSec ?? 60
        if let parsedInterval = try parsed.parsePositiveIntFlag("--health-interval", min: 5, max: 3600) {
            interval = parsedInterval
        }
        var timeout = existing?.timeoutMs ?? 5000
        if let parsedTimeout = try parsed.parsePositiveIntFlag("--health-timeout", min: 500, max: 60_000) {
            timeout = parsedTimeout
        }
        var failures = existing?.failureThreshold ?? 3
        if let parsedFailures = try parsed.parsePositiveIntFlag("--health-failures", min: 1, max: 20) {
            failures = parsedFailures
        }
        let cfg = HealthCheckConfig(
            enabled: true,
            target: target,
            httpPath: httpPath,
            intervalSec: interval,
            timeoutMs: timeout,
            failureThreshold: failures
        )
        try cfg.validate()
        return cfg
    }

    static func applySetInstanceMutations(_ inst: inout InstanceDefinition, parsed: ParsedCLIArgs) throws {
        if let name = parsed.singleValue("--name") { inst.name = name }
        if let socksRaw = parsed.singleValue("--socks") { inst.socksEndpoint = try HostPort.parse(socksRaw) }
        if let mRaw = parsed.singleValue("--metrics") { inst.metricsEndpoint = try HostPort.parse(mRaw) }
        if let cRaw = parsed.singleValue("--control") { inst.controlEndpoint = try LocalEndpoint.parse(cRaw) }
        if let pol = parsed.singleValue("--bind-policy") { inst.bindPolicy = try parseBindPolicy(pol) }
        if let exe = parsed.singleValue("--executable") { inst.executableOverride = exe }
        if parsed.hasFlag("--auto-start") { inst.autoStart = true }
        if parsed.hasFlag("--disable-health-check") {
            inst.healthCheck = nil
        } else if hasAnyHealthCheckFlag(parsed) {
            inst.healthCheck = try parseHealthCheck(existing: inst.healthCheck, parsed: parsed)
        }
    }

    static func formatSingleRestartWithProbe(
        ctx: CLIContext,
        inst: InstanceDefinition,
        rec: RuntimePidState,
        parsed: ParsedCLIArgs
    ) -> CLIExecutionResult {
        let report = probeSingleInstance(ctx: ctx, inst: inst, pidOverride: rec.pid)
        let code: Int32 = report.isHealthy ? 0 : 1
        if parsed.jsonOutput {
            let payload = RestartWithProbePayload(state: rec, probe: report)
            let env = CLIEnvelope(ok: report.isHealthy, command: "restart", data: payload)
            return CLIExecutionResult(exitCode: code, stdout: CLIFormatter.encodeJSON(env) + "\n")
        }
        let probeStatus = report.isHealthy ? "ok" : "failed"
        return CLIExecutionResult(
            exitCode: code,
            stdout: "Restarted \(inst.id) (pid=\(rec.pid ?? 0)) probe=\(probeStatus).\n"
        )
    }

    static func restartAllInstances(
        ctx: CLIContext,
        timeoutSec: Int?,
        waitProbe: Bool,
        parsed: ParsedCLIArgs
    ) throws -> CLIExecutionResult {
        let instances = try ctx.instanceStore.list()
        var items: [BatchActionItem] = []
        var hadError = false
        for inst in instances {
            do {
                let rec = try restartOne(ctx: ctx, inst: inst, timeoutSec: timeoutSec)
                if waitProbe {
                    let rep = probeSingleInstance(ctx: ctx, inst: inst, pidOverride: rec.pid)
                    let itemOK = rep.isHealthy
                    if !itemOK { hadError = true }
                    items.append(BatchActionItem(
                        instanceId: inst.id,
                        ok: itemOK,
                        pid: rec.pid,
                        error: itemOK ? nil : rep.failureSummary,
                        probe: rep
                    ))
                } else {
                    items.append(BatchActionItem(instanceId: inst.id, ok: true, pid: rec.pid, error: nil))
                }
            } catch {
                hadError = true
                items.append(BatchActionItem(instanceId: inst.id, ok: false, pid: nil, error: "\(error)"))
            }
        }
        let code: Int32 = hadError ? 1 : 0
        if parsed.jsonOutput {
            let env = CLIEnvelope(ok: !hadError, command: "restart", data: items)
            return CLIExecutionResult(exitCode: code, stdout: CLIFormatter.encodeJSON(env) + "\n")
        }
        return CLIExecutionResult(exitCode: code, stdout: "Restarted \(items.filter(\.ok).count)/\(items.count).\n")
    }

    static func probeSingleInstance(
        ctx: CLIContext,
        inst: InstanceDefinition,
        pidOverride: Int32? = nil,
        connectOverride: HostPort? = nil,
        echoOverride: HostPort? = nil,
        httpPathOverride: String? = nil,
        timeoutMsOverride: Int? = nil,
        defaultTimeoutMs: Int = 5000
    ) -> SOCKS5ProbeReport {
        let snap = ctx.supervisor.snapshot(instance: inst)
        let pid = pidOverride ?? snap.pid
        let hc = inst.healthCheck
        let useConfiguredHC = connectOverride == nil && echoOverride == nil && hc?.enabled == true
        let connectTarget = connectOverride ?? (useConfiguredHC ? hc?.target : nil)
        let httpPath = httpPathOverride ?? (useConfiguredHC ? hc?.httpPath : nil)
        var effectiveTimeout = defaultTimeoutMs
        if useConfiguredHC, let configuredMs = hc?.timeoutMs { effectiveTimeout = configuredMs }
        if let overrideMs = timeoutMsOverride { effectiveTimeout = overrideMs }
        let verifier = SOCKS5Verifier(ownershipChecker: ctx.inspector)
        let opts = SOCKS5ProbeOptions(
            timeoutMs: effectiveTimeout,
            connectTarget: connectTarget,
            echoTarget: echoOverride,
            httpPath: httpPath
        )
        let report = verifier.probe(endpoint: inst.socksEndpoint, expectedPid: pid, options: opts)
        if snap.observedState == .running || pidOverride != nil {
            ctx.supervisor.recordProbeReport(report, for: inst.id)
        }
        return report
    }

    static func applyConfigKey(cfg: inout PiplyConfig, key: String, value: String) throws {
        switch key {
        case "quitPolicy":
            guard let pol = QuitPolicy(rawValue: value) else {
                throw PiplyError(code: .invalidArgs, message: "Invalid value '\(value)' for \(key).")
            }
            cfg.quitPolicy = pol
        case "launchAtLogin":
            cfg.launchAtLogin = try parseBoolValue(value)
        case "portPool.startPort": cfg.portPool.startPort = try parseIntValue(value)
        case "portPool.endPort": cfg.portPool.endPort = try parseIntValue(value)
        case "logBufferLines": cfg.logBufferLines = try parseIntValue(value)
        case "logBufferMaxBytes": cfg.logBufferMaxBytes = try parseIntValue(value)
        case "probeTimeoutMs": cfg.probeTimeoutMs = try parseIntValue(value)
        default:
            throw PiplyError(code: .invalidArgs, message: "Unknown config key '\(key)'.")
        }
    }

    private static func parseBoolValue(_ value: String) throws -> Bool {
        if value == "true" { return true }
        if value == "false" { return false }
        throw PiplyError(code: .invalidArgs, message: "Expected true or false, got '\(value)'.")
    }

    private static func parseIntValue(_ value: String) throws -> Int {
        guard let num = Int(value) else {
            throw PiplyError(code: .invalidArgs, message: "Expected integer, got '\(value)'.")
        }
        return num
    }
}
