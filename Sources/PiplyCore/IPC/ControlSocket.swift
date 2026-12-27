import Darwin
import Foundation

public enum ControlRPCStatus: String, Sendable, Codable, Equatable {
    case completed
    case pending
    case conflict
}

public struct ControlRPCRequest: Sendable, Codable, Equatable {
    public static let currentProtocolVersion = 1

    public let protocolVersion: Int
    public let requestId: String
    public let command: String
    public let arguments: [String]
    public let explicitRequestId: Bool?

    public init(
        protocolVersion: Int = currentProtocolVersion,
        requestId: String = UUID().uuidString.lowercased(),
        command: String,
        arguments: [String],
        explicitRequestId: Bool? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.requestId = requestId
        self.command = command
        self.arguments = arguments
        self.explicitRequestId = explicitRequestId
    }
}

public struct ControlRPCResponse: Sendable, Codable, Equatable {
    public let protocolVersion: Int
    public let requestId: String
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let status: ControlRPCStatus

    public init(
        protocolVersion: Int = ControlRPCRequest.currentProtocolVersion,
        requestId: String,
        exitCode: Int32,
        stdout: String,
        stderr: String,
        status: ControlRPCStatus
    ) {
        self.protocolVersion = protocolVersion
        self.requestId = requestId
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.status = status
    }
}

public enum ControlSocketSendFailure: Error, Sendable, Equatable {
    case unavailable(String)
    case indeterminate(String)
}

public enum ControlSocketFraming {
    public static let maxPayloadBytes = 512 * 1024

    public static func encodeFrame<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(value)
        guard data.count <= maxPayloadBytes else {
            throw PiplyError(code: .runtimeError, message: "IPC frame exceeds 512 KiB limit.")
        }
        data.append(0x0A)
        return data
    }

    /// Reads an NDJSON IPC frame with O(N) newline scanning and exact delimiter-offset cap enforcement.
    public static func readFrame(fd: Int32, deadline: Date) throws -> Data {
        var buffer = Data()
        var scanOffset = 0
        while true {
            if scanOffset < buffer.count,
               let newline = buffer[scanOffset...].firstIndex(of: 0x0A) {
                guard newline <= maxPayloadBytes else {
                    throw PiplyError(code: .runtimeError, message: "IPC frame exceeded 512 KiB cap.")
                }
                return Data(buffer[..<newline])
            }
            if buffer.count > maxPayloadBytes {
                throw PiplyError(code: .runtimeError, message: "IPC frame exceeded 512 KiB cap.")
            }
            scanOffset = buffer.count
            let chunk = try SocketIO.readAvailable(fd: fd, maxBytes: 8192, deadline: deadline)
            if chunk.isEmpty {
                throw PiplyError(code: .runtimeError, message: "Unexpected EOF waiting for IPC frame.")
            }
            buffer.append(chunk)
        }
    }
}

public enum ControlSocketSecurity {
    public static func validateSocketPath(_ url: URL) throws {
        let path = url.standardizedFileURL.path
        guard !path.contains("\0"), path.utf8.count <= 103 else {
            throw PiplyError(
                code: .socketPathTooLong,
                message: "Control socket path exceeds 103 UTF-8 bytes or contains NUL: '\(path)'."
            )
        }
    }

    /// Cleans a stale control socket ONLY when caller holds exclusive owner.lock, parent is 0700,
    /// target is an owned S_IFSOCK, and live ping fails. Fails closed on any anomaly.
    public static func cleanStaleSocketIfSafe(at url: URL) throws {
        try validateSocketPath(url)
        let parentPath = url.deletingLastPathComponent().standardizedFileURL.path
        var pstat = stat()
        guard lstat(parentPath, &pstat) == 0,
              (pstat.st_mode & S_IFMT) == S_IFDIR,
              pstat.st_uid == getuid(),
              (pstat.st_mode & 0o7777) == 0o700 else {
            throw PiplyError(
                code: .permissionDenied,
                message: "Control socket parent directory '\(parentPath)' failed 0700 ownership check."
            )
        }

        let path = url.standardizedFileURL.path
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        guard (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == getuid() else {
            throw PiplyError(
                code: .permissionDenied,
                message: "Refusing to unlink non-socket or foreign file at '\(path)'."
            )
        }
        if ControlSocketClient().ping(socketURL: url, timeoutSec: 0.3) {
            throw PiplyError(
                code: .runtimeError,
                message: "Control socket at '\(path)' is still responding to ping."
            )
        }
        guard unlink(path) == 0 || errno == ENOENT else {
            throw PiplyError(
                code: .permissionDenied,
                message: "Failed to unlink stale socket '\(path)': \(String(cString: strerror(errno)))"
            )
        }
    }
}

public struct ControlSocketClient: Sendable {
    public init() {}

    public func ping(socketURL: URL, timeoutSec: Double = 0.5) -> Bool {
        let req = ControlRPCRequest(requestId: "ping-\(UUID().uuidString.prefix(8))", command: "ping", arguments: [])
        guard let resp = try? send(request: req, socketURL: socketURL, timeoutSec: timeoutSec) else {
            return false
        }
        return resp.exitCode == 0 && resp.stdout == "pong"
    }

    public func send(
        request: ControlRPCRequest,
        socketURL: URL,
        timeoutSec: Double = 15.0
    ) throws -> ControlRPCResponse {
        try ControlSocketSecurity.validateSocketPath(socketURL)
        let deadline = Date().addingTimeInterval(max(0.1, timeoutSec))
        let fd: Int32
        do {
            fd = try SocketIO.connectUnix(path: socketURL.standardizedFileURL.path, deadline: deadline)
        } catch {
            throw ControlSocketSendFailure.unavailable("Control socket unavailable: \(error)")
        }
        defer { Darwin.close(fd) }

        let payload: Data
        do {
            payload = try ControlSocketFraming.encodeFrame(request)
        } catch {
            throw ControlSocketSendFailure.unavailable("Failed to encode IPC request: \(error)")
        }

        do {
            try SocketIO.writeAll(fd: fd, data: payload, deadline: deadline)
        } catch {
            throw ControlSocketSendFailure.indeterminate("IPC write interrupted after connect: \(error)")
        }

        let response: ControlRPCResponse
        do {
            let line = try ControlSocketFraming.readFrame(fd: fd, deadline: deadline)
            response = try JSONDecoder().decode(ControlRPCResponse.self, from: line)
        } catch {
            throw ControlSocketSendFailure.indeterminate("IPC response lost after request submission: \(error)")
        }
        guard response.protocolVersion == ControlRPCRequest.currentProtocolVersion,
              response.requestId == request.requestId else {
            throw ControlSocketSendFailure.indeterminate(
                "IPC response identity/protocol mismatch for request '\(request.requestId)'."
            )
        }
        return response
    }
}
