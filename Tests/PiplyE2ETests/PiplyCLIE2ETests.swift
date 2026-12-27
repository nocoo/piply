import CryptoKit
import Darwin
import Foundation
import XCTest

final class PiplyCLIE2ETests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-e2e-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testPackagedCLIShimMissingCompanionReturns127() throws {
        let bin = try requirePackagedCLIBinary()
        let lonelyDir = root.appendingPathComponent("lonely")
        try FileManager.default.createDirectory(at: lonelyDir, withIntermediateDirectories: true)
        let lonelyShim = lonelyDir.appendingPathComponent("piply")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: bin), to: lonelyShim)
        chmod(lonelyShim.path, 0o755)

        let res = try runProcess(executable: lonelyShim.path, arguments: ["--version"], cwd: "/tmp")
        XCTAssertEqual(res.exitCode, 127)
    }

    func testPackagedCLISymlinkForeignCwdVersionSkillAndPlugins() throws {
        let bin = try requirePackagedCLIBinary()
        let link = root.appendingPathComponent("piply-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: bin)

        let cfgDir = root.appendingPathComponent("cfg1").path
        let ver = try runProcess(executable: link.path, arguments: ["--config-dir", cfgDir, "--version"], cwd: "/tmp")
        XCTAssertEqual(ver.exitCode, 0)
        XCTAssertTrue(ver.stdout.hasPrefix("piply "))

        let skill = try runProcess(executable: link.path, arguments: ["--config-dir", cfgDir, "--skill"], cwd: "/tmp")
        XCTAssertEqual(skill.exitCode, 0)
        XCTAssertTrue(skill.stdout.contains("piply ls --json"))
        XCTAssertTrue(skill.stdout.contains("SOCKS5"))

        let plist = try runProcess(
            executable: link.path,
            arguments: ["--config-dir", cfgDir, "plugin", "list", "--json"],
            cwd: "/tmp"
        )
        XCTAssertEqual(plist.exitCode, 0)
        XCTAssertTrue(plist.stdout.contains("\"id\":\"yamabiko\""))
        XCTAssertTrue(plist.stdout.contains("\"id\":\"ssh-socks\""))

        // Verify piply-yamabiko SKILL.md external registration example (--config-file) and 5-key envelope (P2-18/P3-01).
        let extCfg = root.appendingPathComponent("skill-ext.toml")
        try Data("socks-listen = \"127.0.0.1:48199\"\n".utf8).write(to: extCfg)
        chmod(extCfg.path, 0o600)
        let extAdd = try runProcess(
            executable: link.path,
            arguments: [
                "--config-dir", cfgDir, "add", "--id", "skill-ext", "--plugin", "yamabiko",
                "--config-mode", "external", "--config-file", extCfg.path,
                "--socks", "127.0.0.1:48199", "--bind-policy", "loopbackOnly", "--json"
            ],
            cwd: "/tmp"
        )
        XCTAssertEqual(extAdd.exitCode, 0, extAdd.stderr)
        let extObj = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(extAdd.stdout.utf8)) as? [String: Any]
        )
        XCTAssertEqual(Set(extObj.keys), Set(["ok", "command", "generatedAt", "data", "error"]))
    }

    func testPackagedCLIOnlineHeadlessOwnerFullLifecycleSocks5EchoAndL2Control() throws {
        let bin = try requirePackagedCLIBinary()
        let appBin = URL(fileURLWithPath: bin).deletingLastPathComponent().appendingPathComponent("PiplyApp").path
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: appBin))

        let cfgDir = root.appendingPathComponent("online")
        try FileManager.default.createDirectory(at: cfgDir, withIntermediateDirectories: true)
        chmod(cfgDir.path, 0o700)

        let owner = try startHeadlessOwner(appBin: appBin, configDir: cfgDir.path)
        defer {
            owner.terminate()
            owner.waitUntilExit()
        }

        let socksPort = try pickFreeTCPPort()
        let ctrlPort = try pickFreeTCPPort()
        let echoPort = try pickFreeTCPPort()
        let fakeBin = try writeFakeYamabikoServer(socksPort: socksPort, ctrlPort: ctrlPort, echoPort: echoPort)

        let addRes = try runCLI(bin: bin, configDir: cfgDir.path, args: [
            "add", "--id", "e2e1", "--plugin", "yamabiko", "--config-mode", "template",
            "--socks", "127.0.0.1:\(socksPort)", "--metrics", "127.0.0.1:\(ctrlPort)",
            "--control", "127.0.0.1:\(ctrlPort)", "--executable", fakeBin.path, "--json"
        ])
        XCTAssertEqual(addRes.exitCode, 0, addRes.stderr)

        let startRes = try runCLI(bin: bin, configDir: cfgDir.path, args: ["start", "e2e1", "--json"])
        XCTAssertEqual(startRes.exitCode, 0, startRes.stderr)
        defer { _ = try? runCLI(bin: bin, configDir: cfgDir.path, args: ["stop", "e2e1", "--json"]) }

        // Start establishes SOCKS5 readiness before returning: probe succeeds immediately with zero wait (P1-01/P2-17).
        let probe = try runCLI(bin: bin, configDir: cfgDir.path, args: [
            "probe", "e2e1", "--echo-target", "127.0.0.1:\(echoPort)", "--json"
        ])
        XCTAssertEqual(probe.exitCode, 0, probe.stdout + probe.stderr)
        XCTAssertTrue(probe.stdout.contains("\"roundTrip\":{\"detail\":\"16B nonce echoed\""))

        let inspect = try runCLI(bin: bin, configDir: cfgDir.path, args: ["inspect", "e2e1", "--raw", "--json"])
        XCTAssertEqual(inspect.exitCode, 0)
        XCTAssertTrue(inspect.stdout.contains("rttMs"))
        XCTAssertFalse(inspect.stdout.contains("LEAK_SHOULD_NOT_APPEAR"))

        try assertAcceptedMutations(bin: bin, configDir: cfgDir, instanceId: "e2e1")

        for tailCmd in [
            ["plugin", "doctor", "yamabiko", "--instance", "e2e1", "--json"],
            ["stop", "e2e1", "--json"],
            ["rm", "e2e1", "--yes", "--json"]
        ] {
            XCTAssertEqual(try runCLI(bin: bin, configDir: cfgDir.path, args: tailCmd).exitCode, 0)
        }
    }
}

