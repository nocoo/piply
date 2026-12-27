import Darwin
import Foundation
@testable import PiplyCore

struct FakeHTTPResponse: Sendable {
    let statusCode: Int
    let contentType: String
    let body: Data
}

final class ScriptedTCPHTTPServer: @unchecked Sendable {
    let port: Int
    private let listenFd: Int32
    private let lock = NSLock()
    private var captured = ""

    init(chunks: [Data]) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PiplyError(code: .runtimeError, message: "socket failed") }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        listen(fd, 4)
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        self.listenFd = fd
        self.port = Int(UInt16(bigEndian: bound.sin_port))
        DispatchQueue.global().async { [weak self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { Darwin.close(client) }
            var buf = [UInt8](repeating: 0, count: 4096)
            let got = recv(client, &buf, buf.count, 0)
            if got > 0, let text = String(bytes: buf[0..<got], encoding: .utf8) {
                self?.lock.lock()
                self?.captured = text
                self?.lock.unlock()
                for chunk in chunks {
                    _ = chunk.withUnsafeBytes { ptr in
                        Darwin.send(client, ptr.baseAddress, chunk.count, 0)
                    }
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
        }
    }

    func capturedRequest() -> String {
        Thread.sleep(forTimeInterval: 0.03)
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    func close() { Darwin.close(listenFd) }
}

final class ScriptedUnixHTTPServer: @unchecked Sendable {
    private let listenFd: Int32
    private let lock = NSLock()
    private var captured = ""

    init(path: String, response: Data) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PiplyError(code: .runtimeError, message: "unix socket failed") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            let bytes = Array(path.utf8)
            for idx in 0..<bytes.count { dst[idx] = bytes[idx] }
            dst[bytes.count] = 0
        }
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        listen(fd, 4)
        self.listenFd = fd
        DispatchQueue.global().async { [weak self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { Darwin.close(client) }
            var buf = [UInt8](repeating: 0, count: 4096)
            let got = recv(client, &buf, buf.count, 0)
            if got > 0, let text = String(bytes: buf[0..<got], encoding: .utf8) {
                self?.lock.lock()
                self?.captured = text
                self?.lock.unlock()
                _ = response.withUnsafeBytes { ptr in
                    Darwin.send(client, ptr.baseAddress, response.count, 0)
                }
            }
        }
    }

    func capturedRequest() -> String {
        Thread.sleep(forTimeInterval: 0.03)
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    func close() { Darwin.close(listenFd) }
}

final class RoutingTCPHTTPServer: @unchecked Sendable {
    let port: Int
    private let listenFd: Int32
    private let lock = NSLock()
    private var paths: [String] = []
    private var lastRaw = ""
    private var stopped = false

    init(handler: @escaping @Sendable (String) -> FakeHTTPResponse) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PiplyError(code: .runtimeError, message: "socket failed") }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        listen(fd, 16)
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        self.listenFd = fd
        self.port = Int(UInt16(bigEndian: bound.sin_port))
        startAcceptLoop(fd: fd, handler: handler)
    }

    private func startAcceptLoop(fd: Int32, handler: @escaping @Sendable (String) -> FakeHTTPResponse) {
        DispatchQueue.global().async { [weak self] in
            while let self, !self.isStopped() {
                let client = accept(fd, nil, nil)
                if client < 0 { break }
                self.serveClient(client, handler: handler)
                Darwin.close(client)
            }
        }
    }

    private func serveClient(_ client: Int32, handler: @Sendable (String) -> FakeHTTPResponse) {
        var buf = [UInt8](repeating: 0, count: 8192)
        let got = recv(client, &buf, buf.count, 0)
        guard got > 0, let req = String(bytes: buf[0..<got], encoding: .utf8) else { return }
        let firstLine = req.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        if parts.count >= 2 {
            lock.lock()
            paths.append(String(parts[1]))
            lastRaw = req
            lock.unlock()
        }
        let resp = handler(req)
        let hdr = "HTTP/1.1 \(resp.statusCode) OK\r\n"
            + "Content-Type: \(resp.contentType)\r\n"
            + "Content-Length: \(resp.body.count)\r\n\r\n"
        let payload = Data(hdr.utf8) + resp.body
        _ = payload.withUnsafeBytes { ptr in
            Darwin.send(client, ptr.baseAddress, payload.count, 0)
        }
    }

    func recordedPaths() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }

    func lastRawRequest() -> String {
        lock.lock()
        defer { lock.unlock() }
        return lastRaw
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func close() {
        lock.lock()
        stopped = true
        lock.unlock()
        Darwin.close(listenFd)
    }
}

func makeAcceptedCapabilityEngine(
    paths: ConfigPaths,
    plugin: LoadedPlugin,
    executablePath: String,
    prover: any PeerIdentityProving = DarwinPeerIdentityProver()
) throws -> CapabilityEngine {
    try paths.ensureDirectories()
    let sha = UpgradeAcceptanceStore.fileSHA256Hex(atPath: executablePath) ?? ""
    let store = UpgradeAcceptanceStore(paths: paths)
    try store.saveReceipt(UpgradeAcceptanceReceipt(
        pluginId: plugin.manifest.id,
        candidatePath: executablePath,
        candidateSHA256: sha,
        manifestSHA256: plugin.manifestSHA256,
        wireVersion: "8",
        versionHeader: "yamabiko test wire=8",
        l2WritesVerified: true
    ))
    return CapabilityEngine(prover: prover, acceptanceStore: store)
}
