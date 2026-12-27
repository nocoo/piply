import Foundation

public final class LogRedactor: @unchecked Sendable {
    private static let ansiRegex = try? NSRegularExpression(pattern: #"\u{001B}\[[0-9;?]*[ -/]*[@-~]"#)

    private let compiledPatterns: [NSRegularExpression]
    private let compiledSignals: [(rule: LogSignalRule, regex: NSRegularExpression)]
    public let signals: [LogSignalRule]

    public init(patterns: [String], signals: [LogSignalRule] = []) {
        self.signals = signals
        self.compiledPatterns = patterns.compactMap { try? NSRegularExpression(pattern: $0, options: []) }
        self.compiledSignals = signals.compactMap { rule in
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: []) else { return nil }
            return (rule, regex)
        }
    }

    public func redactAndSanitize(_ text: String) -> String {
        var result = stripControlSequences(text)
        for regex in compiledPatterns {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "[REDACTED]"
            )
        }
        return escapeControlCharacters(result)
    }

    public func latestSignal(in lines: [String]) -> LogSignalRule? {
        guard !compiledSignals.isEmpty else { return nil }
        for line in lines.reversed() {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            for entry in compiledSignals where entry.regex.firstMatch(in: line, range: range) != nil {
                return entry.rule
            }
        }
        return nil
    }

    private func stripControlSequences(_ text: String) -> String {
        guard let ansi = Self.ansiRegex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return ansi.stringByReplacingMatches(in: text, range: range, withTemplate: "")
    }

    private func escapeControlCharacters(_ text: String) -> String {
        var out = String()
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\t" {
                out.unicodeScalars.append(scalar)
            } else if scalar == "\r" {
                continue
            } else if scalar.value < 0x20 || scalar.value == 0x7F {
                out.append(String(format: "\\x%02X", scalar.value))
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}
