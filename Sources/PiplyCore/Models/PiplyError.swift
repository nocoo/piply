import Foundation

public enum PiplyErrorCode: String, Sendable, Codable, Equatable {
    case notFound = "NOT_FOUND"
    case runtimeError = "RUNTIME_ERROR"
    case indeterminate = "INDETERMINATE"
    case corruptData = "CORRUPT_DATA"
    case invalidArgs = "INVALID_ARGS"
    case ambiguousTarget = "AMBIGUOUS_TARGET"
    case capabilityUnsupported = "CAPABILITY_UNSUPPORTED"
    case socketPathTooLong = "SOCKET_PATH_TOO_LONG"
    case requestConflict = "REQUEST_CONFLICT"
    case unsupportedSchemaVersion = "UNSUPPORTED_SCHEMA_VERSION"
    case untrustedPlugin = "UNTRUSTED_PLUGIN"
    case forbiddenBind = "FORBIDDEN_BIND"
    case permissionDenied = "PERMISSION_DENIED"
    case identityUnverified = "IDENTITY_UNVERIFIED"
    case gracefulTimeout = "GRACEFUL_TIMEOUT"
    case portConflict = "PORT_CONFLICT"

    public var exitCode: Int32 {
        switch self {
        case .notFound, .runtimeError, .indeterminate, .corruptData:
            return 1
        case .invalidArgs, .ambiguousTarget, .capabilityUnsupported,
             .socketPathTooLong, .requestConflict, .unsupportedSchemaVersion:
            return 2
        case .untrustedPlugin, .forbiddenBind, .permissionDenied, .identityUnverified:
            return 3
        case .gracefulTimeout:
            return 4
        case .portConflict:
            return 5
        }
    }
}

public struct PiplyError: Error, Sendable, Codable, Equatable, CustomStringConvertible {
    public let code: PiplyErrorCode
    public let message: String
    public let details: [String: String]?

    public var exitCode: Int32 { code.exitCode }
    public var description: String { "[\(code.rawValue)] \(message)" }

    public init(code: PiplyErrorCode, message: String, details: [String: String]? = nil) {
        self.code = code
        self.message = message
        self.details = details
    }
}