private extension PiplyCLIE2ETests {
    func assertAcceptedMutations(bin: String, configDir: URL, instanceId: String) throws {
        let swArgs = ["switch", instanceId, "us2", "--json"]
        let unacceptedSw = try runCLI(bin: bin, configDir: configDir.path, args: swArgs)
        XCTAssertNotEqual(unacceptedSw.exitCode, 0)
        XCTAssertTrue(unacceptedSw.stdout.contains("CAPABILITY_UNSUPPORTED"))
        try writeAcceptanceReceipt(configDir: configDir, instanceId: instanceId, pluginId: "yamabiko")

        let sw = try runCLI(bin: bin, configDir: configDir.path, args: swArgs)
        XCTAssertEqual(sw.exitCode, 0, sw.stdout + sw.stderr)
        XCTAssertTrue(sw.stdout.contains("\"outcome\":\"applied\""))

        let cut = try runCLI(
            bin: bin,
            configDir: configDir.path,
            args: ["cut-flows", instanceId, "--name", "example.com", "--yes", "--json"]
        )
        XCTAssertEqual(cut.exitCode, 0, cut.stdout + cut.stderr)
        XCTAssertTrue(cut.stdout.contains("\"closed\":2"))
    }

    func writeAcceptanceReceipt(configDir: URL, instanceId: String, pluginId: String) throws {
        let pidURL = configDir.appendingPathComponent("runtime/\(instanceId).pid.json")
        let pidRaw = try JSONSerialization.jsonObject(with: Data(contentsOf: pidURL)) as? [String: Any]
        let exePath = try XCTUnwrap(pidRaw?["expectedExecutablePath"] as? String)
        let manifestSHA = try XCTUnwrap(pidRaw?["manifestSHA256"] as? String)
        let resolvedExe = URL(fileURLWithPath: exePath).standardizedFileURL.resolvingSymlinksInPath()
        let exeSHA = SHA256.hash(data: try Data(contentsOf: resolvedExe))
            .map { String(format: "%02x", $0) }.joined()
        let registry: [String: Any] = [
            "schemaVersion": 1,
            "entries": [
                pluginId: [
                    "schemaVersion": 1,
                    "pluginId": pluginId,
                    "candidatePath": resolvedExe.path,
                    "candidateSHA256": exeSHA,
                    "manifestSHA256": manifestSHA,
                    "wireVersion": "8",
                    "versionHeader": "yamabiko test wire=8",
                    "l2WritesVerified": true,
                    "verifiedAt": "2026-12-27T00:00:00Z"
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: registry, options: [.prettyPrinted, .sortedKeys])
        let receiptURL = configDir.appendingPathComponent("accepted-upgrades.json")
        try data.write(to: receiptURL, options: .atomic)
        chmod(receiptURL.path, 0o600)
    }

    struct ProcessOutput {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    func requirePackagedCLIBinary() throws -> String {
        guard let bin = ProcessInfo.processInfo.environment["PIPLY_BIN"],
              bin.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: bin) else {
            throw XCTSkip("L4 E2E requires explicit absolute PIPLY_BIN pointing to staged B1 piply binary.")
        }
        return bin
    }

    func runCLI(bin: String, configDir: String, args: [String]) throws -> ProcessOutput {
        try runProcess(executable: bin, arguments: ["--config-dir", configDir] + args, cwd: "/tmp")
    }

    func runProcess(executable: String, arguments: [String], cwd: String) throws -> ProcessOutput {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var env = ProcessInfo.processInfo.environment
        env["PIPLY_TEST_MODE"] = "1"
        env.removeValue(forKey: "PIPLY_TEST_PLUGINS_DIR")
        proc.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return ProcessOutput(
            exitCode: proc.terminationStatus,
            stdout: String(bytes: outData, encoding: .utf8) ?? "",
            stderr: String(bytes: errData, encoding: .utf8) ?? ""
        )
    }

    func startHeadlessOwner(appBin: String, configDir: String) throws -> Process {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: appBin)
        proc.arguments = ["--headless-owner", "--config-dir", configDir]
        proc.currentDirectoryURL = URL(fileURLWithPath: "/tmp")
        var env = ProcessInfo.processInfo.environment
        env["PIPLY_TEST_MODE"] = "1"
        env.removeValue(forKey: "PIPLY_TEST_PLUGINS_DIR")
        proc.environment = env
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        try proc.run()
        let deadline = Date().addingTimeInterval(3.0)
        var ready = false
        while Date() < deadline {
            let chunk = outPipe.fileHandleForReading.availableData
            if let text = String(bytes: chunk, encoding: .utf8), text.contains("READY") {
                ready = true
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(ready, "Headless owner did not print READY")
        return proc
    }

    func pickFreeTCPPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "piply", code: 1) }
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

    func waitForTCPPort(_ port: Int, timeoutSec: Double) -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            if fd >= 0 {
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = UInt16(port).bigEndian
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")
                let rc = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                Darwin.close(fd)
                if rc == 0 { return true }
            }
            Thread.sleep(forTimeInterval: 0.03)
        }
        return false
    }

    func writeFakeYamabikoServer(socksPort: Int, ctrlPort: Int, echoPort: Int) throws -> URL {
        let leafPython = try resolveLeafPythonExecutable()
        let url = root.appendingPathComponent("fake-yamabiko.py")
        let script = FakeYamabikoFixture.template
            .replacingOccurrences(of: "__LEAF_PYTHON__", with: leafPython)
            .replacingOccurrences(of: "__ECHO_PORT__", with: "\(echoPort)")
            .replacingOccurrences(of: "__SOCKS_PORT__", with: "\(socksPort)")
            .replacingOccurrences(of: "__CTRL_PORT__", with: "\(ctrlPort)")
        try Data(script.utf8).write(to: url)
        chmod(url.path, 0o755)
        return url
    }

    func resolveLeafPythonExecutable() throws -> String {
        let snippet = "import os, subprocess; "
            + "print(subprocess.check_output(['ps', '-p', str(os.getpid()), '-o', 'comm=']).decode().strip())"
        let out = try runProcess(executable: "/usr/bin/python3", arguments: ["-c", snippet], cwd: "/tmp")
        let path = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(path.hasPrefix("/"), "Failed to resolve leaf python binary: '\(path)'")
        return path
    }
}

