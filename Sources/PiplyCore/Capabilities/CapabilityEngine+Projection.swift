import Foundation

extension CapabilityEngine {
    static let maxSafeJSONInt: Int64 = 9_007_199_254_740_991
    static let maxSafeJSONUInt: UInt64 = 9_007_199_254_740_991

    struct ParsedProjection {
        let projected: [String: JSONValue]
        let drifts: [ContractDrift]
        let schema: [SchemaFieldSummary]
    }

    struct InvocationResultContext {
        let plugin: LoadedPlugin
        let instance: InstanceDefinition
        let op: PluginOperationSpec
        let pinnedState: RuntimePidState?
        let includeSafeSchema: Bool
        let remainingMs: Int?
    }

    func buildInvocationResult(
        ctx: InvocationResultContext,
        response: LocalHTTPResponse
    ) -> CapabilityInvocationResult {
        let outcome = matchOutcome(statusCode: response.statusCode, op: ctx.op)
        var drifts: [ContractDrift] = []
        var projected: [String: JSONValue] = [:]
        var schema: [SchemaFieldSummary] = []

        var finalOutcome = outcome ?? .rejected
        if outcome == nil {
            drifts.append(ContractDrift(
                operationId: ctx.op.id,
                fieldKey: nil,
                kind: .unexpectedStatus,
                detail: "HTTP \(response.statusCode) is not in acceptedStatuses."
            ))
        } else if outcome == .ok || outcome == .applied || outcome == .pendingRestart {
            let expectedMime = expectedContentType(statusCode: response.statusCode, op: ctx.op)
            let actualMime = response.normalizedContentType
            if let expectedMime, actualMime != expectedMime {
                let gotLabel = actualMime ?? "missing"
                drifts.append(ContractDrift(
                    operationId: ctx.op.id,
                    fieldKey: nil,
                    kind: .unexpectedContentType,
                    detail: "Expected Content-Type '\(expectedMime)', received '\(gotLabel)'."
                ))
            }
            if expectsJSON(expectedMime: expectedMime) {
                let parsed = parseAndProject(data: response.body, op: ctx.op, includeSafeSchema: ctx.includeSafeSchema)
                projected = parsed.projected
                drifts.append(contentsOf: parsed.drifts)
                schema = parsed.schema
                if parsed.drifts.contains(where: { $0.kind == .invalidPayload }) {
                    finalOutcome = .rejected
                }
            }
        }

        let reconciled = reconcileIfNeeded(ctx: ctx, outcome: finalOutcome)
        return CapabilityInvocationResult(
            operationId: ctx.op.id,
            effectClass: ctx.op.effectClass,
            outcome: finalOutcome,
            statusCode: response.statusCode,
            contentType: response.normalizedContentType,
            latencyMs: response.latencyMs,
            projected: projected,
            drifts: drifts,
            schemaSummary: schema,
            reconciled: reconciled
        )
    }

    func matchOutcome(statusCode: Int, op: PluginOperationSpec) -> OperationStatusOutcome? {
        op.acceptedStatuses?.first { $0.code == statusCode }?.outcome
    }

