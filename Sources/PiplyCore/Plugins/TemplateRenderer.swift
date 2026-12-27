import Foundation

public enum TemplateRenderer {
    private static let placeholderRegex = try? NSRegularExpression(pattern: #"\{\{([a-zA-Z0-9_]+)\}\}"#)

    public static func render(
        template: String,
        definitions: [TemplateVariable],
        values: [String: String]
    ) throws -> String {
        var defMap: [String: TemplateVariable] = [:]
        for def in definitions {
            if defMap[def.name] != nil {
                throw PiplyError(code: .invalidArgs, message: "Duplicate template variable definition '\(def.name)'.")
            }
            defMap[def.name] = def
        }
        let resolved = try resolveVariables(definitions: definitions, values: values)
        return try substituteSinglePass(in: template) { name in
            guard defMap[name] != nil, let val = resolved[name] else {
                throw PiplyError(code: .invalidArgs, message: "Unknown template placeholder '{{\(name)}}'.")
            }
            return val
        }
    }

    public static func substituteArgs(
        args: [String],
        variables: [String: String]
    ) throws -> [String] {
        try args.map { arg in
            try substituteSinglePass(in: arg) { name in
                guard let value = variables[name] else {
                    throw PiplyError(code: .invalidArgs, message: "Missing argument placeholder '{{\(name)}}'.")
                }
                guard !value.contains("\0"), !value.contains("\n"), !value.contains("\r") else {
                    throw PiplyError(code: .invalidArgs, message: "Argument '{{\(name)}}' contains forbidden bytes.")
                }
                return value
            }
        }
    }

    public static func validateVariable(_ value: String, definition: TemplateVariable) throws {
        try validateValue(value, for: definition)
    }

    /// Merges UI editor changes with existing instance variables: untouched keys keep their exact presence
    /// and value (including explicit `""`), and required variables validate against `explicit ?? defaultValue`.
    public static func mergeAndValidateEditorVariables(
        definitions: [TemplateVariable],
        existing: [String: String],
        editedValues: [String: String],
        editedNames: Set<String>
    ) throws -> [String: String] {
        var result = existing
        for def in definitions {
            if !editedNames.contains(def.name) {
                let effective = result[def.name] ?? def.defaultValue
                if let effective {
                    try validateValue(effective, for: def)
                } else if def.required == true {
                    throw PiplyError(code: .invalidArgs, message: "Required parameter '\(def.name)' is missing.")
                }
                continue
            }
            let raw = editedValues[def.name] ?? ""
            let candidate = def.type == .string ? raw : raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.isEmpty {
                result.removeValue(forKey: def.name)
                if let fallback = def.defaultValue {
                    try validateValue(fallback, for: def)
                } else if def.required == true {
                    throw PiplyError(code: .invalidArgs, message: "Required parameter '\(def.name)' is missing.")
                }
            } else {
                try validateValue(candidate, for: def)
                result[def.name] = candidate
            }
        }
        return result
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

    /// Replaces placeholders in original index ranges in a single pass so substituted text is never re-parsed.
    private static func substituteSinglePass(
        in text: String,
        resolve: (String) throws -> String
    ) throws -> String {
        guard let regex = placeholderRegex else { return text }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: fullRange)
        if matches.isEmpty { return text }

        var output = ""
        output.reserveCapacity(text.count)
        var cursor = text.startIndex
        for match in matches {
            guard let tokenRange = Range(match.range, in: text),
                  let nameRange = Range(match.range(at: 1), in: text) else {
                continue
            }
            output.append(contentsOf: text[cursor..<tokenRange.lowerBound])
            let name = String(text[nameRange])
            output.append(try resolve(name))
            cursor = tokenRange.upperBound
        }
        output.append(contentsOf: text[cursor..<text.endIndex])
        return output
    }

    private static func validateValue(_ value: String, for def: TemplateVariable) throws {
        guard !value.contains("\0"), !value.contains("\n"), !value.contains("\r") else {
            throw PiplyError(
                code: .invalidArgs,
                message: "Template variable '\(def.name)' contains forbidden newline or NUL character."
            )
        }
        if value.isEmpty {
            if def.required == true {
                throw PiplyError(code: .invalidArgs, message: "Required template variable '\(def.name)' is empty.")
            }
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
