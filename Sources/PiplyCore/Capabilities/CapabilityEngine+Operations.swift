import Foundation

public struct ExitSwitchPlan: Sendable, Equatable {
    public let instanceId: String
    public let exitName: String
    public let currentActiveExit: String?
    public let candidateExits: [String]
    public let requiresExternalPersistenceConfirmation: Bool
    public let pinnedConfigMode: String
    public let pinnedGeneration: Int
    public let pinnedLaunchId: String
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
    public let pinnedGeneration: Int
    public let pinnedLaunchId: String

    public var totalMatchCount: Int { exactMatchCount + suffixMatchCount }
}

public struct MutationExecutionContext: Sendable {
    public let expectedIdentity: ProcessIdentity?
    public let pinnedState: RuntimePidState?
    public let instanceLockURL: URL?
    public let reloadPinnedState: (@Sendable () throws -> RuntimePidState?)?

    public init(
        expectedIdentity: ProcessIdentity?,
        pinnedState: RuntimePidState?,
        instanceLockURL: URL? = nil,
        reloadPinnedState: (@Sendable () throws -> RuntimePidState?)? = nil
    ) {
        self.expectedIdentity = expectedIdentity
        self.pinnedState = pinnedState
        self.instanceLockURL = instanceLockURL
        self.reloadPinnedState = reloadPinnedState
    }
}

public extension CapabilityEngine {
    /// Centralized pre-flight for exit switching requiring complete running launch metadata (R3-P1-06).
    func planExitSwitch(
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        exitName: String,
        pinnedState: RuntimePidState?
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
        let verified = try requireCompleteRunningLaunch(
            plugin: plugin,
            instanceId: instance.id,
            pinnedState: pinnedState
        )
        let statusRes = try invoke(
            plugin: plugin,
            instance: instance,
            operationId: "telemetry.status",
            policy: .passiveOnly,
            pinnedState: verified.state
        )
        guard statusRes.outcome == .ok,
              statusRes.drifts.isEmpty,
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
        let needsExternalConfirm = op.mayPersistExternalConfig == true && verified.configMode == "externalConfig"
        return ExitSwitchPlan(
            instanceId: instance.id,
            exitName: trimmed,
            currentActiveExit: currentActive,
            candidateExits: candidates,
            requiresExternalPersistenceConfirmation: needsExternalConfirm,
            pinnedConfigMode: verified.configMode,
            pinnedGeneration: verified.state.generation,
            pinnedLaunchId: verified.launchId
        )
    }

    /// Executes a planned exit switch serialized under instance lock and bound to exact running launch (R3-P1-06).
    func executeExitSwitch(
        plan: ExitSwitchPlan,
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        confirmedExternalWrite: Bool,
        context: MutationExecutionContext
    ) throws -> CapabilityInvocationResult {
        if plan.requiresExternalPersistenceConfirmation && !confirmedExternalWrite {
            let msg = "Switching exits on an externalConfig instance may persist to disk; confirmation required."
            throw PiplyError(code: .invalidArgs, message: msg)
        }
        let runWrite: () throws -> CapabilityInvocationResult = {
            try OwnerWriteLease.run(self.writeLease) {
                let livePinned = try self.resolveFreshPinnedState(context: context)
                try self.verifyPinnedLaunchBinding(
                    instanceId: plan.instanceId,
                    plannedGeneration: plan.pinnedGeneration,
                    plannedLaunchId: plan.pinnedLaunchId,
                    plannedConfigMode: plan.pinnedConfigMode,
                    currentPinned: livePinned
                )
                return try self.invoke(
                    plugin: plugin,
                    instance: instance,
                    operationId: "exits.select",
                    inputs: ["exitName": plan.exitName],
                    policy: .explicitMutation,
                    expectedIdentity: context.expectedIdentity,
                    pinnedState: livePinned
                ) {
                    try self.writeLease?.requireActive()
                    let checkPinned = try self.resolveFreshPinnedState(context: context)
                    try self.verifyPinnedLaunchBinding(
                        instanceId: plan.instanceId,
                        plannedGeneration: plan.pinnedGeneration,
                        plannedLaunchId: plan.pinnedLaunchId,
                        plannedConfigMode: plan.pinnedConfigMode,
                        currentPinned: checkPinned
                    )
                }
            }
        }
        let raw = try context.instanceLockURL.map { try FileLock.withLock(at: $0, body: runWrite) } ?? runWrite()
        return reconcileSwitchResult(raw: raw, expectedExit: plan.exitName)
    }