    func expectedContentType(statusCode: Int, op: PluginOperationSpec) -> String? {
        let raw: String?
        if let spec = op.acceptedStatuses?.first(where: { $0.code == statusCode }),
           let overrideType = spec.contentType {
            raw = overrideType
        } else {
            raw = op.responseContentType
        }
        return raw?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    func expectsJSON(expectedMime: String?) -> Bool {
        guard let expectedMime else { return false }
        return expectedMime == "application/json" || expectedMime.hasSuffix("+json")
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
                    let cleanRoot = first.hasSuffix("[]") ? String(first.dropLast(2)) : String(first)
                    claimedRoots.insert(cleanRoot)
                }
            }
            extractField(spec: spec, from: tree, opId: op.id, into: &projected, drifts: &drifts)
        }
        let schema = includeSafeSchema ? buildSafeSchema(tree: tree, claimedRoots: claimedRoots) : []
        return ParsedProjection(projected: projected, drifts: drifts, schema: schema)
    }

    /// Evaluates every alias path before reporting drift; constructs strictly sanitized output from approved leaves.
    func extractField(
        spec: ProjectionFieldSpec,
        from tree: JSONValue,
        opId: String,
        into projected: inout [String: JSONValue],
        drifts: inout [ContractDrift]
    ) {
        var sawNull = false
        var mismatchPath: String?
        for path in spec.paths {
            guard let found = lookup(path: path, in: tree) else { continue }
            if found == .null {
                sawNull = true
                continue
            }
            if let sanitized = sanitizeProjectedValue(found, spec: spec, opId: opId, drifts: &drifts) {
                projected[spec.key] = sanitized
                return
            }
            if mismatchPath == nil { mismatchPath = path }
        }
        if let badPath = mismatchPath {
            drifts.append(ContractDrift(
                operationId: opId,
                fieldKey: spec.key,
                kind: .typeMismatch,
                detail: "Field '\(badPath)' did not match expected type '\(spec.valueType.rawValue)'."
            ))
            return
        }
        if sawNull {
            let label = spec.required == true ? "Required" : "Optional"
            drifts.append(ContractDrift(
                operationId: opId,
                fieldKey: spec.key,
                kind: .nullValue,
                detail: "\(label) field '\(spec.key)' was null."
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
        let segments = path.split(separator: ".").map(String.init)
        return resolveSegments(segments, in: tree)
    }

    private func resolveSegments(_ segments: [String], in node: JSONValue) -> JSONValue? {
        guard let head = segments.first else { return node }
        let tail = Array(segments.dropFirst())
        if head.hasSuffix("[]") {
            let key = String(head.dropLast(2))
            guard case let .object(dict) = node, case let .array(items) = dict[key] else { return nil }
            if tail.isEmpty { return .array(items) }
            let mapped = items.compactMap { resolveSegments(tail, in: $0) }
            return .array(mapped)
        }
        guard case let .object(dict) = node, let next = dict[head] else { return nil }
        return resolveSegments(tail, in: next)
    }

    /// Reconstructs values from approved leaves only; stringifies unsafe integers (> 2^53 - 1) and opaque IDs.
    func sanitizeProjectedValue(
        _ value: JSONValue,
        spec: ProjectionFieldSpec,
        opId: String,
        drifts: inout [ContractDrift]
    ) -> JSONValue? {
        switch spec.valueType {
        case .string, .bool, .opaqueId, .double, .int, .uint64:
            return sanitizeScalarValue(value, expected: spec.valueType)
        case .stringArray:
            guard case let .array(items) = value,
                  items.allSatisfy({ if case .string = $0 { return true }; return false }) else {
                return nil
            }
            return .array(items)
        case .array:
            guard case let .array(items) = value else { return nil }
            return .array(sanitizeArray(
                items,
                fieldKey: spec.key,
                itemProjection: spec.itemProjection,
                opId: opId,
                drifts: &drifts
            ))
        case .object:
            guard case let .object(dict) = value else { return nil }
            return .object(sanitizeObject(dict, objectProjection: spec.objectProjection, opId: opId, drifts: &drifts))
        }
    }

    private func sanitizeSignedInt(_ num: Int64) -> JSONValue {
        // Inclusive range check avoids Int64.min abs() overflow trap (R2-P1-11).
        if num > Self.maxSafeJSONInt || num < -Self.maxSafeJSONInt {
            return .string(String(num))
        }
        return .int(num)
    }

    private func sanitizeScalarValue(_ value: JSONValue, expected: ProjectionValueType) -> JSONValue? {
        switch (expected, value) {
        case (.string, .string), (.bool, .bool), (.opaqueId, .string):
            return value
        case let (.opaqueId, .int(num)):
            return .string(String(num))
        case let (.opaqueId, .uint(num)):
            return .string(String(num))
        case (.double, .double), (.double, .int), (.double, .uint):
            return value
        case let (.int, .int(num)):
            return sanitizeSignedInt(num)
        case let (.int, .uint(num)), let (.uint64, .uint(num)):
            return num > Self.maxSafeJSONUInt ? .string(String(num)) : .uint(num)
        case let (.uint64, .int(num)) where num >= 0:
            return sanitizeSignedInt(num)
        default:
            return nil
        }
    }

    private func sanitizeArray(
        _ items: [JSONValue],
        fieldKey: String,
        itemProjection: [ProjectionFieldSpec]?,
        opId: String,
        drifts: inout [ContractDrift]
    ) -> [JSONValue] {
        var result: [JSONValue] = []
        for item in items {
            if let itemProjection {
                // Enforce declared object shape: omit non-object rows and record value-free drift (R2-P1-10).
                guard case let .object(dict) = item else {
                    drifts.append(ContractDrift(
                        operationId: opId,
                        fieldKey: fieldKey,
                        kind: .typeMismatch,
                        detail: "Array '\(fieldKey)' contained non-object element; omitted."
                    ))
                    continue
                }
                let projected = projectApprovedSubfields(dict, specs: itemProjection, opId: opId, drifts: &drifts)
                result.append(.object(projected))
                continue
            }
            switch item {
            case .string, .bool, .double, .null:
                result.append(item)
            case let .int(num):
                result.append(sanitizeSignedInt(num))
            case let .uint(num):
                result.append(num > Self.maxSafeJSONUInt ? .string(String(num)) : .uint(num))
            case let .object(dict):
                result.append(.object(["_type": .string("object"), "_fieldCount": .int(Int64(dict.count))]))
            case let .array(nested):
                result.append(.object(["_type": .string("array"), "_itemCount": .int(Int64(nested.count))]))
            }
        }
        return result
    }

    private func sanitizeObject(
        _ dict: [String: JSONValue],
        objectProjection: [ProjectionFieldSpec]?,
        opId: String,
        drifts: inout [ContractDrift]
    ) -> [String: JSONValue] {
        guard let objectProjection else {
            return ["_fieldCount": .int(Int64(dict.count))]
        }
        return projectApprovedSubfields(dict, specs: objectProjection, opId: opId, drifts: &drifts)
    }

    private func projectApprovedSubfields(
        _ dict: [String: JSONValue],
        specs: [ProjectionFieldSpec],
        opId: String,
        drifts: inout [ContractDrift]
    ) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        let tree = JSONValue.object(dict)
        for subSpec in specs {
            extractField(spec: subSpec, from: tree, opId: opId, into: &out, drifts: &drifts)
        }
        return out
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

    func reconcileIfNeeded(
        ctx: InvocationResultContext,
        outcome: OperationStatusOutcome
    ) -> [String: JSONValue]? {
        guard outcome == .applied || outcome == .pendingRestart,
              let reconcileId = ctx.op.reconcileOperation else {
            return nil
        }
        if let rem = ctx.remainingMs, rem <= 0 { return nil }
        return try? invoke(
            plugin: ctx.plugin,
            instance: ctx.instance,
            operationId: reconcileId,
            policy: .passiveOnly,
            pinnedState: ctx.pinnedState,
            timeoutOverrideMs: ctx.remainingMs
        ).projected
    }
}
