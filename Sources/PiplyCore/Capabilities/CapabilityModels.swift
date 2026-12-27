import Foundation

public enum LifecycleMutationContext: String, Sendable, Equatable {
    case runningMutation
    case gracefulQuitWhileStopping
}

public enum EffectPolicy: String, Sendable, Equatable {
    case passiveOnly
    case explicitActiveProbe
    case explicitMutation
    case explicitSensitiveRead

    public func permits(_ effectClass: EffectClass) -> Bool {
        switch self {
        case .passiveOnly:
            return effectClass == .passiveRead
        case .explicitActiveProbe:
            return effectClass == .passiveRead || effectClass == .activeProbe
        case .explicitMutation:
            return effectClass == .mutation
        case .explicitSensitiveRead:
            return effectClass == .sensitiveRead
        }
    }
}

public enum ContractDriftKind: String, Sendable, Codable, Equatable {
    case missingRequired
    case missingOptional
    case nullValue
    case typeMismatch
    case unexpectedStatus
    case unexpectedContentType
    case invalidPayload
    case reconcileMismatch
}

public struct ContractDrift: Sendable, Codable, Equatable {
    public let operationId: String
    public let fieldKey: String?
    public let kind: ContractDriftKind
    public let detail: String

    public init(operationId: String, fieldKey: String?, kind: ContractDriftKind, detail: String) {
        self.operationId = operationId
        self.fieldKey = fieldKey
        self.kind = kind
        self.detail = detail
    }
}

public struct SchemaFieldSummary: Sendable, Codable, Equatable {
    public let path: String
    public let valueType: String

    public init(path: String, valueType: String) {
        self.path = path
        self.valueType = valueType
    }
}

public struct CapabilityAvailability: Sendable, Codable, Equatable {
    public let operationId: String
    public let effectClass: EffectClass
    public let supported: Bool
    public let reason: String?
    public let requiresGroupConfirmation: Bool
    public let matchScopeDescription: String?
    public let mayPersistExternalConfig: Bool
}

public struct CapabilityInvocationResult: Sendable, Codable, Equatable {
    public let operationId: String
    public let effectClass: EffectClass
    public let outcome: OperationStatusOutcome
    public let statusCode: Int?
    public let contentType: String?
    public let latencyMs: Double?
    public let projected: [String: JSONValue]
    public let drifts: [ContractDrift]
    public let schemaSummary: [SchemaFieldSummary]
    public let reconciled: [String: JSONValue]?
}

public enum PassiveDoctorStatus: String, Sendable, Codable, Equatable {
    case ok
    case unsupported
    case unavailable
    case timeout
    case invalid
    case drift
}

public struct PassiveDoctorItem: Sendable, Codable, Equatable {
    public let operationId: String
    public let status: PassiveDoctorStatus
    public let statusCode: Int?
    public let contentType: String?
    public let latencyMs: Double?
    public let drifts: [ContractDrift]
    public let detail: String?
}

public struct PassiveDoctorReport: Sendable, Codable, Equatable {
    public let pluginId: String
    public let instanceId: String
    public let results: [PassiveDoctorItem]
    public let budgetExhausted: Bool
}
