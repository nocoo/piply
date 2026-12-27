import Foundation

public struct CapabilityEngine: Sendable {
    let transport: LocalHTTPTransport
    let prover: any PeerIdentityProving
    let acceptanceStore: UpgradeAcceptanceStore?
    let writeLease: OwnerWriteLease?

    public init(
        transport: LocalHTTPTransport = LocalHTTPTransport(),
        prover: any PeerIdentityProving = DarwinPeerIdentityProver(),
        acceptanceStore: UpgradeAcceptanceStore? = nil,
        writeLease: OwnerWriteLease? = nil
    ) {
        self.transport = transport
        self.prover = prover
        self.acceptanceStore = acceptanceStore
        self.writeLease = writeLease
    }

    public func availableCapabilities(
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        hasVerifiedIdentity: Bool,
        pinnedState: RuntimePidState? = nil
    ) -> [CapabilityAvailability] {
        guard let ops = plugin.manifest.operations else { return [] }
        let mutationGate = computeMutationAvailabilityGate(
            plugin: plugin,
            hasVerifiedIdentity: hasVerifiedIdentity,
            pinnedState: pinnedState
        )
        return ops.map { op in
            let (supported, reason) = evaluateSupport(
                op: op,
                instance: instance,
                pinnedState: pinnedState,
                mutationGate: mutationGate
            )
            return CapabilityAvailability(
                operationId: op.id,
                effectClass: op.effectClass,
                supported: supported,
                reason: reason,
                requiresGroupConfirmation: op.requiresGroupConfirmation == true,
                matchScopeDescription: op.matchScopeDescription,
                mayPersistExternalConfig: op.mayPersistExternalConfig == true
            )
        }
    }

    public func invoke(
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        operationId: String,
        inputs: [String: String] = [:],
        policy: EffectPolicy,
        expectedIdentity: ProcessIdentity? = nil,
        pinnedState: RuntimePidState? = nil,
        includeSafeSchema: Bool = false,
        timeoutOverrideMs: Int? = nil,
        mutationContext: LifecycleMutationContext = .runningMutation,
        bypassWriteLease: Bool = false,
        preWriteValidator: (@Sendable () throws -> Void)? = nil
    ) throws -> CapabilityInvocationResult {
        let op = try resolveAuthorizedOperation(plugin: plugin, operationId: operationId, policy: policy)
        try verifyPinnedContract(plugin: plugin, pinnedState: pinnedState)
        if op.effectClass == .mutation {
            try verifyCompleteLaunchForMutation(
                plugin: plugin,
                instanceId: instance.id,
                pinnedState: pinnedState,
                mutationContext: mutationContext
            )
        }
        guard let endpoint = resolveEndpoint(ref: op.endpointRef, instance: instance, pinnedState: pinnedState) else {
            throw PiplyError(
                code: .capabilityUnsupported,
                message: "Instance '\(instance.id)' has no configured endpoint for '\(operationId)'."
            )
        }
        let effectiveIdentity = try resolveVerifiedIdentity(
            op: op,
            expectedIdentity: expectedIdentity,
            pinnedState: pinnedState
        )
        let verifier = try buildPreWriteVerifier(
            op: op,
            endpoint: endpoint,
            expectedIdentity: effectiveIdentity,
            preWriteValidator: preWriteValidator
        )
        let request = try buildRequest(op: op, inputs: inputs, timeoutOverrideMs: timeoutOverrideMs)
        let startNs = DispatchTime.now().uptimeNanoseconds
        let activeLease = (op.effectClass == .mutation && !bypassWriteLease) ? writeLease : nil
        let response = try OwnerWriteLease.run(activeLease) {
            try transport.send(request: request, endpoint: endpoint, preWriteVerifier: verifier)
        }
        let remainingMs = computeRemainingMs(
            budgetMs: timeoutOverrideMs,
            elapsedNs: DispatchTime.now().uptimeNanoseconds &- startNs
        )
        let resultCtx = InvocationResultContext(
            plugin: plugin,
            instance: instance,
            op: op,
            pinnedState: pinnedState,
            includeSafeSchema: includeSafeSchema,
            remainingMs: remainingMs
        )
        return buildInvocationResult(ctx: resultCtx, response: response)
    }

