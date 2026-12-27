import Darwin
import Foundation

public struct LogTailSnapshot: Sendable, Codable, Equatable {
    public let lines: [String]
    public let nextOffset: UInt64
    public let fileInode: UInt64
    public let truncatedByBytes: Bool
    public let latestSignal: LogSignalRule?
}

public enum LogSinkManager {
    public static let defaultMaxRotatedBytes: UInt64 = 10 * 1024 * 1024

    /// Rotates and enforces total aggregate retained bytes across active log + single `.1` backup <= maxBytes.
    public static func rotateBeforeStart(
        logURL: URL,
        maxBytes: UInt64 = defaultMaxRotatedBytes
    ) throws {
        let backup1 = URL(fileURLWithPath: logURL.path + ".1")
        let backup2 = URL(fileURLWithPath: logURL.path + ".2")
        if FileManager.default.fileExists(atPath: backup2.path) {
            try? FileManager.default.removeItem(at: backup2)
        }
        let budget = max(1024, maxBytes)
        let activeSize = currentFileSize(at: logURL)
        let backupSize = currentFileSize(at: backup1)
        guard activeSize + backupSize > budget else { return }

        let halfBudget = max(512, budget / 2)
        if activeSize > 0 {
            let tailSlice = readLastBytes(url: logURL, limit: Int(halfBudget))
            try AtomicFileWriter.writePrivate(tailSlice, to: backup1)
            try? FileManager.default.removeItem(at: logURL)
        } else if backupSize > halfBudget {
            let trimmed = readLastBytes(url: backup1, limit: Int(halfBudget))
            try AtomicFileWriter.writePrivate(trimmed, to: backup1)
        }
    }

    /// Enforces aggregate retained byte cap on an actively written `O_APPEND` log without breaking open descriptors.
    public static func enforceRetentionCeiling(
        logURL: URL,
        maxBytes: UInt64 = defaultMaxRotatedBytes
    ) throws {
        let backup1 = URL(fileURLWithPath: logURL.path + ".1")
        let backup2 = URL(fileURLWithPath: logURL.path + ".2")
        if FileManager.default.fileExists(atPath: backup2.path) {
            try? FileManager.default.removeItem(at: backup2)
        }
        let budget = max(1024, maxBytes)
        let activeSize = currentFileSize(at: logURL)
        let backupSize = currentFileSize(at: backup1)
        guard activeSize + backupSize > budget else { return }

        let halfBudget = max(512, budget / 2)
        if activeSize > 0 {
            let tailSlice = readLastBytes(url: logURL, limit: Int(halfBudget))
            try AtomicFileWriter.writePrivate(tailSlice, to: backup1)
            _ = Darwin.truncate(logURL.path, 0)
        } else if backupSize > halfBudget {
            let trimmed = readLastBytes(url: backup1, limit: Int(halfBudget))
            try AtomicFileWriter.writePrivate(trimmed, to: backup1)
        }
    }

    public static func aggregateRetainedBytes(logURL: URL) -> UInt64 {
        let backup1 = URL(fileURLWithPath: logURL.path + ".1")
        let backup2 = URL(fileURLWithPath: logURL.path + ".2")
        return currentFileSize(at: logURL) + currentFileSize(at: backup1) + currentFileSize(at: backup2)
    }

    public static func currentFileSize(at url: URL) -> UInt64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return 0 }
        return info.st_size > 0 ? UInt64(info.st_size) : 0
    }

    public static func currentInode(at url: URL) -> UInt64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return 0 }
        return info.st_ino
    }

    public static func readTail(
        logURL: URL,
        maxLines: Int = 100,
        maxBytes: Int = 1_048_576,
        redactor: LogRedactor,
        minOffset: UInt64 = 0,
        expectedInode: UInt64? = nil
    ) throws -> LogTailSnapshot {
        guard FileManager.default.fileExists(atPath: logURL.path) else {
            return LogTailSnapshot(lines: [], nextOffset: 0, fileInode: 0, truncatedByBytes: false, latestSignal: nil)
        }
        let inode = currentInode(at: logURL)
        let (effectiveStart, effectiveMin, fileSize, byteCap, data) = try autoreleasepool {
            let handle = try FileHandle(forReadingFrom: logURL)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            let cap = UInt64(max(1, maxBytes))
            let rotated = expectedInode != nil && expectedInode != inode
            let minOff: UInt64 = (rotated || minOffset > size) ? 0 : minOffset
            let capStart = size > cap ? (size - cap) : 0
            let start = max(minOff, capStart)
            let toRead = Int(min(cap, size - start))
            try handle.seek(toOffset: start)
            let chunk = toRead > 0 ? ((try handle.read(upToCount: toRead)) ?? Data()) : Data()
            return (start, minOff, size, cap, chunk)
        }
        let nextOff = effectiveStart + UInt64(data.count)
        let rawText = decodeUTF8Safe(data)
        let sanitized = redactor.redactAndSanitize(rawText)
        var lines = sanitized.components(separatedBy: "\n")
        if effectiveStart > effectiveMin && lines.count > 1 {
            lines.removeFirst()
        }
        if lines.last?.isEmpty == true {
            lines.removeLast()
        }
        let bounded = lines.count > maxLines ? Array(lines.suffix(maxLines)) : lines
        let signal = redactor.latestSignal(in: bounded)
        return LogTailSnapshot(
            lines: bounded,
            nextOffset: nextOff,
            fileInode: inode,
            truncatedByBytes: fileSize > byteCap,
            latestSignal: signal
        )
    }

    private static func readLastBytes(url: URL, limit: Int) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(limit) ? (size - UInt64(limit)) : 0
        try? handle.seek(toOffset: start)
        return (try? handle.read(upToCount: limit)) ?? Data()
    }

    /// Trims split leading UTF-8 continuation bytes so slicing mid-codepoint never yields empty output.
    private static func decodeUTF8Safe(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        var bytes = [UInt8](data)
        var dropped = 0
        while !bytes.isEmpty && dropped < 3 && (bytes[0] & 0xC0) == 0x80 {
            bytes.removeFirst()
            dropped += 1
        }
        if let str = String(bytes: bytes, encoding: .utf8) {
            return str
        }
        var endDrop = 0
        while !bytes.isEmpty && endDrop < 3 {
            bytes.removeLast()
            endDrop += 1
            if let str = String(bytes: bytes, encoding: .utf8) {
                return str
            }
        }
        return String(bytes: bytes.map { $0 < 0x80 ? $0 : 0x3F }, encoding: .utf8) ?? ""
    }
}
