import Darwin
import Foundation

enum FakeSOCKS5Fixture {
    private static let leafPython: String = {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        let py = "import os, subprocess; "
            + "print(subprocess.check_output(['ps', '-p', str(os.getpid()), '-o', 'comm=']).decode().strip())"
        proc.arguments = ["-c", py]
        let pipe = Pipe()
        proc.standardOutput = pipe
        try? proc.run()
        proc.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return out.isEmpty ? "/usr/bin/python3" : out
    }()

    static func allocateFreePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "FakeSOCKS5Fixture", code: 1) }
        defer { Darwin.close(fd) }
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
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        return Int(UInt16(bigEndian: bound.sin_port))
    }

    static func writeScript(
        at url: URL,
        port: Int? = nil,
        host: String = "127.0.0.1",
        delayMs: Int = 0,
        ancillaryPort: Int? = nil,
        extraLogLine: String? = nil,
        exitAfterMs: Int? = nil,
        exitCode: Int = 0
    ) throws {
        let lines = buildHeaderLines(
            port: port,
            ancillaryPort: ancillaryPort,
            extraLogLine: extraLogLine,
            delayMs: delayMs
        ) + buildServerLines(host: host, exitAfterMs: exitAfterMs, exitCode: exitCode)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        chmod(url.path, 0o755)
    }

    private static func buildHeaderLines(
        port: Int?,
        ancillaryPort: Int?,
        extraLogLine: String?,
        delayMs: Int
    ) -> [String] {
        let portExpr = port.map(String.init) ?? "None"
        let ancExpr = ancillaryPort.map(String.init) ?? "None"
        let logExpr = extraLogLine.map { "\"\($0)\"" } ?? "None"
        return [
            "#!\(leafPython)",
            "import os, re, signal, socket, sys, threading, time",
            "signal.signal(signal.SIGTERM, lambda *_: os._exit(0))",
            "def detect_port(args):",
            "    if \(portExpr) is not None: return \(portExpr)",
            "    for i, a in enumerate(args):",
            "        if a == '-D' and i + 1 < len(args):",
            "            m = re.search(r':(\\d+)$', args[i + 1])",
            "            if m: return int(m.group(1))",
            "        if a == '-config' and i + 1 < len(args):",
            "            txt = open(args[i + 1], 'r', encoding='utf-8').read()",
            "            m = re.search(r'socks-listen\\s*=\\s*\"[^\"]*:(\\d+)\"', txt)",
            "            if m: return int(m.group(1))",
            "    return 0",
            "log_p = next((sys.argv[i + 1] for i in range(1, len(sys.argv) - 1) if sys.argv[i] == '-log'), None)",
            "if log_p and \(logExpr) is not None:",
            "    open(log_p, 'a', encoding='utf-8').write(\(logExpr) + '\\n')",
            "anc = None",
            "if \(ancExpr) is not None:",
            "    anc = socket.socket(socket.AF_INET, socket.SOCK_STREAM)",
            "    anc.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)",
            "    anc.bind(('127.0.0.1', \(ancExpr))); anc.listen(4)",
            "if \(delayMs) > 0: time.sleep(\(delayMs) / 1000.0)"
        ]
    }

    private static func buildServerLines(host: String, exitAfterMs: Int?, exitCode: Int) -> [String] {
        let exitExpr = exitAfterMs.map(String.init) ?? "None"
        return [
            "srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)",
            "srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)",
            "srv.bind(('\(host)', detect_port(sys.argv[1:])))",
            "srv.listen(8)",
            "if \(exitExpr) is not None:",
            "    threading.Timer(\(exitExpr) / 1000.0, lambda: os._exit(\(exitCode))).start()",
            "def handle(conn):",
            "    try:",
            "        hdr = conn.recv(64)",
            "        if len(hdr) >= 2 and hdr[0] == 5: conn.sendall(b'\\x05\\x00')",
            "    except Exception: pass",
            "    finally: conn.close()",
            "while True:",
            "    try:",
            "        c, _ = srv.accept()",
            "        threading.Thread(target=handle, args=(c,), daemon=True).start()",
            "    except Exception: break"
        ]
    }
}