    public func runPassiveDoctor(
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        pinnedState: RuntimePidState? = nil,
        budgetSec: Double = 9.0,
        shouldCancel: (@Sendable () -> Bool)? = nil
    ) -> PassiveDoctorReport {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let budgetNs = budgetSec <= 0 ? UInt64(0) : UInt64(budgetSec * 1_000_000_000.0)
        let deadlineNs = nowNs &+ budgetNs
        let passiveOps = plugin.manifest.passiveReadOperations(autoSweepOnly: true)
        var items: [PassiveDoctorItem] = []
        var exhausted = false

        for op in passiveOps {
            if shouldCancel?() == true { break }
            let currentNs = DispatchTime.now().uptimeNanoseconds
            let remainingMs = currentNs >= deadlineNs ? 0 : Int((deadlineNs &- currentNs) / 1_000_000)
            if remainingMs <= 0 {
                exhausted = true
                items.append(makeDoctorItem(op.id, status: .timeout, detail: "Doctor wall-clock budget exhausted."))
                continue
            }
            let opTimeout = op.timeoutMs ?? 2000
            let opBudget = min(opTimeout, remainingMs)
            let item = evaluatePassiveDoctorOp(
                plugin: plugin,
                instance: instance,
                op: op,
                pinnedState: pinnedState,
                timeoutMs: opBudget
            )
            // Recheck wall deadline after EVERY op, including sub-ms truncation timeouts and late final calls (P2-07).
            if DispatchTime.now().uptimeNanoseconds >= deadlineNs
                || (item.status == .timeout && remainingMs <= opTimeout) {
                exhausted = true
            }
            items.append(item)
        }
        return PassiveDoctorReport(
            pluginId: plugin.manifest.id,
            instanceId: instance.id,
            results: items,
            budgetExhausted: exhausted
        )
    }
}

extension CapabilityEngine {
    func resolveAuthorizedOperation(
        plugin: LoadedPlugin,
        operationId: String,
        policy: EffectPolicy
    ) throws -> PluginOperationSpec {
        guard let op = plugin.manifest.operation(id: operationId) else {
            throw PiplyError(
                code: .capabilityUnsupported,
                message: "Plugin '\(plugin.manifest.id)' does not declare operation '\(operationId)'."
            )
        }
        guard op.supported else {
            let reason = op.unsupportedReason ?? "Operation '\(operationId)' is unsupported by this plugin."
            throw PiplyError(code: .capabilityUnsupported, message: reason)
        }
        guard policy.permits(op.effectClass) else {
            let msg = "Operation '\(operationId)' (\(op.effectClass.rawValue)) disallowed under \(policy.rawValue)."
            throw PiplyError(code: .capabilityUnsupported, message: msg)
        }
        return op
    }

    func verifyPinnedContract(plugin: LoadedPlugin, pinnedState: RuntimePidState?) throws {
        guard let pinned = pinnedState else { return }
        guard pinned.manifestSHA256 == plugin.manifestSHA256 && pinned.pluginSource == plugin.source else {
            throw PiplyError(
                code: .requestConflict,
                message: "Running generation \(pinned.generation) uses a different plugin manifest; restart required."
            )
        }
    }

    func resolveVerifiedIdentity(
        op: PluginOperationSpec,
        expectedIdentity: ProcessIdentity?,
        pinnedState: RuntimePidState?
    ) throws -> ProcessIdentity? {
        guard op.effectClass == .mutation else { return expectedIdentity }
        if let pinned = pinnedState, let pinnedIdent = pinned.identity {
            if let expectedIdentity, !pinnedIdent.matchesStableIdentity(expectedIdentity) {
                throw PiplyError(
                    code: .identityUnverified,
                    message: "Running generation identity drifted from expected identity."
                )
            }
            return pinnedIdent
        }
        return expectedIdentity
    }

    func verifyCompleteLaunchForMutation(
        plugin: LoadedPlugin,
        instanceId: String,
        pinnedState: RuntimePidState?,
        mutationContext: LifecycleMutationContext
    ) throws {
        guard let pinned = pinnedState, pinned.instanceId == instanceId else {
            throw PiplyError(
                code: .requestConflict,
                message: "Control mutation requires an active running launch record for '\(instanceId)'."
            )
        }
        if mutationContext == .gracefulQuitWhileStopping {
            guard pinned.state == .stopping || pinned.state == .running, pinned.identity != nil else {
                throw PiplyError(
                    code: .requestConflict,
                    message: "Graceful quit requires a stopping or running instance identity."
                )
            }
            return
        }
        guard pinned.state == .running,
              pinned.launchId != nil,
              pinned.pinnedConfigMode != nil,
              pinned.pinnedEndpointsResolved == true,
              pinned.executablePath != nil else {
            throw PiplyError(
                code: .requestConflict,
                message: "Running launch metadata is incomplete; restart '\(instanceId)' before control mutations."
            )
        }
        if plugin.manifest.requiresMutationAcceptance == true {
            guard let pinnedExeSHA = pinned.executableSHA256, !pinnedExeSHA.isEmpty else {
                let msg = "Running launch for '\(instanceId)' lacks executable digest; restart required."
                throw PiplyError(code: .capabilityUnsupported, message: msg)
            }
            guard let store = acceptanceStore,
                  store.isVerifiedForMutations(
                      plugin: plugin,
                      executablePath: pinned.expectedExecutablePath,
                      pinnedExecutableSHA256: pinnedExeSHA,
                      verifyLiveDiskHash: true
                  ) else {
                let msg = "Candidate binary/manifest for '\(plugin.manifest.id)' lacks verified acceptance receipt."
                throw PiplyError(code: .capabilityUnsupported, message: msg)
            }
        }
    }

