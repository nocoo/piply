import Foundation

public struct ExitSwitchPlan: Sendable, Equatable {
    public let instanceId: String
    public let exitName: String
    public let currentActiveExit: String?
    public let candidateExits: [String]
    public let requiresExternalPersistenceConfirmation: Bool
    public let pinnedConfigMode: String
    public let pinnedGeneration: Int?
    public let pinnedLaunchId: String?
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
    public let pinnedLaunchId: String?

    public var totalMatchCount: Int { exactMatchCount + suffixMatchCount }
}

public extension CapabilityEngine {
    /// Centralized pre-flight for exit switching shared by CLI and UI (P1-14, R2-P1-08, R2-P1-09).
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
        guard statusRes.outcome == .ok,
              !statusRes.drifts.contains(where: { $0.kind == .invalidPayload }),
              let candidates = statusRes.projected["exits"]?.stringArray(at: []),
              !candidates.isEmpty else {
            throw PiplyError(
                code: .runtimeError,
                message: "Unable to read candidate exits from telemetry.status before switching."
            )
        }
        guard candidates.contains(trimmed) else {
            throw PiplyError(
                code: .invalidArgs,
                message: "Exit '\(trimmed)' is not in current candidate list (\(candidates.joined(separator: ", ")))."
            )
        }
        let currentActive = statusRes.projected["activeExit"]?.string(at: [])
        let effectiveMode = pinnedState?.pinnedConfigMode ?? instance.configSource.modeKey
        let needsExternalConfirm = op.mayPersistExternalConfig == true && effectiveMode == "externalConfig"
        return ExitSwitchPlan(
            instanceId: instance.id,
            exitName: trimmed,
            currentActiveExit: currentActive,
            candidateExits: candidates,
            requiresExternalPersistenceConfirmation: needsExternalConfirm,
            pinnedConfigMode: effectiveMode,
            pinnedGeneration: pinnedState?.generation,
            pinnedLaunchId: pinnedState?.launchId
        )
    }

    /// Executes a planned exit switch bound to exact launch identity & verifies reconciled activeExit (R2-P1-08/09).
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
        try verifyPinnedLaunchBinding(
            plannedGeneration: plan.pinnedGeneration,
            plannedLaunchId: plan.pinnedLaunchId,
            currentPinned: pinnedState
        )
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
            contentType: raw.contentType,
            latencyMs: raw.latencyMs,
            projected: raw.projected,
            drifts: drifts,
            schemaSummary: raw.schemaSummary,
            reconciled: raw.reconciled
        )
    }

    /// Requires a valid, successful flows.list read to compute exact + suffix match preview (R2-P1-09).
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
        let listRes = try invoke(
            plugin: plugin,
            instance: instance,
            operationId: "flows.list",
            policy: .passiveOnly,
            pinnedState: pinnedState
        )
        if listRes.outcome == .unsupported {
            throw PiplyError(
                code: .capabilityUnsupported,
                message: "Flow listing is disabled on this endpoint; cannot preview group cut."
            )
        }
        guard listRes.outcome == .ok,
              !listRes.drifts.contains(where: { $0.kind == .invalidPayload }),
              case let .array(items) = listRes.projected["flows"] else {
            throw PiplyError(
                code: .runtimeError,
                message: "Unable to read active flows before group cut (outcome: \(listRes.outcome.rawValue))."
            )
        }
        let matched = matchFlowPreviewRows(items: items, pattern: trimmed)
        var scope = "Closes all active flows matching exact host name or dot-prefixed subdomain suffix (.\(trimmed))."
        if let explicitScope = op.matchScopeDescription { scope = explicitScope }
        return FlowCutPlan(
            instanceId: instance.id,
            pattern: trimmed,
            exactMatchCount: matched.exactCount,
            suffixMatchCount: matched.suffixCount,
            matchedRows: matched.rows,
            scopeDescription: scope,
            pinnedGeneration: pinnedState?.generation,
            pinnedLaunchId: pinnedState?.launchId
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
        try verifyPinnedLaunchBinding(
            plannedGeneration: plan.pinnedGeneration,
            plannedLaunchId: plan.pinnedLaunchId,
            currentPinned: pinnedState
        )
        let raw = try invoke(
            plugin: plugin,
            instance: instance,
            operationId: "flows.cutByName",
            inputs: ["name": plan.pattern],
            policy: .explicitMutation,
            expectedIdentity: expectedIdentity,
            pinnedState: pinnedState
        )
        var drifts = raw.drifts
        if raw.outcome == .applied && raw.projected["closed"]?.int(at: []) == nil {
            drifts.append(ContractDrift(
                operationId: raw.operationId,
                fieldKey: "closed",
                kind: .missingRequired,
                detail: "Flow cut returned applied without a verified closed count."
            ))
        }
        return CapabilityInvocationResult(
            operationId: raw.operationId,
            effectClass: raw.effectClass,
            outcome: raw.outcome,
            statusCode: raw.statusCode,
            contentType: raw.contentType,
            latencyMs: raw.latencyMs,
            projected: raw.projected,
            drifts: drifts,
            schemaSummary: raw.schemaSummary,
            reconciled: raw.reconciled
        )
    }
}

private extension CapabilityEngine {
    func verifyPinnedLaunchBinding(
        plannedGeneration: Int?,
        plannedLaunchId: String?,
        currentPinned: RuntimePidState?
    ) throws {
        if let plannedGen = plannedGeneration {
            guard let currentPinned else {
                throw PiplyError(
                    code: .requestConflict,
                    message: "Running generation \(plannedGen) is no longer active; restart or re-plan."
                )
            }
            guard currentPinned.generation == plannedGen else {
                throw PiplyError(
                    code: .requestConflict,
                    message: "Instance generation changed from \(plannedGen) to \(currentPinned.generation)."
                )
            }
        }
        if let plannedId = plannedLaunchId {
            guard currentPinned?.launchId == plannedId else {
                throw PiplyError(
                    code: .requestConflict,
                    message: "Running launch identity changed before execution; re-plan required."
                )
            }
        }
    }

    struct MatchedFlowsPreview {
        let exactCount: Int
        let suffixCount: Int
        let rows: [FlowCutPreviewRow]
    }

    func matchFlowPreviewRows(items: [JSONValue], pattern: String) -> MatchedFlowsPreview {
        let lowerPat = pattern.lowercased()
        let suffix = "." + lowerPat
        var exactCount = 0
        var suffixCount = 0
        var rows: [FlowCutPreviewRow] = []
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
        return MatchedFlowsPreview(exactCount: exactCount, suffixCount: suffixCount, rows: rows)
    }
}
