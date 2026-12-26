import Foundation

public struct CapabilityEngine: Sendable {
    private let transport: LocalHTTPTransport
    private let prover: any PeerIdentityProving

    public init(
        transport: LocalHTTPTransport = LocalHTTPTransport(),
        prover: any PeerIdentityProving = DarwinPeerIdentityProver()
    ) {
        self.transport = transport
        self.prover = prover
    }

    public func availableCapabilities(
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        hasVerifiedIdentity: Bool
    ) -> [CapabilityAvailability] {
        guard let ops = plugin.manifest.operations else { return [] }
        return ops.map { op in
            let (supported, reason) = evaluateSupport(
                op: op,
                instance: instance,
                hasVerifiedIdentity: hasVerifiedIdentity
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
        includeSafeSchema: Bool = false
    ) throws -> CapabilityInvocationResult {
        guard let op = plugin.manifest.operation(id: operationId) else {
            throw PiplyError(
                code: .capabilityUnsupported,
                message: "Plugin '\(plugin.manifest.id)' does not declare operation '\(operationId)'."
            )
        }
        guard op.supported else {
            let reason: String
            if let explicit = op.unsupportedReason {
                reason = explicit
            } else {
                reason = "Operation '\(operationId)' is unsupported by this plugin."
            }
            throw PiplyError(code: .capabilityUnsupported, message: reason)
        }
        guard policy.permits(op.effectClass) else {
            let msg = "Operation '\(operationId)' (\(op.effectClass.rawValue)) disallowed under \(policy.rawValue)."
            throw PiplyError(code: .capabilityUnsupported, message: msg)
        }
        guard let endpoint = resolveEndpoint(ref: op.endpointRef, instance: instance) else {
            throw PiplyError(
                code: .capabilityUnsupported,
                message: "Instance '\(instance.id)' has no configured endpoint for '\(operationId)'."
            )
        }
        let verifier = try buildPreWriteVerifier(op: op, endpoint: endpoint, expectedIdentity: expectedIdentity)
        let request = try buildRequest(op: op, inputs: inputs)
        let response = try transport.send(request: request, endpoint: endpoint, preWriteVerifier: verifier)
        return buildInvocationResult(
            plugin: plugin,
            instance: instance,
            op: op,
            response: response,
            includeSafeSchema: includeSafeSchema
        )
    }

    public func runPassiveDoctor(
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        budgetSec: Double = 9.0
    ) -> PassiveDoctorReport {
        let deadline = Date().addingTimeInterval(budgetSec)
        let passiveOps = plugin.manifest.passiveReadOperations()
        var items: [PassiveDoctorItem] = []
        var exhausted = false

        for op in passiveOps {
            if Date() >= deadline {
                exhausted = true
                items.append(PassiveDoctorItem(
                    operationId: op.id,
                    status: .timeout,
                    statusCode: nil,
                    latencyMs: nil,
                    drifts: [],
                    detail: "Doctor wall-clock budget exhausted."
                ))
                continue
            }
            items.append(evaluatePassiveDoctorOp(plugin: plugin, instance: instance, op: op))
        }
        return PassiveDoctorReport(
            pluginId: plugin.manifest.id,
            instanceId: instance.id,
            results: items,
            budgetExhausted: exhausted
        )
    }
}

private extension CapabilityEngine {
    struct ParsedProjection {
        let projected: [String: JSONValue]
        let drifts: [ContractDrift]
        let schema: [SchemaFieldSummary]
    }

    func evaluateSupport(
        op: PluginOperationSpec,
        instance: InstanceDefinition,
        hasVerifiedIdentity: Bool
    ) -> (Bool, String?) {
        if !op.supported {
            return (false, op.unsupportedReason)
        }
        if resolveEndpoint(ref: op.endpointRef, instance: instance) == nil {
            return (false, "Required endpoint is not configured.")
        }
        if op.effectClass == .mutation && !hasVerifiedIdentity {
            return (false, "Verified running instance identity is required for control mutations.")
        }
        return (true, nil)
    }

    func resolveEndpoint(ref: String?, instance: InstanceDefinition) -> LocalEndpoint? {
        guard let ref else { return nil }
        if ref == "metrics" {
            return instance.metricsEndpoint.map { .loopbackTCP($0) }
        }
        if ref == "control" {
            return instance.controlEndpoint
        }
        return nil
    }

    func buildPreWriteVerifier(
        op: PluginOperationSpec,
        endpoint: LocalEndpoint,
        expectedIdentity: ProcessIdentity?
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
            try prover.verifyConnectedPeer(fd: fd, endpoint: endpoint, expectedIdentity: expected)
        }
    }

    func buildRequest(op: PluginOperationSpec, inputs: [String: String]) throws -> LocalHTTPRequest {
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
        return LocalHTTPRequest(
            method: method,
            path: path,
            headers: headers,
            body: body,
            timeoutMs: op.timeoutMs ?? 2000,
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
                let encoded = encodeQueryValue(value)
                pairs.append("\(binding.queryName)=\(encoded)")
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
        let data = try encoder.encode(JSONValue.object(dict))
        return (data, [("Content-Type", "application/json")])
    }

    func encodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    func matchOutcome(statusCode: Int, op: PluginOperationSpec) -> OperationStatusOutcome? {
        if let spec = op.acceptedStatuses?.first(where: { $0.code == statusCode }) {
            return spec.outcome
        }
        return nil
    }

    func expectsJSON(statusCode: Int, op: PluginOperationSpec) -> Bool {
        if let spec = op.acceptedStatuses?.first(where: { $0.code == statusCode }),
           let overrideType = spec.contentType {
            return overrideType.lowercased().contains("json")
        }
        guard let responseType = op.responseContentType else { return false }
        return responseType.lowercased().contains("json")
    }

    func parseAndProject(data: Data, op: PluginOperationSpec, includeSafeSchema: Bool) -> ParsedProjection {
        guard let tree = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            let drift = ContractDrift(
                operationId: op.id,
                fieldKey: nil,
                kind: .invalidPayload,
                detail: "Response body could not be parsed as JSON."
            )
            return ParsedProjection(projected: [:], drifts: [drift], schema: [])
        }
        var projected: [String: JSONValue] = [:]
        var drifts: [ContractDrift] = []
        var claimedRoots: Set<String> = []
        for spec in op.projection ?? [] {
            for candidate in spec.paths {
                if let first = candidate.split(separator: ".").first {
                    claimedRoots.insert(String(first))
                }
            }
            extractField(spec: spec, from: tree, opId: op.id, into: &projected, drifts: &drifts)
        }
        let schema = includeSafeSchema ? buildSafeSchema(tree: tree, claimedRoots: claimedRoots) : []
        return ParsedProjection(projected: projected, drifts: drifts, schema: schema)
    }

    func extractField(
        spec: ProjectionFieldSpec,
        from tree: JSONValue,
        opId: String,
        into projected: inout [String: JSONValue],
        drifts: inout [ContractDrift]
    ) {
        for path in spec.paths {
            guard let found = lookup(path: path, in: tree) else { continue }
            if found == .null { continue }
            if matchesType(value: found, expected: spec.valueType) {
                projected[spec.key] = found
                return
            }
            drifts.append(ContractDrift(
                operationId: opId,
                fieldKey: spec.key,
                kind: .typeMismatch,
                detail: "Field '\(path)' did not match expected type '\(spec.valueType.rawValue)'."
            ))
            return
        }
        if spec.required == true {
            drifts.append(ContractDrift(
                operationId: opId,
                fieldKey: spec.key,
                kind: .missingRequired,
                detail: "Required field '\(spec.key)' missing from response."
            ))
        }
    }

    func lookup(path: String, in tree: JSONValue) -> JSONValue? {
        tree.value(at: path.split(separator: ".").map(String.init))
    }

    func matchesType(value: JSONValue, expected: ProjectionValueType) -> Bool {
        switch (expected, value) {
        case (.string, .string), (.bool, .bool), (.array, .array), (.object, .object):
            return true
        case (.double, .double), (.double, .int), (.double, .uint):
            return true
        case (.int, .int), (.int, .uint):
            return true
        case (.uint64, .uint):
            return true
        case let (.uint64, .int(num)):
            return num >= 0
        case let (.stringArray, .array(items)):
            return items.allSatisfy { if case .string = $0 { return true }; return false }
        default:
            return false
        }
    }

    /// Emits ONLY safe top-level field path + JSON type metadata; never leaks values or nested dynamic map keys.
    func buildSafeSchema(tree: JSONValue, claimedRoots: Set<String>) -> [SchemaFieldSummary] {
        let report = tree.safeSchemaMetadata(approvedRootKeys: claimedRoots)
        return report.fields
            .filter { !$0.approved && isSafeSchemaKey($0.path) }
            .map { SchemaFieldSummary(path: $0.path, valueType: $0.valueType) }
    }

    func isSafeSchemaKey(_ key: String) -> Bool {
        guard !key.isEmpty && key.count <= 40 else { return false }
        return key.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || (scalar.value >= 48 && scalar.value <= 57)
                || scalar == "_" || scalar == "-"
        }
    }