    /// Evaluates mutation readiness, manifest contract & acceptance ONCE per instance refresh (R5-P1-04/R5-P2-02).
    func computeMutationAvailabilityGate(
        plugin: LoadedPlugin,
        hasVerifiedIdentity: Bool,
        pinnedState: RuntimePidState?
    ) -> (Bool, String?) {
        if !hasVerifiedIdentity {
            return (false, "Verified running instance identity is required for control mutations.")
        }
        guard let pinned = pinnedState,
              pinned.state == .running,
              pinned.launchId != nil,
              pinned.pinnedConfigMode != nil,
              pinned.pinnedEndpointsResolved == true,
              pinned.executablePath != nil else {
            return (false, "Incomplete or inactive launch metadata; restart required for control mutations.")
        }
        guard pinned.manifestSHA256 == plugin.manifestSHA256 && pinned.pluginSource == plugin.source else {
            return (false, "Running generation uses a different plugin manifest; restart required.")
        }
        if plugin.manifest.requiresMutationAcceptance == true {
            guard let pinnedExeSHA = pinned.executableSHA256, !pinnedExeSHA.isEmpty else {
                return (false, "Running launch lacks executable digest; restart required for control mutations.")
            }
            guard let store = acceptanceStore,
                  store.isVerifiedForMutations(
                      plugin: plugin,
                      executablePath: pinned.expectedExecutablePath,
                      pinnedExecutableSHA256: pinnedExeSHA,
                      verifyLiveDiskHash: false
                  ) else {
                return (false, "Candidate binary/manifest not verified by upgrade acceptance receipt.")
            }
        }
        return (true, nil)
    }

    func evaluateSupport(
        op: PluginOperationSpec,
        instance: InstanceDefinition,
        pinnedState: RuntimePidState?,
        mutationGate: (Bool, String?)
    ) -> (Bool, String?) {
        if !op.supported { return (false, op.unsupportedReason) }
        if resolveEndpoint(ref: op.endpointRef, instance: instance, pinnedState: pinnedState) == nil {
            return (false, "Required endpoint is not configured.")
        }
        if op.effectClass == .mutation {
            return mutationGate
        }
        return (true, nil)
    }

    func resolveEndpoint(
        ref: String?,
        instance: InstanceDefinition,
        pinnedState: RuntimePidState?
    ) -> LocalEndpoint? {
        guard let ref else { return nil }
        let strictlyPinned = pinnedState?.pinnedEndpointsResolved == true
        if ref == "metrics" {
            let fallback = pinnedState?.pinnedMetricsEndpoint ?? instance.metricsEndpoint
            let hp = strictlyPinned ? pinnedState?.pinnedMetricsEndpoint : fallback
            return hp.map { .loopbackTCP($0) }
        }
        if ref == "control" {
            let fallback = pinnedState?.pinnedControlEndpoint ?? instance.controlEndpoint
            return strictlyPinned ? pinnedState?.pinnedControlEndpoint : fallback
        }
        return nil
    }

    func buildPreWriteVerifier(
        op: PluginOperationSpec,
        endpoint: LocalEndpoint,
        expectedIdentity: ProcessIdentity?,
        preWriteValidator: (@Sendable () throws -> Void)?
    ) throws -> ((Int32) throws -> Void)? {
        guard op.effectClass == .mutation else { return nil }
        guard let expected = expectedIdentity else {
            throw PiplyError(
                code: .identityUnverified,
                message: "Mutation '\(op.id)' requires verified process identity before writing."
            )
        }
        let prover = self.prover
        return { fd in
            try preWriteValidator?()
            try prover.verifyConnectedPeer(fd: fd, endpoint: endpoint, expectedIdentity: expected)
        }
    }

