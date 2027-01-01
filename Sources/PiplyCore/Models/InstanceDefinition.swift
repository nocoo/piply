import Foundation

public struct HostPort: Sendable, Codable, Equatable, Hashable {
    public var host: String
    public var port: Int

    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    public var displayString: String {
        if host.contains(":") && !host.hasPrefix("[") {
            return "[\(host)]:\(port)"
        }
        return "\(host):\(port)"
    }

    public var isLoopback: Bool {
        let normalized = host.lowercased()
        return normalized == "127.0.0.1"
            || normalized == "::1"
            || normalized == "[::1]"
            || normalized == "localhost"
    }

    public func validate() throws {
        guard !host.isEmpty, !host.contains("\0"), !host.contains("\n"), !host.contains("\r") else {
            throw PiplyError(code: .invalidArgs, message: "Invalid host '\(host)'.")
        }
        guard (1...65535).contains(port) else {
            throw PiplyError(code: .invalidArgs, message: "Port \(port) must be in 1...65535.")
        }
    }

    public static func parse(_ raw: String) throws -> HostPort {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PiplyError(code: .invalidArgs, message: "Endpoint cannot be empty.")
        }
        if trimmed.hasPrefix("[") {
            guard let closeIdx = trimmed.firstIndex(of: "]") else {
                throw PiplyError(code: .invalidArgs, message: "Invalid IPv6 endpoint '\(raw)'.")
            }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            let after = trimmed[trimmed.index(after: closeIdx)...]
            guard after.hasPrefix(":"), let port = Int(after.dropFirst()) else {
                throw PiplyError(code: .invalidArgs, message: "Invalid IPv6 port in '\(raw)'.")
            }
            let endpoint = HostPort(host: host, port: port)
            try endpoint.validate()
            return endpoint
        }
        guard let colon = trimmed.lastIndex(of: ":") else {
            throw PiplyError(code: .invalidArgs, message: "Endpoint '\(raw)' must be host:port.")
        }
        let host = String(trimmed[..<colon])
        guard let port = Int(trimmed[trimmed.index(after: colon)...]) else {
            throw PiplyError(code: .invalidArgs, message: "Invalid port in '\(raw)'.")
        }
        let endpoint = HostPort(host: host, port: port)
        try endpoint.validate()
        return endpoint
    }
}

public enum LocalEndpoint: Sendable, Codable, Equatable, Hashable {
    case loopbackTCP(HostPort)
    case unixSocket(String)

    public func validate() throws {
        switch self {
        case let .loopbackTCP(hostPort):
            try hostPort.validate()
            guard hostPort.isLoopback else {
                throw PiplyError(
                    code: .forbiddenBind,
                    message: "Local control/metrics endpoint '\(hostPort.displayString)' must use loopback."
                )
            }
        case let .unixSocket(path):
            guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("\n") else {
                throw PiplyError(code: .invalidArgs, message: "Unix endpoint path must be absolute: '\(path)'.")
            }
            guard path.utf8.count <= 103 else {
                throw PiplyError(
                    code: .socketPathTooLong,
                    message: "Unix socket path exceeds 103 UTF-8 bytes: '\(path)'."
                )
            }
        }
    }

    public static func parse(_ raw: String) throws -> LocalEndpoint {
        if raw.hasPrefix("unix:") {
            let path = String(raw.dropFirst(5))
            let endpoint = LocalEndpoint.unixSocket(path)
            try endpoint.validate()
            return endpoint
        }
        let hostPort = try HostPort.parse(raw)
        let endpoint = LocalEndpoint.loopbackTCP(hostPort)
        try endpoint.validate()
        return endpoint
    }
}

public enum BindPolicy: String, Sendable, Codable, Equatable {
    case loopbackOnly
    case reviewedCustom
}

public enum DesiredState: String, Sendable, Codable, Equatable {
    case stopped
    case running
}

public enum ObservedState: String, Sendable, Codable, Equatable {
    case stopped
    case starting
    case running
    case stopping
    case portConflict
    case ambiguous
    case backoff
}

