import Foundation

public struct ExitSwitchPlan: Sendable, Equatable {
    public let instanceId: String
    public let exitName: String
    public let currentActiveExit: String?
    public let candidateExits: [String]
    public let requiresExternalPersistenceConfirmation: Bool
    public let pinnedGeneration: Int?
}

public struct FlowCutPreviewRow: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let matchKind: String
}

public struct FlowCutPlan: Sendable, Codable, Equatable {
    public let instanceId: String
    public let pattern: String
    public let exactMatchCount: Int
    public let suffixMatchCount: Int
    public let matchedRows: [FlowCutPreviewRow]
    public let scopeDescription: String
    public let pinnedGeneration: Int?

    public var totalMatchCount: Int { exactMatchCount + suffixMatchCount }
}

public extension CapabilityEngine {
    /// Centralized pre-flight for exit switching shared by CLI and UI (P1-14).
    func planExitSwitch(
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        exitName: String,
        pinnedState: RuntimePidState? = nil
    ) throws -> ExitSwitchPlan {
        let trimmed = exitName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PiplyError(code: .invalidArgs, message: "Exit name must not be empty.")
        }
        guard let op = plugin.manifest.operation(id: "exits.select"), op.supported else {
            throw PiplyError(
                code: .capabilityUnsupported,
                message: "Plugin '\(plugin.manifest.id)' does not support exit switching."
            )
        }
        let statusRes = try invoke(
            plugin: plugin,
            instance: instance,
            operationId: "telemetry.status",
            policy: .passiveOnly,
            pinnedState: pinnedState
        )
        var candidates: [String] = []
        if let listed = statusRes.projected["exits"]?.stringArray(at: []) {
            candidates = listed
        }
        if !candidates.isEmpty && !candidates.contains(trimmed) {
            throw PiplyError(
                code: .invalidArgs,
                message: "Exit '\(trimmed)' is not in current candidate list (\(candidates.joined(separator: ", ")))."
            )
        }
        let currentActive = statusRes.projected["activeExit"]?.string(at: [])
        let needsExternalConfirm: Bool
        if op.mayPersistExternalConfig == true, case .externalConfig = instance.configSource {
            needsExternalConfirm = true
        } else {
            needsExternalConfirm = false
        }
        return ExitSwitchPlan(
            instanceId: instance.id,
            exitName: trimmed,
            currentActiveExit: currentActive,
            candidateExits: candidates,
            requiresExternalPersistenceConfirmation: needsExternalConfirm,
            pinnedGeneration: pinnedState?.generation
        )
    }

    /// Executes a planned exit switch and verifies reconciled activeExit when outcome == .applied (P1-15).
    func executeExitSwitch(
        plan: ExitSwitchPlan,
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        confirmedExternalWrite: Bool,
        expectedIdentity: ProcessIdentity?,
        pinnedState: RuntimePidState? = nil
    ) throws -> CapabilityInvocationResult {
        if plan.requiresExternalPersistenceConfirmation && !confirmedExternalWrite {
            let msg = "Switching exits on an externalConfig instance may persist to disk; confirmation required."
            throw PiplyError(code: .invalidArgs, message: msg)
        }
        if let plannedGen = plan.pinnedGeneration, let curGen = pinnedState?.generation, plannedGen != curGen {
            throw PiplyError(
                code: .requestConflict,
                message: "Instance generation changed from \(plannedGen) to \(curGen) before switch."
            )
        }
        let raw = try invoke(
            plugin: plugin,
            instance: instance,
            operationId: "exits.select",
            inputs: ["exitName": plan.exitName],
            policy: .explicitMutation,
            expectedIdentity: expectedIdentity,
            pinnedState: pinnedState
        )
        var drifts = raw.drifts
        if raw.outcome == .applied {
            let observed = raw.reconciled?["activeExit"]?.string(at: [])
            if observed != plan.exitName {
                var obsLabel = "unavailable"
                if let obs = observed { obsLabel = obs }
                drifts.append(ContractDrift(
                    operationId: raw.operationId,
                    fieldKey: "activeExit",
                    kind: .reconcileMismatch,
                    detail: "Expected active exit '\(plan.exitName)' after switch, observed '\(obsLabel)'."
                ))
            }
        }
        return CapabilityInvocationResult(
            operationId: raw.operationId,
            effectClass: raw.effectClass,
            outcome: raw.outcome,
            statusCode: raw.statusCode,
            latencyMs: raw.latencyMs,
            projected: raw.projected,
            drifts: drifts,
            schemaSummary: raw.schemaSummary,
            reconciled: raw.reconciled
        )
    }

    /// Computes exact + dot-prefixed suffix match counts and approved rows before a group cut (P1-14).
    func planFlowCut(
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        pattern: String,
        pinnedState: RuntimePidState? = nil
    ) throws -> FlowCutPlan {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PiplyError(code: .invalidArgs, message: "Flow cut pattern must not be empty.")
        }
        guard let op = plugin.manifest.operation(id: "flows.cutByName"), op.supported else {
            throw PiplyError(
                code: .capabilityUnsupported,
                message: "Plugin '\(plugin.manifest.id)' does not support cutting flows by name."
            )
        }
        let lowerPat = trimmed.lowercased()
        let suffix = "." + lowerPat
        var exactCount = 0
        var suffixCount = 0
        var rows: [FlowCutPreviewRow] = []

        if let listRes = try? invoke(
            plugin: plugin,
            instance: instance,
            operationId: "flows.list",
            policy: .passiveOnly,
            pinnedState: pinnedState
        ), listRes.outcome == .ok, case let .array(items) = listRes.projected["flows"] {
            for item in items {
                guard case let .object(dict) = item else { continue }
                var host = ""
                if let nameVal = dict["name"]?.string(at: []) { host = nameVal }
                let lowerHost = host.lowercased()
                var rowId = "-"
                if let idVal = dict["id"]?.string(at: []) { rowId = idVal }
                if lowerHost == lowerPat {
                    exactCount += 1
                    rows.append(FlowCutPreviewRow(id: rowId, name: host, matchKind: "exact"))
                } else if lowerHost.hasSuffix(suffix) {
                    suffixCount += 1
                    rows.append(FlowCutPreviewRow(id: rowId, name: host, matchKind: "suffix"))
                }
            }
        }
        var scope = "Closes all active flows matching exact host name or dot-prefixed subdomain suffix (.\(trimmed))."
        if let explicitScope = op.matchScopeDescription { scope = explicitScope }
        return FlowCutPlan(
            instanceId: instance.id,
            pattern: trimmed,
            exactMatchCount: exactCount,
            suffixMatchCount: suffixCount,
            matchedRows: rows,
            scopeDescription: scope,
            pinnedGeneration: pinnedState?.generation
        )
    }

    func executeFlowCut(
        plan: FlowCutPlan,
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        confirmedGroupCut: Bool,
        expectedIdentity: ProcessIdentity?,
        pinnedState: RuntimePidState? = nil
    ) throws -> CapabilityInvocationResult {
        guard confirmedGroupCut else {
            let counts = "\(plan.exactMatchCount) exact, \(plan.suffixMatchCount) suffix"
            throw PiplyError(
                code: .invalidArgs,
                message: "Group flow cut for '\(plan.pattern)' (\(counts)) requires confirmation."
            )
        }
        if let plannedGen = plan.pinnedGeneration, let curGen = pinnedState?.generation, plannedGen != curGen {
            throw PiplyError(
                code: .requestConflict,
                message: "Instance generation changed from \(plannedGen) to \(curGen) before flow cut."
            )
        }
        return try invoke(
            plugin: plugin,
            instance: instance,
            operationId: "flows.cutByName",
            inputs: ["name": plan.pattern],
            policy: .explicitMutation,
            expectedIdentity: expectedIdentity,
            pinnedState: pinnedState
        )
    }
}