    /// Requires a complete, drift-free flows.list read with usable host names on every row (R3-P1-06/07).
    func planFlowCut(
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        pattern: String,
        pinnedState: RuntimePidState?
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
        let verified = try requireCompleteRunningLaunch(
            plugin: plugin,
            instanceId: instance.id,
            pinnedState: pinnedState
        )
        let listRes = try invoke(
            plugin: plugin,
            instance: instance,
            operationId: "flows.list",
            policy: .passiveOnly,
            pinnedState: verified.state
        )
        if listRes.outcome == .unsupported {
            throw PiplyError(
                code: .capabilityUnsupported,
                message: "Flow listing is disabled on this endpoint; cannot preview group cut."
            )
        }
        guard listRes.outcome == .ok,
              listRes.drifts.isEmpty,
              case let .array(items) = listRes.projected["flows"] else {
            throw PiplyError(
                code: .runtimeError,
                message: "Flow list was incomplete or had schema drifts; cannot compute reliable group cut preview."
            )
        }
        let matched = try matchFlowPreviewRowsStrict(items: items, pattern: trimmed)
        var scope = "Closes all active flows matching exact host name or dot-prefixed subdomain suffix (.\(trimmed))."
        if let explicitScope = op.matchScopeDescription { scope = explicitScope }
        return FlowCutPlan(
            instanceId: instance.id,
            pattern: trimmed,
            exactMatchCount: matched.exactCount,
            suffixMatchCount: matched.suffixCount,
            matchedRows: matched.rows,
            scopeDescription: scope,
            pinnedGeneration: verified.state.generation,
            pinnedLaunchId: verified.launchId
        )
    }

    func executeFlowCut(
        plan: FlowCutPlan,
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        confirmedGroupCut: Bool,
        context: MutationExecutionContext
    ) throws -> CapabilityInvocationResult {
        guard confirmedGroupCut else {
            let counts = "\(plan.exactMatchCount) exact, \(plan.suffixMatchCount) suffix"
            throw PiplyError(
                code: .invalidArgs,
                message: "Group flow cut for '\(plan.pattern)' (\(counts)) requires confirmation."
            )
        }
        let runWrite: () throws -> CapabilityInvocationResult = {
            try OwnerWriteLease.run(self.writeLease) {
                let livePinned = try self.resolveFreshPinnedState(context: context)
                try self.verifyPinnedLaunchBinding(
                    instanceId: plan.instanceId,
                    plannedGeneration: plan.pinnedGeneration,
                    plannedLaunchId: plan.pinnedLaunchId,
                    plannedConfigMode: nil,
                    currentPinned: livePinned
                )
                return try self.invoke(
                    plugin: plugin,
                    instance: instance,
                    operationId: "flows.cutByName",
                    inputs: ["name": plan.pattern],
                    policy: .explicitMutation,
                    expectedIdentity: context.expectedIdentity,
                    pinnedState: livePinned
                ) {
                    try self.writeLease?.requireActive()
                    let checkPinned = try self.resolveFreshPinnedState(context: context)
                    try self.verifyPinnedLaunchBinding(
                        instanceId: plan.instanceId,
                        plannedGeneration: plan.pinnedGeneration,
                        plannedLaunchId: plan.pinnedLaunchId,
                        plannedConfigMode: nil,
                        currentPinned: checkPinned
                    )
                }
            }
        }
        let raw = try context.instanceLockURL.map { try FileLock.withLock(at: $0, body: runWrite) } ?? runWrite()
        return finalizeFlowCutResult(raw: raw)
    }
}