public struct ExternalConfigSource: Sendable, Codable, Equatable {
    public var path: String

    public init(path: String) {
        self.path = path
    }
}

public struct TemplateConfigSource: Sendable, Codable, Equatable {
    public var variables: [String: String]

    public init(variables: [String: String]) {
        self.variables = variables
    }
}

public enum ConfigSource: Sendable, Codable, Equatable {
    case externalConfig(ExternalConfigSource)
    case template(TemplateConfigSource)
    case none(arguments: [String: String])

    public var modeKey: String {
        switch self {
        case .externalConfig: return "externalConfig"
        case .template: return "template"
        case .none: return "none"
        }
    }
}

public struct HealthCheckConfig: Sendable, Codable, Equatable {
    public var enabled: Bool
    public var target: HostPort
    public var httpPath: String?
    public var intervalSec: Int
    public var timeoutMs: Int
    public var failureThreshold: Int

    public init(
        enabled: Bool = true,
        target: HostPort,
        httpPath: String? = nil,
        intervalSec: Int = 60,
        timeoutMs: Int = 5000,
        failureThreshold: Int = 3
    ) {
        self.enabled = enabled
        self.target = target
        self.httpPath = httpPath
        self.intervalSec = intervalSec
        self.timeoutMs = timeoutMs
        self.failureThreshold = failureThreshold
    }

    public func validate() throws {
        try target.validate()
        if let path = httpPath {
            guard path.hasPrefix("/"),
                  !path.contains("\r"),
                  !path.contains("\n"),
                  !path.contains(" "),
                  !path.contains("\0") else {
                throw PiplyError(
                    code: .invalidArgs,
                    message: "Health check HTTP path '\(path)' must start with '/' and contain no whitespace."
                )
            }
        }
        guard (5...3600).contains(intervalSec) else {
            throw PiplyError(code: .invalidArgs, message: "Health check intervalSec must be in 5...3600.")
        }
        guard (500...60_000).contains(timeoutMs) else {
            throw PiplyError(code: .invalidArgs, message: "Health check timeoutMs must be in 500...60000.")
        }
        guard (1...20).contains(failureThreshold) else {
            throw PiplyError(code: .invalidArgs, message: "Health check failureThreshold must be in 1...20.")
        }
    }
}

