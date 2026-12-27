import Foundation

public enum EffectClass: String, Sendable, Codable, Equatable {
    case passiveRead
    case activeProbe
    case mutation
    case sensitiveRead
}

public enum PluginSourceKind: String, Sendable, Codable, Equatable {
    case builtIn
    case user
}

public enum VersionStream: String, Sendable, Codable, Equatable {
    case stdout
    case stderr
    case both
}

public struct PluginBinarySpec: Sendable, Codable, Equatable {
    public let executable: String
    public let searchPaths: [String]?
    public let versionArgs: [String]?
    public let versionStreams: VersionStream?
}

public enum TemplateVarType: String, Sendable, Codable, Equatable {
    case string
    case int
    case bool
    case host
    case port
    case hostPort
}

public enum TemplateEscape: String, Sendable, Codable, Equatable {
    case none
    case tomlString
    case yamlString
    case jsonString
}

public struct TemplateVariable: Sendable, Codable, Equatable {
    public let name: String
    public let type: TemplateVarType
    public let escape: TemplateEscape?
    public let required: Bool?
    public let defaultValue: String?

    public init(
        name: String,
        type: TemplateVarType,
        escape: TemplateEscape? = nil,
        required: Bool? = nil,
        defaultValue: String? = nil
    ) {
        self.name = name
        self.type = type
        self.escape = escape
        self.required = required
        self.defaultValue = defaultValue
    }
}

public enum LogSinkMode: String, Sendable, Codable, Equatable {
    case nativeRotatingFile
    case hostManagedFile
}

public enum DetachedOutputPolicy: String, Sendable, Codable, Equatable {
    case nativeRotating
    case boundedTruncate
    case discardAfterStart
}

public struct LogSinkSpec: Sendable, Codable, Equatable {
    public let mode: LogSinkMode
    public let flagArgs: [String]?
    public let discardStdio: Bool?
    public let maxRetainedBytes: Int?
    public let detachedOutputPolicy: DetachedOutputPolicy?
}

public struct GracefulShutdownSpec: Sendable, Codable, Equatable {
    public let preferOperation: String?
    public let signal: String?
    public let timeoutSec: Int?
}

public enum NetworkRecoveryPolicy: String, Sendable, Codable, Equatable {
    case none
    case probeThenRestart
    case restartImmediately
}

public struct ConfigPreviewFieldSpec: Sendable, Codable, Equatable {
    public let key: String
    public let label: String
    public let pattern: String
    public let isEndpoint: Bool?

    public init(key: String, label: String, pattern: String, isEndpoint: Bool? = nil) {
        self.key = key
        self.label = label
        self.pattern = pattern
        self.isEndpoint = isEndpoint
    }
}

public struct ConfigPreviewItem: Sendable, Codable, Equatable, Identifiable {
    public var id: String { key }
    public let key: String
    public let label: String
    public let value: String
    public let isEndpoint: Bool

    public init(key: String, label: String, value: String, isEndpoint: Bool = false) {
        self.key = key
        self.label = label
        self.value = value
        self.isEndpoint = isEndpoint
    }
}

public struct PluginRuntimeSpec: Sendable, Codable, Equatable {
    public let args: [String]
    public let configModes: [String]
    public let templateFile: String?
    public let renderedFileExtension: String?
    public let templateVariables: [TemplateVariable]?
    public let logSink: LogSinkSpec
    public let gracefulShutdown: GracefulShutdownSpec?
    public let networkRecovery: NetworkRecoveryPolicy?
    public let logRedactPatterns: [String]?
    public let nonRetryableExitCodes: [Int]?
    public let nonRetryableLogPatterns: [String]?
    public let configPreview: [ConfigPreviewFieldSpec]?
}

public struct PluginProxySpec: Sendable, Codable, Equatable {
    public let protocols: [String]
    public let defaultHost: String
    public let supportsUDP: Bool?
    public let allowLANBinding: Bool?
}

public enum SignalSeverity: String, Sendable, Codable, Equatable {
    case ok
    case warning
    case error
}

public struct LogSignalRule: Sendable, Codable, Equatable {
    public let pattern: String
    public let badge: String
    public let severity: SignalSeverity

    public init(pattern: String, badge: String, severity: SignalSeverity) {
        self.pattern = pattern
        self.badge = badge
        self.severity = severity
    }
}

public struct PluginHealthSpec: Sendable, Codable, Equatable {
    public let probe: String
    public let readinessTimeoutSec: Int?
    public let logSignals: [LogSignalRule]?
}