    func buildInvocationResult(
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        op: PluginOperationSpec,
        response: LocalHTTPResponse,
        includeSafeSchema: Bool
    ) -> CapabilityInvocationResult {
        let outcome = matchOutcome(statusCode: response.statusCode, op: op)
        var drifts: [ContractDrift] = []
        var projected: [String: JSONValue] = [:]
        var schema: [SchemaFieldSummary] = []

        if outcome == nil {
            drifts.append(ContractDrift(
                operationId: op.id,
                fieldKey: nil,
                kind: .unexpectedStatus,
                detail: "HTTP \(response.statusCode) is not in acceptedStatuses."
            ))
        } else if expectsJSON(statusCode: response.statusCode, op: op) {
            let parsed = parseAndProject(data: response.body, op: op, includeSafeSchema: includeSafeSchema)
            projected = parsed.projected
            drifts.append(contentsOf: parsed.drifts)
            schema = parsed.schema
        }

        let finalOutcome = outcome ?? .rejected
        let reconciled = reconcileIfNeeded(plugin: plugin, instance: instance, op: op, outcome: finalOutcome)
        return CapabilityInvocationResult(
            operationId: op.id,
            effectClass: op.effectClass,
            outcome: finalOutcome,
            statusCode: response.statusCode,
            latencyMs: response.latencyMs,
            projected: projected,
            drifts: drifts,
            schemaSummary: schema,
            reconciled: reconciled
        )
    }

    func reconcileIfNeeded(
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        op: PluginOperationSpec,
        outcome: OperationStatusOutcome
    ) -> [String: JSONValue]? {
        guard outcome == .applied || outcome == .pendingRestart,
              let reconcileId = op.reconcileOperation else {
            return nil
        }
        return try? invoke(
            plugin: plugin,
            instance: instance,
            operationId: reconcileId,
            policy: .passiveOnly
        ).projected
    }

    func evaluatePassiveDoctorOp(
        plugin: LoadedPlugin,
        instance: InstanceDefinition,
        op: PluginOperationSpec
    ) -> PassiveDoctorItem {
        guard resolveEndpoint(ref: op.endpointRef, instance: instance) != nil else {
            return makeDoctorItem(op.id, status: .unavailable, detail: "Endpoint not configured.")
        }
        do {
            let res = try invoke(plugin: plugin, instance: instance, operationId: op.id, policy: .passiveOnly)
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
            latencyMs: res?.latencyMs,
            drifts: res?.drifts ?? [],
            detail: detail
        )
    }
}