public struct InstanceDefinition: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var rowUid: String?
    public var rowVersion: Int?
    public var name: String
    public var pluginId: String
    public var configSource: ConfigSource
    public var socksEndpoint: HostPort
    public var metricsEndpoint: HostPort?
    public var controlEndpoint: LocalEndpoint?
    public var bindPolicy: BindPolicy
    public var autoStart: Bool
    public var desiredState: DesiredState
    public var executableOverride: String?
    public var healthCheck: HealthCheckConfig?

    public init(
        id: String,
        name: String,
        pluginId: String,
        configSource: ConfigSource,
        socksEndpoint: HostPort,
        metricsEndpoint: HostPort? = nil,
        controlEndpoint: LocalEndpoint? = nil,
        bindPolicy: BindPolicy = .loopbackOnly,
        autoStart: Bool = false,
        desiredState: DesiredState = .stopped,
        executableOverride: String? = nil,
        rowUid: String? = nil,
        rowVersion: Int? = nil,
        healthCheck: HealthCheckConfig? = nil
    ) {
        self.id = id
        self.rowUid = rowUid
        self.rowVersion = rowVersion
        self.name = name
        self.pluginId = pluginId
        self.configSource = configSource
        self.socksEndpoint = socksEndpoint
        self.metricsEndpoint = metricsEndpoint
        self.controlEndpoint = controlEndpoint
        self.bindPolicy = bindPolicy
        self.autoStart = autoStart
        self.desiredState = desiredState
        self.executableOverride = executableOverride
        self.healthCheck = healthCheck
    }

    public mutating func stampRowIdentity(preserving existing: InstanceDefinition?) {
        if let uid = existing?.rowUid {
            rowUid = uid
        } else {
            rowUid = UUID().uuidString.lowercased()
        }
        if let ver = existing?.rowVersion {
            rowVersion = ver + 1
        } else {
            rowVersion = 1
        }
    }

    public func matchesLaunchContract(_ other: InstanceDefinition) -> Bool {
        id == other.id
            && rowUid == other.rowUid
            && rowVersion == other.rowVersion
            && pluginId == other.pluginId
            && configSource == other.configSource
            && socksEndpoint == other.socksEndpoint
            && metricsEndpoint == other.metricsEndpoint
            && controlEndpoint == other.controlEndpoint
            && bindPolicy == other.bindPolicy
            && executableOverride == other.executableOverride
    }

    public func validate() throws {
        try Self.validateIdentifier(id, label: "instance id")
        try Self.validateIdentifier(pluginId, label: "plugin id")
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PiplyError(code: .invalidArgs, message: "Instance name cannot be empty.")
        }
        try socksEndpoint.validate()
        if bindPolicy == .loopbackOnly && !socksEndpoint.isLoopback {
            throw PiplyError(
                code: .forbiddenBind,
                message: "Instance '\(id)' declares loopbackOnly but socksEndpoint is '\(socksEndpoint.displayString)'."
            )
        }
        if let metricsEndpoint {
            try metricsEndpoint.validate()
            guard metricsEndpoint.isLoopback else {
                throw PiplyError(
                    code: .forbiddenBind,
                    message: "Metrics endpoint '\(metricsEndpoint.displayString)' must use loopback."
                )
            }
        }
        if let controlEndpoint {
            try controlEndpoint.validate()
        }
        if let healthCheck {
            try healthCheck.validate()
        }
        if case let .externalConfig(ext) = configSource {
            guard ext.path.hasPrefix("/"), !ext.path.contains("\0") else {
                throw PiplyError(code: .invalidArgs, message: "External config path must be absolute.")
            }
        }
    }

    public static func validateIdentifier(_ value: String, label: String) throws {
        guard !value.isEmpty, value.count <= 48 else {
            throw PiplyError(code: .invalidArgs, message: "Invalid \(label) '\(value)'.")
        }
        let pattern = #"^[a-z0-9][a-z0-9-]*$"#
        guard value.range(of: pattern, options: .regularExpression) != nil else {
            throw PiplyError(
                code: .invalidArgs,
                message: "Invalid \(label) '\(value)': must match ^[a-z0-9][a-z0-9-]*$."
            )
        }
    }
}

public struct InstanceRegistryFile: Sendable, Codable, Equatable {
    public static let supportedSchemaVersion = 1

    public var schemaVersion: Int
    public var revision: Int
    public var instances: [InstanceDefinition]

    public init(
        schemaVersion: Int = InstanceRegistryFile.supportedSchemaVersion,
        revision: Int = 1,
        instances: [InstanceDefinition] = []
    ) {
        self.schemaVersion = schemaVersion
        self.revision = revision
        self.instances = instances
    }
}

public struct PluginTrustEntry: Sendable, Codable, Equatable {
    public var pluginId: String
    public var manifestSHA256: String
    public var resolvedExecutable: String
    public var trustedAtEpochSec: Double

    public init(
        pluginId: String,
        manifestSHA256: String,
        resolvedExecutable: String,
        trustedAtEpochSec: Double
    ) {
        self.pluginId = pluginId
        self.manifestSHA256 = manifestSHA256
        self.resolvedExecutable = resolvedExecutable
        self.trustedAtEpochSec = trustedAtEpochSec
    }
}

public struct TrustRegistryFile: Sendable, Codable, Equatable {
    public static let supportedSchemaVersion = 1

    public var schemaVersion: Int
    public var entries: [String: PluginTrustEntry]

    public init(
        schemaVersion: Int = TrustRegistryFile.supportedSchemaVersion,
        entries: [String: PluginTrustEntry] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.entries = entries
    }
}
