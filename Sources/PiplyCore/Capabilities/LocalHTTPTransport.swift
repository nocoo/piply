import Darwin
import Foundation

public struct LocalHTTPRequest: Sendable, Equatable {
    public let method: String
    public let path: String
    public let headers: [(String, String)]
    public let body: Data?
    public let timeoutMs: Int
    public let maxResponseBytes: Int

    public init(
        method: String,
        path: String,
        headers: [(String, String)] = [],
        body: Data? = nil,
        timeoutMs: Int = 2000,
        maxResponseBytes: Int = 262_144
    ) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
        self.timeoutMs = timeoutMs
        self.maxResponseBytes = maxResponseBytes
    }

    public static func == (lhs: LocalHTTPRequest, rhs: LocalHTTPRequest) -> Bool {
        lhs.method == rhs.method
            && lhs.path == rhs.path
            && lhs.body == rhs.body
            && lhs.timeoutMs == rhs.timeoutMs
            && lhs.maxResponseBytes == rhs.maxResponseBytes
            && lhs.headers.count == rhs.headers.count
            && zip(lhs.headers, rhs.headers).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }
}

public struct LocalHTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data
    public let latencyMs: Double

    public var contentType: String? {
        headers["content-type"]
    }
}

public struct LocalHTTPTransport: Sendable {
    private static let maxHeaderBytes = 32_768
    private static let crlf2 = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let crlf = Data([0x0D, 0x0A])

    public init() {}

    public func send(
        request: LocalHTTPRequest,
        endpoint: LocalEndpoint,
        preWriteVerifier: ((Int32) throws -> Void)? = nil
    ) throws -> LocalHTTPResponse {
        let start = Date()
        let deadline = start.addingTimeInterval(Double(max(50, request.timeoutMs)) / 1000.0)
        let (fd, hostHeader) = try connect(endpoint: endpoint, deadline: deadline)
        defer { Darwin.close(fd) }

        if let preWriteVerifier {
            try preWriteVerifier(fd)
        }

        let rawReq = buildWireRequest(request: request, hostHeader: hostHeader)
        try SocketIO.writeAll(fd: fd, data: rawReq, deadline: deadline)

        let (headData, remainder) = try readHeaderBlock(fd: fd, deadline: deadline)
        let (statusCode, headers) = try parseHeaderBlock(headData)
        let body = try readBody(
            fd: fd,
            headers: headers,
            initialRemainder: remainder,
            maxBytes: request.maxResponseBytes,
            deadline: deadline
        )
        let elapsed = (Date().timeIntervalSince(start) * 1000.0).rounded()
        return LocalHTTPResponse(statusCode: statusCode, headers: headers, body: body, latencyMs: elapsed)
    }
}

private extension LocalHTTPTransport {
    func connect(endpoint: LocalEndpoint, deadline: Date) throws -> (Int32, String) {
        switch endpoint {
        case let .loopbackTCP(hostPort):
            guard hostPort.isLoopback else {
                throw PiplyError(
                    code: .forbiddenBind,
                    message: "Refusing non-loopback HTTP endpoint '\(hostPort.displayString)'."
                )
            }
            let fd = try SocketIO.connectTCP(endpoint: hostPort, deadline: deadline)
            return (fd, hostPort.displayString)
        case let .unixSocket(path):
            let fd = try SocketIO.connectUnix(path: path, deadline: deadline)
            return (fd, "localhost")
        }
    }

    func buildWireRequest(request: LocalHTTPRequest, hostHeader: String) -> Data {
        var lines: [String] = [
            "\(request.method) \(request.path) HTTP/1.1",
            "Host: \(hostHeader)",
            "Connection: close",
            "Accept: */*"
        ]
        for (name, value) in request.headers {
            lines.append("\(name): \(value)")
        }
        if let body = request.body, !body.isEmpty {
            lines.append("Content-Length: \(body.count)")
        }
        var out = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if let body = request.body, !body.isEmpty {
            out.append(body)
        }
        return out
    }

    func readHeaderBlock(fd: Int32, deadline: Date) throws -> (Data, Data) {
        var buffer = Data()
        while true {
            if let range = buffer.range(of: Self.crlf2) {
                let headerPart = Data(buffer[..<range.lowerBound])
                let remainder = Data(buffer[range.upperBound...])
                return (headerPart, remainder)
            }
            if buffer.count > Self.maxHeaderBytes {
                throw PiplyError(code: .runtimeError, message: "HTTP response headers exceeded 32 KiB limit.")
            }
            let chunk = try SocketIO.readAvailable(fd: fd, maxBytes: 4096, deadline: deadline)
            if chunk.isEmpty {
                throw PiplyError(code: .runtimeError, message: "Unexpected EOF before HTTP headers completed.")
            }
            buffer.append(chunk)
        }
    }

    func parseHeaderBlock(_ data: Data) throws -> (Int, [String: String]) {
        guard let text = String(bytes: data, encoding: .utf8) else {
            throw PiplyError(code: .runtimeError, message: "HTTP response headers are not valid UTF-8.")
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw PiplyError(code: .runtimeError, message: "Missing HTTP status line.")
        }
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2,
              parts[0].hasPrefix("HTTP/1."),
              let statusCode = Int(parts[1]),
              (100...599).contains(statusCode) else {
            throw PiplyError(code: .runtimeError, message: "Malformed HTTP status line: '\(statusLine)'.")
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }
        return (statusCode, headers)
    }

