import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class CLIIPCRound2Tests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-r2cli-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testStrictPerCommandGrammarRejectsAmbiguousStopAndStartWithoutLifecycleMutation() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]

        let scriptURL = root.appendingPathComponent("fake-socks.py")
        try FakeSOCKS5Fixture.writeScript(at: scriptURL)
        let p1 = try FakeSOCKS5Fixture.allocateFreePort()
        let p2 = try FakeSOCKS5Fixture.allocateFreePort()
        let inst1 = makeFixtureInstance(id: "alpha", port: p1, executable: scriptURL.path)
        let inst2 = makeFixtureInstance(id: "beta", port: p2, executable: scriptURL.path)
        let store = InstanceStore(paths: paths)
        try store.create(inst1)
        try store.create(inst2)

        let sup = InstanceSupervisor(paths: paths, ownerTag: "test", readinessTimeoutOverrideSec: 5.0)
        _ = try sup.start(instanceId: "alpha")
        defer { try? sup.stop(instanceId: "alpha", timeoutSec: 2) }
        XCTAssertEqual(sup.snapshot(instance: inst1).observedState, .running)
        XCTAssertEqual(sup.snapshot(instance: inst2).observedState, .stopped)

        let badInvocations: [[String]] = [
            ["stop", "--id", "missing", "--all", "--json"],
            ["stop", "--all", "--id", "missing", "--json"],
            ["start", "--id", "missing", "--all", "--json"],
            ["start", "--all", "--id", "missing", "--json"],
            ["stop", "--json"],
            ["start", "--json"],
            ["probe", "--id", "missing", "--all", "--json"],
            ["ls", "extra", "--json"],
            ["ls", "--all", "--json"],
            ["plugin", "list", "extra", "--json"],
            ["config", "get", "quitPolicy", "extra", "--json"]
        ]
        for args in badInvocations {
            let res = CLIRouter.execute(arguments: args, environment: env)
            XCTAssertEqual(res.exitCode, 2, "Expected exit 2 for \(args)")
            try assertExactFiveEnvelopeKeys(res.stdout)
        }
        // Zero lifecycle mutations occurred on either instance.
        XCTAssertEqual(sup.snapshot(instance: inst1).observedState, .running)
        XCTAssertEqual(sup.snapshot(instance: inst2).observedState, .stopped)
    }

    func testUnifiedMutationClassificationAcrossGlobalFlagsAndQueuedDrain() throws {
        XCTAssertTrue(CLICommandClassifier.isMutatingRPC(
            command: "config",
            arguments: ["--json", "set", "quitPolicy", "stop"]
        ))
        XCTAssertTrue(CLICommandClassifier.isMutatingRPC(
            command: "plugin",
            arguments: ["--json", "trust", "yamabiko", "--yes"]
        ))
        XCTAssertFalse(CLICommandClassifier.isMutatingRPC(command: "config", arguments: ["--json", "show"]))

        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let hits = LockedCounter()
        let server = try ControlSocketServer(socketURL: paths.socketURL) { req in
            hits.increment()
            return ControlRPCResponse(
                requestId: req.requestId, exitCode: 0, stdout: "ok\n", stderr: "", status: .completed
            )
        }
        try server.start()
        defer { server.stop() }
        let client = ControlSocketClient()

        server.setAdmissionFrozen(true)
        let cfgRes = try client.send(
            request: ControlRPCRequest(
                requestId: "frz-cfg",
                command: "config",
                arguments: ["--json", "set", "quitPolicy", "stop"]
            ),
            socketURL: paths.socketURL,
            timeoutSec: 2.0
        )
        XCTAssertEqual(cfgRes.status, .conflict)
        let plgRes = try client.send(
            request: ControlRPCRequest(
                requestId: "frz-plg",
                command: "plugin",
                arguments: ["--json", "trust", "yamabiko", "--yes"]
            ),
            socketURL: paths.socketURL,
            timeoutSec: 2.0
        )
        XCTAssertEqual(plgRes.status, .conflict)
        XCTAssertEqual(hits.value, 0)
    }

    func testIPCWireFinalizedCachingUnavailableReplayAndFixedSizeKeyFingerprint() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let hits = LockedCounter()
        let server = try ControlSocketServer(socketURL: paths.socketURL) { req in
            hits.increment()
            if req.arguments.contains("--mid") {
                return ControlRPCResponse(
                    requestId: req.requestId,
                    exitCode: 0,
                    stdout: String(repeating: "M", count: 90_000),
                    stderr: "",
                    status: .completed
                )
            }
            if req.arguments.contains("--huge") {
                return ControlRPCResponse(
                    requestId: req.requestId,
                    exitCode: 0,
                    stdout: String(repeating: "H", count: 600_000),
                    stderr: "",
                    status: .completed
                )
            }
            return ControlRPCResponse(
                requestId: req.requestId,
                exitCode: 0,
                stdout: "small-ok\n",
                stderr: "",
                status: .completed
            )
        }
        try server.start()
        defer { server.stop() }
        let client = ControlSocketClient()

        // 1. Mid-size (90 KiB > 64 KiB cap, < 512 KiB wire cap): first delivery succeeds, replay returns RESULT_UNAVAILABLE.
        try assertMidSizeReplayBehavior(client: client, socketURL: paths.socketURL, hits: hits)
        // 2. Oversize (600 KiB > 512 KiB wire cap): wire error cached & consistent across initial, replay, and status.
        try assertOversizeWireCachingBehavior(client: client, socketURL: paths.socketURL, hits: hits)
        // 3. Large argument strings (100 KiB x 40) remain bounded by 32-byte digest accounting.
        let bigArg = String(repeating: "K", count: 100_000)
        for idx in 0..<40 {
            let req = ControlRPCRequest(
                requestId: "bigarg-\(idx)",
                command: "ls",
                arguments: [bigArg],
                explicitRequestId: true
            )
            _ = try client.send(request: req, socketURL: paths.socketURL, timeoutSec: 2.0)
        }
        XCTAssertLessThan(server.retainedCacheBytes, 32 * 1024)
    }

    func testFollowLogsStreamsImmediatelyAndRetainsSplitUTF8Carryover() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        let inst = InstanceDefinition(
            id: "logf1",
            name: "LogF1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "localhost"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 47949)
        )
        try InstanceStore(paths: paths).create(inst)
        let logURL = paths.logFileURL(for: "logf1")
        // Split "hello 你好\n" mid-UTF-8 sequence (inside "你" = E4 BD A0).
        let fullFirst = Array("hello 你好\n".utf8)
        let splitPoint = 8 // 6 ASCII + 2 bytes of 3-byte UTF-8 char
        let part1 = Data(fullFirst[..<splitPoint])
        let part2 = Data(fullFirst[splitPoint...]) + Data("second-line\n".utf8)
        try AtomicFileWriter.writePrivate(part1, to: logURL)

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
            if let fh = try? FileHandle(forWritingTo: logURL) {
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: part2)
                try? fh.close()
            }
        }
        let collector = StreamCollector()
        let res = CLIRouter.execute(
            arguments: ["logs", "logf1", "-f", "--max-events", "2", "--timeout", "3"],
            environment: env
        ) { line in
            collector.append(line)
        }
        XCTAssertEqual(res.exitCode, 0)
        XCTAssertEqual(res.stdout, "")
        XCTAssertEqual(collector.lines, ["hello 你好", "second-line"])

        // Invalid UTF-8 bytes & file truncation reset carryover without crashing.
        try AtomicFileWriter.writePrivate(Data([0xFF, 0xFE, 0x41, 0x0A]), to: logURL)
        let badUtf = CLIRouter.execute(
            arguments: ["logs", "logf1", "-f", "--max-events", "1", "--timeout", "1"],
            environment: env
        )
        XCTAssertEqual(badUtf.exitCode, 0)
        XCTAssertTrue(badUtf.stdout.contains("A"))
    }

    func testDoctorIncludesSymlinkStatusParentRelativeResolutionAndTypedVariableValidation() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]

        let doc = CLIRouter.execute(arguments: ["doctor", "--json"], environment: env)
        XCTAssertEqual(doc.exitCode, 0)
        XCTAssertTrue(doc.stdout.contains("\"cliSymlinkStatus\":\"isolated_test_mode\""))
        XCTAssertEqual(EnvironmentDiagnosticsSnapshot.placeholder(paths: paths).rootDirectoryMode, "pending")

        // Parent-relative symlink resolution test independent of process CWD.
        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        let appBin = root.appendingPathComponent("app/piply")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let appDir = appBin.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        try AtomicFileWriter.writePrivate(Data("#!/bin/sh\n".utf8), to: appBin)
        let linkPath = binDir.appendingPathComponent("piply").path
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: "../app/piply")
        let owned = EnvironmentDiagnosticsSnapshot.inspectCLISymlink(
            directories: [binDir.path],
            expectedDestination: appBin.path
        )
        XCTAssertEqual(owned.statusCode, "linked")
        XCTAssertTrue(owned.canInstallSafely)

        try FileManager.default.removeItem(atPath: linkPath)
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: "/bin/ls")
        let foreign = EnvironmentDiagnosticsSnapshot.inspectCLISymlink(
            directories: [binDir.path],
            expectedDestination: appBin.path
        )
        XCTAssertEqual(foreign.statusCode, "conflict_foreign_symlink")
        XCTAssertFalse(foreign.canInstallSafely)
        XCTAssertFalse(foreign.summaryText.isEmpty)
        try assertAllSymlinkConflictVariants(binDir: binDir, linkPath: linkPath, appBin: appBin)

        // Typed template variable validation helper used by UI editor.
        let portDef = TemplateVariable(name: "p", type: .port, escape: nil, required: true, defaultValue: nil)
        XCTAssertNoThrow(try TemplateRenderer.validateVariable("10801", definition: portDef))
        XCTAssertThrowsError(try TemplateRenderer.validateVariable("not-a-port", definition: portDef))
    }

    func testFollowLogsRespectsInitialTailCount() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let env = ["PIPLY_TEST_MODE": "1", "PIPLY_CONFIG_DIR": root.path]
        try InstanceStore(paths: paths).create(makeFixtureInstance(id: "lf2", port: 47961, executable: "/usr/bin/true"))
        let logURL = paths.logFileURL(for: "lf2")
        try AtomicFileWriter.writePrivate(Data("old1\nold2\nlatest\n".utf8), to: logURL)

        let res1 = CLIRouter.execute(
            arguments: ["logs", "lf2", "-n", "1", "-f", "--max-events", "1", "--timeout", "1"],
            environment: env
        )
        XCTAssertEqual(res1.exitCode, 0)
        XCTAssertEqual(res1.stdout, "latest\n")

        try AtomicFileWriter.writePrivate(Data("a\nb\nc\nd\ne\n".utf8), to: logURL)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) {
            guard let handle = try? FileHandle(forWritingTo: logURL) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data("f\n".utf8))
        }
        let res2 = CLIRouter.execute(
            arguments: ["logs", "lf2", "-n", "2", "-f", "--max-events", "3", "--timeout", "2"],
            environment: env
        )
        XCTAssertEqual(res2.exitCode, 0)
        XCTAssertEqual(res2.stdout, "d\ne\nf\n")

        // When history exceeds both -n and --max-events, seed newest lines fitting budget (R4-P2-02).
        let numbered = (1...120).map { "line-\($0)" }.joined(separator: "\n") + "\n"
        try AtomicFileWriter.writePrivate(Data(numbered.utf8), to: logURL)
        let res3 = CLIRouter.execute(
            arguments: ["logs", "lf2", "-n", "10", "-f", "--max-events", "3", "--timeout", "1"],
            environment: env
        )
        XCTAssertEqual(res3.exitCode, 0)
        XCTAssertEqual(res3.stdout, "line-118\nline-119\nline-120\n")
    }

    func testEditorVariableMergeAndCustomAppPath() throws {
        let defs = [
            TemplateVariable(name: "opt_empty", type: .string, escape: nil, required: false, defaultValue: nil),
            TemplateVariable(name: "req_def", type: .port, escape: nil, required: true, defaultValue: "10801"),
            TemplateVariable(name: "req_none", type: .string, escape: nil, required: true, defaultValue: nil)
        ]
        let merged = try TemplateRenderer.mergeAndValidateEditorVariables(
            definitions: defs,
            existing: ["opt_empty": "", "req_none": "keep"],
            editedValues: ["opt_empty": "", "req_none": "keep"],
            editedNames: []
        )
        XCTAssertEqual(merged["opt_empty"], "")
        XCTAssertNil(merged["req_def"])
        XCTAssertEqual(merged["req_none"], "keep")
        let clearedDef = try TemplateRenderer.mergeAndValidateEditorVariables(
            definitions: defs,
            existing: ["opt_empty": "x", "req_def": "10802", "req_none": "k"],
            editedValues: ["opt_empty": "", "req_def": "   ", "req_none": "k"],
            editedNames: ["opt_empty", "req_def"]
        )
        XCTAssertNil(clearedDef["opt_empty"])
        XCTAssertNil(clearedDef["req_def"])
        XCTAssertThrowsError(try TemplateRenderer.mergeAndValidateEditorVariables(
            definitions: defs,
            existing: [:],
            editedValues: ["req_none": ""],
            editedNames: ["req_none"]
        )) { XCTAssertEqual(($0 as? PiplyError)?.code, .invalidArgs) }
        XCTAssertThrowsError(try TemplateRenderer.mergeAndValidateEditorVariables(
            definitions: defs,
            existing: [:],
            editedValues: [:],
            editedNames: []
        )) { XCTAssertEqual(($0 as? PiplyError)?.code, .invalidArgs) }
    }

    func testDefaultExpectedCLIPathResolvesCustomAppBundles() {
        let customApp = URL(fileURLWithPath: "/Users/test/Apps/Piply.app")
        let nonApp = URL(fileURLWithPath: "/tmp")
        XCTAssertEqual(
            EnvironmentDiagnosticsSnapshot.defaultExpectedCLIPath(bundleURL: customApp, argv0: nil),
            "/Users/test/Apps/Piply.app/Contents/MacOS/piply"
        )
        XCTAssertEqual(
            EnvironmentDiagnosticsSnapshot.defaultExpectedCLIPath(
                bundleURL: nonApp,
                argv0: "/Users/test/Apps/Piply.app/Contents/MacOS/piply"
            ),
            "/Users/test/Apps/Piply.app/Contents/MacOS/piply"
        )
        XCTAssertEqual(
            EnvironmentDiagnosticsSnapshot.defaultExpectedCLIPath(
                bundleURL: nonApp,
                argv0: "/usr/local/bin/piply"
            ),
            "/Applications/Piply.app/Contents/MacOS/piply"
        )
    }
}