    func buildRequest(
        op: PluginOperationSpec,
        inputs: [String: String],
        timeoutOverrideMs: Int?
    ) throws -> LocalHTTPRequest {
        var method = "GET"
        if let verb = op.method { method = verb }
        var path = "/"
        if let tmpl = op.pathTemplate { path = tmpl }
        if let bindings = op.queryBindings, !bindings.isEmpty {
            let queryItems = try buildQueryItems(bindings: bindings, inputs: inputs)
            if !queryItems.isEmpty {
                let sep = path.contains("?") ? "&" : "?"
                path += sep + queryItems.joined(separator: "&")
            }
        }
        let (body, headers) = try buildBody(binding: op.bodyBinding, inputs: inputs)
        var effectiveTimeout = op.timeoutMs ?? 2000
        if let timeoutOverrideMs {
            effectiveTimeout = min(effectiveTimeout, max(1, timeoutOverrideMs))
        }
        return LocalHTTPRequest(
            method: method,
            path: path,
            headers: headers,
            body: body,
            timeoutMs: effectiveTimeout,
            maxResponseBytes: op.maxResponseBytes ?? 262_144
        )
    }

    func buildQueryItems(bindings: [QueryBindingSpec], inputs: [String: String]) throws -> [String] {
        var pairs: [String] = []
        for binding in bindings {
            let raw = inputs[binding.inputKey]
            if binding.required && raw == nil {
                throw PiplyError(code: .invalidArgs, message: "Missing required input '\(binding.inputKey)'.")
            }
            if let value = raw {
                if binding.nonEmpty && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw PiplyError(code: .invalidArgs, message: "Input '\(binding.inputKey)' must not be empty.")
                }
                pairs.append("\(binding.queryName)=\(encodeQueryValue(value))")
            }
        }
        return pairs
    }

    func buildBody(binding: BodyBindingSpec?, inputs: [String: String]) throws -> (Data?, [(String, String)]) {
        guard let binding, binding.mode == "jsonObject", let fields = binding.fields else {
            return (nil, [])
        }
        var dict: [String: JSONValue] = [:]
        for (bodyKey, inputKey) in fields {
            guard let val = inputs[inputKey] else {
                throw PiplyError(code: .invalidArgs, message: "Missing required body input '\(inputKey)'.")
            }
            dict[bodyKey] = .string(val)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try encoder.encode(JSONValue.object(dict)), [("Content-Type", "application/json")])
    }

    func encodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    func computeRemainingMs(budgetMs: Int?, elapsedNs: UInt64) -> Int? {
        guard let budgetMs else { return nil }
        let elapsedMs = Int(elapsedNs / 1_000_000)
        return max(0, budgetMs - elapsedMs)
    }

    func evaluatePassiveDoctorOp(
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        op: PluginOperationSpec,
        pinnedState: RuntimePidState?,
        timeoutMs: Int
    ) -> PassiveDoctorItem {
        guard resolveEndpoint(ref: op.endpointRef, instance: instance, pinnedState: pinnedState) != nil else {
            return makeDoctorItem(op.id, status: .unavailable, detail: "Endpoint not configured.")
        }
        do {
            let res = try invoke(
                plugin: plugin,
                instance: instance,
                operationId: op.id,
                policy: .passiveOnly,
                pinnedState: pinnedState,
                timeoutOverrideMs: timeoutMs
            )
            if res.outcome == .unsupported {
                return makeDoctorItem(op.id, status: .unsupported, res: res, detail: "Endpoint reported unsupported.")
            }
            if res.drifts.contains(where: { $0.kind == .invalidPayload }) {
                return makeDoctorItem(op.id, status: .invalid, res: res, detail: "Invalid payload.")
            }
            return makeDoctorItem(op.id, status: res.drifts.isEmpty ? .ok : .drift, res: res)
        } catch {
            let msg = "\(error)"
            let status: PassiveDoctorStatus = msg.lowercased().contains("timed out") ? .timeout : .unavailable
            return makeDoctorItem(op.id, status: status, detail: msg)
        }
    }

    func makeDoctorItem(
        _ opId: String,
        status: PassiveDoctorStatus,
        res: CapabilityInvocationResult? = nil,
        detail: String? = nil
    ) -> PassiveDoctorItem {
        PassiveDoctorItem(
            operationId: opId,
            status: status,
            statusCode: res?.statusCode,
            contentType: res?.contentType,
            latencyMs: res?.latencyMs,
            drifts: res?.drifts ?? [],
            detail: detail
        )
    }
}