    func readBody(
        fd: Int32,
        headers: [String: String],
        initialRemainder: Data,
        maxBytes: Int,
        deadline: Date
    ) throws -> Data {
        if let te = headers["transfer-encoding"], te.lowercased().contains("chunked") {
            return try readChunkedBody(fd: fd, initial: initialRemainder, maxBytes: maxBytes, deadline: deadline)
        }
        if let lenStr = headers["content-length"] {
            guard let expected = Int(lenStr), expected >= 0 else {
                throw PiplyError(code: .runtimeError, message: "Invalid Content-Length header '\(lenStr)'.")
            }
            guard expected <= maxBytes else {
                throw PiplyError(
                    code: .runtimeError,
                    message: "HTTP response length \(expected) exceeds cap \(maxBytes)."
                )
            }
            return try readExactLengthBody(fd: fd, initial: initialRemainder, expected: expected, deadline: deadline)
        }
        return try readEOFBody(fd: fd, initial: initialRemainder, maxBytes: maxBytes, deadline: deadline)
    }

    func readExactLengthBody(fd: Int32, initial: Data, expected: Int, deadline: Date) throws -> Data {
        var buffer = initial
        while buffer.count < expected {
            let need = min(8192, expected - buffer.count)
            let chunk = try SocketIO.readAvailable(fd: fd, maxBytes: need, deadline: deadline)
            if chunk.isEmpty {
                throw PiplyError(code: .runtimeError, message: "Premature EOF reading HTTP body.")
            }
            buffer.append(chunk)
        }
        return buffer.count == expected ? buffer : Data(buffer.prefix(expected))
    }

    func readEOFBody(fd: Int32, initial: Data, maxBytes: Int, deadline: Date) throws -> Data {
        var buffer = initial
        guard buffer.count <= maxBytes else {
            throw PiplyError(code: .runtimeError, message: "HTTP response body exceeded cap \(maxBytes).")
        }
        while true {
            let chunk = try SocketIO.readAvailable(fd: fd, maxBytes: 8192, deadline: deadline)
            if chunk.isEmpty { return buffer }
            if buffer.count + chunk.count > maxBytes {
                throw PiplyError(code: .runtimeError, message: "HTTP response body exceeded cap \(maxBytes).")
            }
            buffer.append(chunk)
        }
    }

    func readChunkedBody(fd: Int32, initial: Data, maxBytes: Int, deadline: Date) throws -> Data {
        var raw = initial
        var decoded = Data()
        while true {
            let sizeLine = try readLine(fd: fd, buffer: &raw, deadline: deadline)
            let sizeToken = sizeLine.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
            guard let chunkSize = Int(sizeToken.trimmingCharacters(in: .whitespaces), radix: 16),
                  chunkSize >= 0 else {
                throw PiplyError(code: .runtimeError, message: "Malformed HTTP chunk size '\(sizeLine)'.")
            }
            if chunkSize == 0 {
                return decoded
            }
            guard decoded.count + chunkSize <= maxBytes else {
                throw PiplyError(code: .runtimeError, message: "Chunked HTTP body exceeded cap \(maxBytes).")
            }
            try ensureBuffered(fd: fd, buffer: &raw, minimum: chunkSize + 2, deadline: deadline)
            decoded.append(raw.prefix(chunkSize))
            raw.removeFirst(chunkSize)
            guard raw.prefix(2) == Self.crlf else {
                throw PiplyError(code: .runtimeError, message: "Malformed HTTP chunk terminator.")
            }
            raw.removeFirst(2)
        }
    }

    func readLine(fd: Int32, buffer: inout Data, deadline: Date) throws -> String {
        while true {
            if let range = buffer.range(of: Self.crlf) {
                let lineData = Data(buffer[..<range.lowerBound])
                buffer.removeSubrange(..<range.upperBound)
                guard let line = String(bytes: lineData, encoding: .utf8) else {
                    throw PiplyError(code: .runtimeError, message: "Non-UTF8 chunk header.")
                }
                return line
            }
            if buffer.count > 4096 {
                throw PiplyError(code: .runtimeError, message: "Chunk header line too long.")
            }
            let more = try SocketIO.readAvailable(fd: fd, maxBytes: 4096, deadline: deadline)
            if more.isEmpty {
                throw PiplyError(code: .runtimeError, message: "Unexpected EOF inside chunked stream.")
            }
            buffer.append(more)
        }
    }

    func ensureBuffered(fd: Int32, buffer: inout Data, minimum: Int, deadline: Date) throws {
        while buffer.count < minimum {
            let chunkCap = max(4096, minimum - buffer.count)
            let more = try SocketIO.readAvailable(fd: fd, maxBytes: chunkCap, deadline: deadline)
            if more.isEmpty {
                throw PiplyError(code: .runtimeError, message: "Unexpected EOF inside HTTP chunk payload.")
            }
            buffer.append(more)
        }
    }
}
