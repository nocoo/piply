import Foundation

public enum TemplateRenderer {
    public static func render(
        template: String,
        definitions: [TemplateVariable],
        values: [String: String]
    ) throws -> String {
        let defMap = Dictionary(uniqueKeysWithValues: definitions.map { ($0.name, $0) })
        let resolved = try resolveVariables(definitions: definitions, values: values)
        return try substitutePlaceholders(template: template, defMap: defMap, resolved: resolved)
    }

    public static func substituteArgs(
        args: [String],
        variables: [String: String]
    ) throws -> [String] {
        try args.map { arg in
            var output = arg
            let matches = findPlaceholders(in: arg)
            for name in matches {
                guard let value = variables[name] else {
                    throw PiplyError(code: .invalidArgs, message: "Missing argument placeholder '{{\(name)}}'.")
                }
                guard !value.contains("\0"), !value.contains("\n"), !value.contains("\r") else {
                    throw PiplyError(code: .invalidArgs, message: "Argument '{{\(name)}}' contains forbidden bytes.")
                }
                output = output.replacingOccurrences(of: "{{\(name)}}", with: value)
            }
            return output
        }
    }

    private static func resolveVariables(
        definitions: [TemplateVariable],
        values: [String: String]
    ) throws -> [String: String] {
        var resolved: [String: String] = [:]
        for def in definitions {
            let raw = values[def.name] ?? def.defaultValue
            guard let raw else {
                if def.required == true {
                    throw PiplyError(code: .invalidArgs, message: "Missing required template variable '\(def.name)'.")
                }
                resolved[def.name] = ""
                continue
            }
            try validateValue(raw, for: def)
            resolved[def.name] = try escapeValue(raw, mode: def.escape ?? .none, name: def.name)
        }
        return resolved
    }

    private static func substitutePlaceholders(
        template: String,
        defMap: [String: TemplateVariable],
        resolved: [String: String]
    ) throws -> String {
        let placeholders = findPlaceholders(in: template)
        var output = template
        for name in Set(placeholders) {
            guard defMap[name] != nil, let val = resolved[name] else {
                throw PiplyError(code: .invalidArgs, message: "Unknown template placeholder '{{\(name)}}'.")
            }
            output = output.replacingOccurrences(of: "{{\(name)}}", with: val)
        }
        return output
    }

    private static func findPlaceholders(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\{\{([a-zA-Z0-9_]+)\}\}"#) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let swiftRange = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[swiftRange])
        }
    }

    private static func validateValue(_ value: String, for def: TemplateVariable) throws {
        guard !value.contains("\0"), !value.contains("\n"), !value.contains("\r") else {
            throw PiplyError(
                code: .invalidArgs,
                message: "Template variable '\(def.name)' contains forbidden newline or NUL character."
            )
        }
        if value.isEmpty && def.required != true {
            return
        }
        try validateTypedValue(value, type: def.type, name: def.name)
    }

    private static func validateTypedValue(_ value: String, type: TemplateVarType, name: String) throws {
        switch type {
        case .string:
            break
        case .int:
            guard Int(value) != nil else {
                throw PiplyError(code: .invalidArgs, message: "Variable '\(name)' must be an integer.")
            }
        case .bool:
            guard value == "true" || value == "false" else {
                throw PiplyError(code: .invalidArgs, message: "Variable '\(name)' must be true or false.")
            }
        case .port:
            guard let port = Int(value), (1...65535).contains(port) else {
                throw PiplyError(code: .invalidArgs, message: "Variable '\(name)' must be a valid port.")
            }
        case .host:
            guard !value.contains(" "), !value.contains("\t") else {
                throw PiplyError(code: .invalidArgs, message: "Variable '\(name)' must be a valid host.")
            }
        case .hostPort:
            _ = try HostPort.parse(value)
        }
    }

    private static func escapeValue(_ value: String, mode: TemplateEscape, name: String) throws -> String {
        switch mode {
        case .none:
            return value
        case .tomlString, .yamlString, .jsonString:
            var out = ""
            out.reserveCapacity(value.count)
            for scalar in value.unicodeScalars {
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    throw PiplyError(
                        code: .invalidArgs,
                        message: "Template variable '\(name)' contains control character."
                    )
                }
                switch scalar {
                case "\\": out.append("\\\\")
                case "\"": out.append("\\\"")
                default: out.unicodeScalars.append(scalar)
                }
            }
            return out
        }
    }
}