public enum EndpointTransportKind: String, Sendable, Codable, Equatable {
    case loopbackHttp
    case unixHttp
    case loopbackOrUnixHttp
}

public struct PluginEndpointSpec: Sendable, Codable, Equatable {
    public let transport: EndpointTransportKind
    public let optional: Bool
}

public struct QueryBindingSpec: Sendable, Codable, Equatable {
    public let queryName: String
    public let inputKey: String
    public let required: Bool
    public let nonEmpty: Bool
}

public struct BodyBindingSpec: Sendable, Codable, Equatable {
    public let mode: String
    public let fields: [String: String]?
}

public enum OperationStatusOutcome: String, Sendable, Codable, Equatable {
    case ok
    case applied
    case pendingRestart
    case unsupported
    case rejected
}

public struct AcceptedStatusSpec: Sendable, Codable, Equatable {
    public let code: Int
    public let outcome: OperationStatusOutcome
    public let contentType: String?
}

public enum ProjectionValueType: String, Sendable, Codable, Equatable {
    case string
    case opaqueId
    case double
    case int
    case uint64
    case bool
    case array
    case stringArray
    case object
}

public struct ProjectionFieldSpec: Sendable, Codable, Equatable {
    public let key: String
    public let paths: [String]
    public let valueType: ProjectionValueType
    public let unit: String?
    public let required: Bool?
    public let itemProjection: [ProjectionFieldSpec]?
    public let objectProjection: [ProjectionFieldSpec]?

    public init(
        key: String,
        paths: [String],
        valueType: ProjectionValueType,
        unit: String? = nil,
        required: Bool? = nil,
        itemProjection: [ProjectionFieldSpec]? = nil,
        objectProjection: [ProjectionFieldSpec]? = nil
    ) {
        self.key = key
        self.paths = paths
        self.valueType = valueType
        self.unit = unit
        self.required = required
        self.itemProjection = itemProjection
        self.objectProjection = objectProjection
    }
}

public struct PluginOperationSpec: Sendable, Codable, Equatable {
    public let id: String
    public let endpointRef: String?
    public let effectClass: EffectClass
    public let supported: Bool
    public let autoSweep: Bool?
    public let unsupportedReason: String?
    public let method: String?
    public let pathTemplate: String?
    public let queryBindings: [QueryBindingSpec]?
    public let bodyBinding: BodyBindingSpec?
    public let acceptedStatuses: [AcceptedStatusSpec]?
    public let responseContentType: String?
    public let projection: [ProjectionFieldSpec]?
    public let timeoutMs: Int?
    public let maxResponseBytes: Int?
    public let reconcileOperation: String?
    public let requiresGroupConfirmation: Bool?
    public let matchScopeDescription: String?
    public let mayPersistExternalConfig: Bool?
}

public struct PluginManifest: Sendable, Codable, Equatable {
    public static let supportedSchemaVersion = 1

    public let schemaVersion: Int
    public let id: String
    public let name: String
    public let summary: String
    public let binary: PluginBinarySpec
    public let runtime: PluginRuntimeSpec
    public let proxy: PluginProxySpec
    public let health: PluginHealthSpec
    public let endpoints: [String: PluginEndpointSpec]?
    public let operations: [PluginOperationSpec]?
    public let requiresMutationAcceptance: Bool?

    public func operation(id: String) -> PluginOperationSpec? {
        operations?.first { $0.id == id }
    }

    public func passiveReadOperations(autoSweepOnly: Bool = false) -> [PluginOperationSpec] {
        (operations ?? []).filter { op in
            guard op.supported && op.effectClass == .passiveRead else { return false }
            if autoSweepOnly {
                return op.autoSweep != false
            }
            return true
        }
    }
}

public struct LoadedPlugin: Sendable, Equatable {
    public let manifest: PluginManifest
    public let source: PluginSourceKind
    public let directoryURL: URL
    public let manifestURL: URL
    public let manifestSHA256: String
    public let isTrusted: Bool
    public let trustedExecutable: String?

    public init(
        manifest: PluginManifest,
        source: PluginSourceKind,
        directoryURL: URL,
        manifestURL: URL,
        manifestSHA256: String,
        isTrusted: Bool,
        trustedExecutable: String?
    ) {
        self.manifest = manifest
        self.source = source
        self.directoryURL = directoryURL
        self.manifestURL = manifestURL
        self.manifestSHA256 = manifestSHA256
        self.isTrusted = isTrusted
        self.trustedExecutable = trustedExecutable
    }
}
