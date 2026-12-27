import Foundation

extension CLICommands {
    static func followLogs(
        logURL: URL,
        maxLines: Int,
        redactor: LogRedactor,
        parsed: ParsedCLIArgs
    ) throws -> CLIExecutionResult {
        var maxEvents = 50
        if let configured = try parsed.parsePositiveIntFlag("--max-events", min: 1, max: 1000) {
            maxEvents = configured
        }
        var timeoutSec = 3
        if let configured = try parsed.parsePositiveIntFlag("--timeout", min: 1, max: 60) {
            timeoutSec = configured
        }
        let deadline = Date().addingTimeInterval(Double(timeoutSec))
        var emitted: [String] = []
        var offset: UInt64 = 0
        var lastInode: UInt64?

        while emitted.count < maxEvents && Date() < deadline {
            let snap = try LogSinkManager.readTail(
                logURL: logURL,
                maxLines: maxLines,
                maxBytes: 65_536,
                redactor: redactor,
                minOffset: offset,
                expectedInode: lastInode
            )
            if snap.fileInode != 0 { lastInode = snap.fileInode }
            if snap.nextOffset != offset || !snap.lines.isEmpty {
                offset = snap.nextOffset
                for line in snap.lines where emitted.count < maxEvents {
                    if parsed.jsonOutput {
                        let ev: [String: JSONValue] = [
                            "line": .string(line),
                            "offset": .uint(offset),
                            "inode": .uint(snap.fileInode)
                        ]
                        emitted.append(CLIFormatter.encodeJSON(CLIEnvelope(ok: true, command: "logs", data: ev)))
                    } else {
                        emitted.append(line)
                    }
                }
            }
            if emitted.count >= maxEvents { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let out = emitted.isEmpty ? "" : emitted.joined(separator: "\n") + "\n"
        return CLIExecutionResult(exitCode: 0, stdout: out)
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
            pinnedState: state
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
}