private extension CLIIPCRound2Tests {
    func assertAllSymlinkConflictVariants(binDir: URL, linkPath: String, appBin: URL) throws {
        try FileManager.default.removeItem(atPath: linkPath)
        XCTAssertTrue(
            EnvironmentDiagnosticsSnapshot.defaultCLISymlinkDirectories.contains { $0.hasSuffix("/.local/bin") }
        )
        let missing = EnvironmentDiagnosticsSnapshot.inspectCLISymlink(
            directories: [binDir.path],
            expectedDestination: appBin.path
        )
        XCTAssertEqual(missing.statusCode, "missing")
        XCTAssertTrue(missing.canInstallSafely)
        XCTAssertTrue(missing.summaryText.contains("Not installed"))

        try AtomicFileWriter.writePrivate(Data("x".utf8), to: URL(fileURLWithPath: linkPath))
        let fileConflict = EnvironmentDiagnosticsSnapshot.inspectCLISymlink(
            directories: [binDir.path],
            expectedDestination: appBin.path
        )
        XCTAssertEqual(fileConflict.statusCode, "conflict_file")
        XCTAssertFalse(fileConflict.canInstallSafely)
        XCTAssertTrue(fileConflict.summaryText.contains("regular file"))

        try FileManager.default.removeItem(atPath: linkPath)
        try FileManager.default.createDirectory(atPath: linkPath, withIntermediateDirectories: true)
        let dirConflict = EnvironmentDiagnosticsSnapshot.inspectCLISymlink(
            directories: [binDir.path],
            expectedDestination: appBin.path
        )
        XCTAssertEqual(dirConflict.statusCode, "conflict_directory")
        XCTAssertFalse(dirConflict.canInstallSafely)
        XCTAssertTrue(dirConflict.summaryText.contains("directory"))

        for obs: CLISymlinkObservation in [
            .piplyOwned(path: "/a", destination: "/b"),
            .inspectionFailed(path: "/a", error: "err"),
            .isolatedInTestMode
        ] {
            XCTAssertFalse(obs.statusCode.isEmpty)
            XCTAssertFalse(obs.summaryText.isEmpty)
            _ = obs.canInstallSafely
        }
    }
    func makeFixtureInstance(id: String, port: Int, executable: String) -> InstanceDefinition {
        InstanceDefinition(
            id: id,
            name: id.capitalized,
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "localhost"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: port),
            executableOverride: executable
        )
    }

    func assertMidSizeReplayBehavior(
        client: ControlSocketClient,
        socketURL: URL,
        hits: LockedCounter
    ) throws {
        let req = ControlRPCRequest(requestId: "mid-1", command: "start", arguments: ["--mid", "--json"])
        let first = try client.send(request: req, socketURL: socketURL, timeoutSec: 2.0)
        XCTAssertEqual(first.exitCode, 0)
        XCTAssertEqual(first.stdout.count, 90_000)
        XCTAssertEqual(hits.value, 1)

        let dup = try client.send(request: req, socketURL: socketURL, timeoutSec: 2.0)
        XCTAssertEqual(dup.exitCode, 1)
        XCTAssertTrue(dup.stdout.contains("RESULT_UNAVAILABLE"))
        XCTAssertTrue(dup.stdout.contains("\"replayAvailable\":false"))
        try assertExactFiveEnvelopeKeys(dup.stdout)
        XCTAssertEqual(hits.value, 1)

        let status = try client.send(
            request: ControlRPCRequest(command: "request.status", arguments: ["mid-1", "--json"]),
            socketURL: socketURL,
            timeoutSec: 2.0
        )
        XCTAssertEqual(status.exitCode, 0)
        XCTAssertTrue(status.stdout.contains("\"exitCode\":0"))
        XCTAssertTrue(status.stdout.contains("\"replayAvailable\":false"))

        // Plain-text unavailable replay branch.
        let plainReq = ControlRPCRequest(requestId: "mid-plain", command: "start", arguments: ["--mid"])
        XCTAssertEqual(try client.send(request: plainReq, socketURL: socketURL, timeoutSec: 2.0).exitCode, 0)
        let plainDup = try client.send(request: plainReq, socketURL: socketURL, timeoutSec: 2.0)
        XCTAssertEqual(plainDup.exitCode, 1)
        XCTAssertTrue(plainDup.stderr.contains("RESULT_UNAVAILABLE"))
    }

    func assertOversizeWireCachingBehavior(
        client: ControlSocketClient,
        socketURL: URL,
        hits: LockedCounter
    ) throws {
        let before = hits.value
        let req = ControlRPCRequest(requestId: "huge-mut", command: "start", arguments: ["--huge", "--json"])
        let first = try client.send(request: req, socketURL: socketURL, timeoutSec: 2.0)
        XCTAssertEqual(first.exitCode, 1)
        XCTAssertTrue(first.stdout.contains("\"ok\":false"))
        XCTAssertEqual(hits.value, before + 1)

        let dup = try client.send(request: req, socketURL: socketURL, timeoutSec: 2.0)
        XCTAssertEqual(dup.exitCode, 1)
        XCTAssertEqual(dup.stdout, first.stdout)
        XCTAssertEqual(hits.value, before + 1)

        let status = try client.send(
            request: ControlRPCRequest(command: "request.status", arguments: ["huge-mut", "--json"]),
            socketURL: socketURL,
            timeoutSec: 2.0
        )
        XCTAssertEqual(status.exitCode, 0)
        XCTAssertTrue(status.stdout.contains("\"exitCode\":1"))
    }

    func assertExactFiveEnvelopeKeys(_ raw: String) throws {
        let data = try XCTUnwrap(raw.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8))
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), Set(["ok", "command", "generatedAt", "data", "error"]))
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
}

private final class StreamCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return items }
    func append(_ line: String) { lock.lock(); items.append(line); lock.unlock() }
}
