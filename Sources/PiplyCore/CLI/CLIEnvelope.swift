import Foundation

public struct CLIExecutionResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public struct CLIErrorPayload: Sendable, Codable, Equatable {
    public let code: String
    public let message: String
}

/// Machine-readable 5-key envelope: always encodes `ok`, `command`, `generatedAt`, `data`, and `error` (null when absent).
public struct CLIEnvelope<T: Encodable & Sendable>: Sendable, Encodable {
    public let ok: Bool
    public let command: String
    public let generatedAt: String
    public let data: T?
    public let error: CLIErrorPayload?

    private enum CodingKeys: String, CodingKey {
        case ok
        case command
        case generatedAt
        case data
        case error
    }

    public init(ok: Bool, command: String, data: T?, error: CLIErrorPayload? = nil) {
        self.ok = ok
        self.command = command
        self.generatedAt = ISO8601DateFormatter().string(from: Date())
        self.data = data
        self.error = error
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ok, forKey: .ok)
        try container.encode(command, forKey: .command)
        try container.encode(generatedAt, forKey: .generatedAt)
        if let data {
            try container.encode(data, forKey: .data)
        } else {
            try container.encodeNil(forKey: .data)
        }
        if let error {
            try container.encode(error, forKey: .error)
        } else {
            try container.encodeNil(forKey: .error)
        }
    }
}

public struct ParsedCLIArgs: Sendable, Equatable {
    public var jsonOutput = false
    public var quiet = false
    public var configDir: String?
    public var requestId: String?
    public var showVersion = false
    public var showHelp = false
    public var showSkill = false
    public var positionals: [String] = []
    public var flags: [String: [String]] = [:]
    public var boolFlags: Set<String> = []
    public var commandTokenIndex: Int?
    public var routingTokenIndices: Set<Int> = []

    public func singleValue(_ name: String) -> String? {
        flags[name]?.last
    }

    public func allValues(_ name: String) -> [String] {
        flags[name] ?? []
    }

    public func hasFlag(_ name: String) -> Bool {
        boolFlags.contains(name)
    }

    public func parsePositiveIntFlag(_ name: String, min: Int = 1, max: Int = 3600) throws -> Int? {
        guard let raw = singleValue(name) else { return nil }
        guard let val = Int(raw), val >= min, val <= max else {
            throw PiplyError(code: .invalidArgs, message: "Flag '\(name)' requires an integer in \(min)...\(max).")
        }
        return val
    }

    public func validateGrammar(
        allowedValueFlags: Set<String> = [],
        allowedBoolFlags: Set<String> = [],
        minPositionals: Int = 1,
        maxPositionals: Int? = nil
    ) throws {
        for flag in flags.keys.sorted() where !allowedValueFlags.contains(flag) {
            throw PiplyError(code: .invalidArgs, message: "Flag '\(flag)' is not valid for this command.")
        }
        for flag in boolFlags.sorted() where !allowedBoolFlags.contains(flag) {
            throw PiplyError(code: .invalidArgs, message: "Flag '\(flag)' is not valid for this command.")
        }
        if positionals.count < minPositionals {
            throw PiplyError(code: .invalidArgs, message: "Missing required positional argument.")
        }
        if let maxPositionals, positionals.count > maxPositionals {
            let extra = positionals[maxPositionals]
            throw PiplyError(code: .invalidArgs, message: "Unexpected extra positional argument '\(extra)'.")
        }
    }

    public func validateSingleOrAllTarget(idIndex: Int = 1) throws {
        let hasAll = hasFlag("--all")
        let hasId = positionals.count > idIndex
        if hasAll && hasId {
            throw PiplyError(code: .invalidArgs, message: "Cannot combine an explicit instance ID with --all.")
        }
        if !hasAll && !hasId {
            throw PiplyError(code: .invalidArgs, message: "Specify either <instance-id> or --all.")
        }
    }
}

/// Single parsed classifier shared by CLIRouter and ControlSocketServer so preceding global flags never bypass guards.
public enum CLICommandClassifier {
    private static let mutatingTopLevel: Set<String> = [
        "start", "stop", "restart", "add", "set", "rm", "switch", "cut-flows"
    ]

    public static func isMutating(command: String, parsed: ParsedCLIArgs) -> Bool {
        if mutatingTopLevel.contains(command) { return true }
        let sub = parsed.positionals.count > 1 ? parsed.positionals[1] : ""
        if command == "plugin" && sub == "trust" { return true }
        if command == "config" && sub == "set" { return true }
        return false
    }

