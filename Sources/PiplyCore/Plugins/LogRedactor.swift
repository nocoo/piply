import Foundation

public struct LogRedactor: Sendable {
    private let patternStrings: [String]
    public let signals: [LogSignalRule]

    public init(patterns: [String], signals: [LogSignalRule] = []) {
        self.patternStrings = patterns
        self.signals = signals
    }

    public func redactAndSanitize(_ text: String) -> String {
        var result = stripControlSequences(text)
        for pattern in patternStrings {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
                continue
            }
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
        for line in lines.reversed() {
            for rule in signals {
                if let regex = try? NSRegularExpression(pattern: rule.pattern),
                   regex.firstMatch(in: line, range: NSRange(line.startIndex..<line.endIndex, in: line)) != nil {
                    return rule
                }
            }
        }
        return nil
    }

    private func stripControlSequences(_ text: String) -> String {
        guard let ansi = try? NSRegularExpression(pattern: #"\u{001B}\[[0-9;?]*[ -/]*[@-~]"#) else {
            return text
        }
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