private extension CapabilityEngine {
    struct VerifiedRunningLaunch {
        let state: RuntimePidState
        let launchId: String
        let configMode: String
    }

    /// Requires a non-nil fresh launch record whenever a live reload provider is supplied (R4-P1-04).
    func resolveFreshPinnedState(context: MutationExecutionContext) throws -> RuntimePidState? {
        guard let reload = context.reloadPinnedState else {
            return context.pinnedState
        }
        guard let fresh = try reload() else {
            throw PiplyError(
                code: .requestConflict,
                message: "Active running launch disappeared before control write."
            )
        }
        return fresh
    }

    func requireCompleteRunningLaunch(
        plugin: LoadedPlugin,
        instanceId: String,
        pinnedState: RuntimePidState?
    ) throws -> VerifiedRunningLaunch {
        try verifyCompleteLaunchForMutation(
            plugin: plugin,
            instanceId: instanceId,
            pinnedState: pinnedState,
            mutationContext: .runningMutation
        )
        guard let state = pinnedState,
              let launchId = state.launchId,
              let mode = state.pinnedConfigMode else {
            throw PiplyError(code: .requestConflict, message: "Incomplete running launch record; restart required.")
        }
        return VerifiedRunningLaunch(state: state, launchId: launchId, configMode: mode)
    }

    func verifyPinnedLaunchBinding(
        instanceId: String,
        plannedGeneration: Int,
        plannedLaunchId: String,
        plannedConfigMode: String?,
        currentPinned: RuntimePidState?
    ) throws {
        guard let currentPinned,
              currentPinned.instanceId == instanceId,
              currentPinned.state == .running else {
            throw PiplyError(
                code: .requestConflict,
                message: "Running launch for '\(instanceId)' is no longer active; re-plan required."
            )
        }
        guard currentPinned.generation == plannedGeneration,
              currentPinned.launchId == plannedLaunchId,
              currentPinned.pinnedEndpointsResolved == true,
              let liveMode = currentPinned.pinnedConfigMode else {
            throw PiplyError(
                code: .requestConflict,
                message: "Running launch generation or identity changed before execution; re-plan required."
            )
        }
        if let plannedConfigMode, liveMode != plannedConfigMode {
            throw PiplyError(
                code: .requestConflict,
                message: "Effective launch persistence policy changed before execution; re-plan required."
            )
        }
    }

    func reconcileSwitchResult(raw: CapabilityInvocationResult, expectedExit: String) -> CapabilityInvocationResult {
        var drifts = raw.drifts
        if raw.outcome == .applied {
            let observed = raw.reconciled?["activeExit"]?.string(at: [])
            if observed != expectedExit {
                var obsLabel = "unavailable"
                if let obs = observed { obsLabel = obs }
                drifts.append(ContractDrift(
                    operationId: raw.operationId,
                    fieldKey: "activeExit",
                    kind: .reconcileMismatch,
                    detail: "Expected active exit '\(expectedExit)' after switch, observed '\(obsLabel)'."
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

    func finalizeFlowCutResult(raw: CapabilityInvocationResult) -> CapabilityInvocationResult {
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

    struct MatchedFlowsPreview {
        let exactCount: Int
        let suffixCount: Int
        let rows: [FlowCutPreviewRow]
    }

    func matchFlowPreviewRowsStrict(items: [JSONValue], pattern: String) throws -> MatchedFlowsPreview {
        let lowerPat = pattern.lowercased()
        let suffix = "." + lowerPat
        var exactCount = 0
        var suffixCount = 0
        var rows: [FlowCutPreviewRow] = []
        for item in items {
            guard case let .object(dict) = item,
                  let host = dict["name"]?.string(at: []),
                  !host.isEmpty else {
                throw PiplyError(
                    code: .runtimeError,
                    message: "Flow list contained an entry missing a valid string 'name'; refusing zero-match preview."
                )
            }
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