    public static func isMutatingRPC(command: String, arguments: [String]) -> Bool {
        if mutatingTopLevel.contains(command) { return true }
        if let parsed = try? CLIArgParser.parse([command] + arguments) {
            return isMutating(command: command, parsed: parsed)
        }
        return command == "plugin" || command == "config"
    }
}

public enum CLIArgParser {
    private static let valueTakingFlags: Set<String> = [
        "--config-dir", "--request-id", "--timeout", "--id", "--plugin", "--config-mode",
        "--name", "--config-file", "--var", "--arg", "--socks", "--metrics", "--control",
        "--bind-policy", "--executable", "--connect-target", "--http-path", "--echo-target",
        "-n", "--lines", "--tail", "--instance", "--max-events",
        "--health-target", "--health-http-path", "--health-interval", "--health-timeout", "--health-failures"
    ]

    private static let allowedBoolFlags: Set<String> = [
        "--json", "--quiet", "-q", "--version", "--help", "-h", "--skill",
        "--all", "--raw", "--yes", "-f", "--follow", "--auto-start", "--headless-owner",
        "--wait-probe", "--disable-health-check"
    ]

    public static func parse(_ args: [String]) throws -> ParsedCLIArgs {
        var out = ParsedCLIArgs()
        var idx = 0
        while idx < args.count {
            let token = args[idx]
            if valueTakingFlags.contains(token) {
                guard idx + 1 < args.count else {
                    throw PiplyError(code: .invalidArgs, message: "Missing value for flag '\(token)'.")
                }
                let nextVal = args[idx + 1]
                if valueTakingFlags.contains(nextVal) || allowedBoolFlags.contains(nextVal) {
                    throw PiplyError(code: .invalidArgs, message: "Missing value for flag '\(token)'.")
                }
                if token == "--config-dir" || token == "--request-id" {
                    out.routingTokenIndices.insert(idx)
                    out.routingTokenIndices.insert(idx + 1)
                }
                idx += 1
                storeFlagValue(token: token, value: nextVal, into: &out)
            } else {
                try storeToken(token, at: idx, into: &out)
            }
            idx += 1
        }
        return out
    }

    private static func storeFlagValue(token: String, value: String, into out: inout ParsedCLIArgs) {
        if token == "--config-dir" {
            out.configDir = value
        } else if token == "--request-id" {
            out.requestId = value
        } else {
            out.flags[token, default: []].append(value)
        }
    }

    private static func storeToken(_ token: String, at index: Int, into out: inout ParsedCLIArgs) throws {
        switch token {
        case "--json": out.jsonOutput = true
        case "--quiet", "-q": out.quiet = true
        case "--version": out.showVersion = true
        case "--help", "-h": out.showHelp = true
        case "--skill": out.showSkill = true
        default:
            if token.hasPrefix("-") {
                guard allowedBoolFlags.contains(token) else {
                    throw PiplyError(code: .invalidArgs, message: "Unknown flag '\(token)'.")
                }
                out.boolFlags.insert(token)
            } else {
                if out.positionals.isEmpty {
                    out.commandTokenIndex = index
                }
                out.positionals.append(token)
            }
        }
    }
}

public enum CLIFormatter {
    public static func successJSON<T: Encodable & Sendable>(command: String, data: T) -> CLIExecutionResult {
        let env = CLIEnvelope(ok: true, command: command, data: data)
        return CLIExecutionResult(exitCode: 0, stdout: encodeJSON(env) + "\n")
    }

    public static func errorResult(command: String, error: PiplyError, jsonOutput: Bool) -> CLIExecutionResult {
        if jsonOutput {
            let payload = CLIErrorPayload(code: error.code.rawValue, message: error.message)
            let env = CLIEnvelope<JSONValue>(ok: false, command: command, data: nil, error: payload)
            return CLIExecutionResult(exitCode: error.exitCode, stdout: encodeJSON(env) + "\n")
        }
        let msg = "[\(error.code.rawValue)] \(error.message)\n"
        return CLIExecutionResult(exitCode: error.exitCode, stdout: "", stderr: msg)
    }

    public static func encodeJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value),
              let text = String(bytes: data, encoding: .utf8) else {
            return "{\"ok\":false,\"command\":\"cli\",\"generatedAt\":\"\",\"data\":null,\"error\":null}"
        }
        return text
    }
}
