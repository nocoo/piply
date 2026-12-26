import Darwin
import Foundation

public struct LogTailSnapshot: Sendable, Codable, Equatable {
    public let lines: [String]
    public let nextOffset: UInt64
    public let truncatedByBytes: Bool
    public let latestSignal: LogSignalRule?
}

public enum LogSinkManager {
    public static let defaultMaxRotatedBytes: UInt64 = 10 * 1024 * 1024

    public static func rotateBeforeStart(
        logURL: URL,
        maxBytes: UInt64 = defaultMaxRotatedBytes
    ) throws {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let size = attrs[.size] as? UInt64,
              size > maxBytes else {
            return
        }
        let backup1 = URL(fileURLWithPath: logURL.path + ".1")
        let backup2 = URL(fileURLWithPath: logURL.path + ".2")
        if FileManager.default.fileExists(atPath: backup2.path) {
            try FileManager.default.removeItem(at: backup2)
        }
        if FileManager.default.fileExists(atPath: backup1.path) {
            try FileManager.default.moveItem(at: backup1, to: backup2)
        }
        try FileManager.default.moveItem(at: logURL, to: backup1)
    }

    public static func currentFileSize(at url: URL) -> UInt64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? UInt64 else {
            return 0
        }
        return size
    }

    public static func readTail(
        logURL: URL,
        maxLines: Int = 100,
        maxBytes: Int = 1_048_576,
        redactor: LogRedactor,
        minOffset: UInt64 = 0
    ) throws -> LogTailSnapshot {
        guard FileManager.default.fileExists(atPath: logURL.path) else {
            return LogTailSnapshot(lines: [], nextOffset: 0, truncatedByBytes: false, latestSignal: nil)
        }
        let handle = try FileHandle(forReadingFrom: logURL)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        let byteCap = UInt64(max(1, maxBytes))
        let capStart = fileSize > byteCap ? (fileSize - byteCap) : 0
        let effectiveStart = max(minOffset <= fileSize ? minOffset : 0, capStart)
        try handle.seek(toOffset: effectiveStart)
        let data = handle.readDataToEndOfFile()
        let rawText = String(bytes: data, encoding: .utf8) ?? ""
        let sanitized = redactor.redactAndSanitize(rawText)
        var lines = sanitized.components(separatedBy: "\n")
        if effectiveStart > minOffset && lines.count > 1 {
            lines.removeFirst()
        }
        if lines.last?.isEmpty == true {
            lines.removeLast()
        }
        let bounded = lines.count > maxLines ? Array(lines.suffix(maxLines)) : lines
        let signal = redactor.latestSignal(in: bounded)
        return LogTailSnapshot(
            lines: bounded,
            nextOffset: fileSize,
            truncatedByBytes: fileSize > byteCap,
            latestSignal: signal
        )
    }
}