private enum FakeYamabikoFixture {
    static let template = """
    #!__LEAF_PYTHON__
    import http.server, json, os, socket, sys, threading
    active_exit = "us1"
    log_path = sys.argv[4] if len(sys.argv) > 4 else None
    if log_path:
        with open(log_path, "a") as f: f.write("yamabiko: the exit takes streams\\n")

    def run_echo():
        s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("127.0.0.1", __ECHO_PORT__)); s.listen(8)
        while True:
            c, _ = s.accept()
            data = c.recv(64)
            if data: c.sendall(data)
            c.close()

    def handle_socks(c):
        try:
            hdr = c.recv(2)
            if len(hdr) < 2: return
            c.recv(hdr[1])
            c.sendall(b"\\x05\\x00")
            req = c.recv(4)
            if len(req) < 4: return
            atyp = req[3]
            if atyp == 1:
                host = socket.inet_ntoa(c.recv(4))
            elif atyp == 3:
                ln = c.recv(1)[0]; host = c.recv(ln).decode()
            else:
                host = socket.inet_ntop(socket.AF_INET6, c.recv(16))
            pbytes = c.recv(2); port = (pbytes[0] << 8) | pbytes[1]
            up = socket.create_connection((host, port), timeout=2.0)
            c.sendall(b"\\x05\\x00\\x00\\x01\\x7f\\x00\\x00\\x01\\x00\\x00")
            payload = c.recv(64)
            if payload:
                up.sendall(payload)
                c.sendall(up.recv(64))
            up.close()
        finally:
            c.close()

    def run_socks():
        s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("127.0.0.1", __SOCKS_PORT__)); s.listen(16)
        while True:
            c, _ = s.accept()
            threading.Thread(target=handle_socks, args=(c,), daemon=True).start()

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def send_json(self, code, obj):
            raw = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers(); self.wfile.write(raw)
        def do_GET(self):
            p = self.path.split("?")[0]
            if p == "/":
                self.send_json(200, {"rtt_ms": 18.5, "loss_pct": 0.0, "secretX": {"k": "LEAK_SHOULD_NOT_APPEAR"}})
            elif p == "/status":
                self.send_json(200, {"active": active_exit, "version": "312.25", "exits": ["us1", "us2"]})
            elif p == "/flows":
                self.send_json(200, {"flows": []})
            else:
                self.send_response(404); self.end_headers()
        def do_POST(self):
            global active_exit
            if self.path.startswith("/switch"):
                active_exit = "us2"
                self.send_json(200, {"moved": active_exit})
            elif self.path.startswith("/flows/cut"):
                self.send_json(200, {"closed": 2})
            elif self.path == "/quit":
                raw = b"stopping"
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers(); self.wfile.write(raw)
                threading.Timer(0.05, lambda: os._exit(0)).start()
            else:
                self.send_response(404); self.end_headers()

    threading.Thread(target=run_echo, daemon=True).start()
    threading.Thread(target=run_socks, daemon=True).start()
    http.server.ThreadingHTTPServer(("127.0.0.1", __CTRL_PORT__), H).serve_forever()
    """
}
