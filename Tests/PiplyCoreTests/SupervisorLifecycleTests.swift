import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class SupervisorLifecycleTests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-sup-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testSupervisorStartAdoptStopAndDetachLifecycle() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let script = root.appendingPathComponent("fake-yamabiko.sh")
        try Data("#!/bin/bash\necho 'yamabiko: the exit takes streams' >> \"$4\"\nsleep 30\n".utf8).write(to: script)
        chmod(script.path, 0o755)

        let cfg = root.appendingPathComponent("node1.toml")
        try AtomicFileWriter.writePrivate(Data("socks-listen = \"127.0.0.1:45808\"\n".utf8), to: cfg)

        let store = InstanceStore(paths: paths)
        let inst = InstanceDefinition(
            id: "node1",
            name: "Node 1",
            pluginId: "yamabiko",
            configSource: .externalConfig(ExternalConfigSource(path: cfg.path)),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45808),
            bindPolicy: .loopbackOnly,
            executableOverride: script.path
        )
        try store.upsert(inst)

        let sup1 = InstanceSupervisor(paths: paths, ownerTag: "cli")
        let started = try sup1.start(instanceId: "node1")
        XCTAssertEqual(started.state, .running)
        let childPid = try XCTUnwrap(started.pid)
        defer { _ = kill(childPid, SIGKILL) }

        // Detach leaves running process alive; a second supervisor (app) adopts it without ECHILD clearing it.
        sup1.shutdownAll(policy: .detach)
        let sup2 = InstanceSupervisor(paths: paths, ownerTag: "app")
        try sup2.reconcileOnStartup()
        Thread.sleep(forTimeInterval: 0.12)
        let snap = sup2.snapshot(instance: inst)
        XCTAssertEqual(snap.observedState, .running)
        XCTAssertEqual(snap.pid, childPid)

        // Stop shuts down the adopted process cleanly.
        try sup2.stop(instanceId: "node1", timeoutSec: 2)
        XCTAssertEqual(sup2.snapshot(instance: inst).observedState, .stopped)
    }

    func testSupervisorTemplateRenderAndAppDirectChildReap() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let script = root.appendingPathComponent("short-runner.sh")
        try Data("#!/bin/bash\nsleep 20\n".utf8).write(to: script)
        chmod(script.path, 0o755)

        let store = InstanceStore(paths: paths)
        let inst = InstanceDefinition(
            id: "tpl1",
            name: "Template 1",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45809),
            metricsEndpoint: HostPort(host: "127.0.0.1", port: 45810),
            controlEndpoint: .unixSocket(root.appendingPathComponent("c.sock").path),
            bindPolicy: .loopbackOnly,
            executableOverride: script.path
        )
        try store.upsert(inst)

        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        let rec = try sup.start(instanceId: "tpl1")
        let renderedPath = try XCTUnwrap(rec.renderedConfigPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: renderedPath))

        // Idempotent second start returns existing live record.
        let again = try sup.start(instanceId: "tpl1")
        XCTAssertEqual(again.pid, rec.pid)

        // Graceful quit hook path.
        var hookCalled = false
        try sup.stop(instanceId: "tpl1", timeoutSec: 2) { state in
            hookCalled = true
            if let pid = state.pid { _ = kill(pid, SIGTERM) }
            return true
        }
        XCTAssertTrue(hookCalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: renderedPath))
    }

    func testSupervisorRejectsBadConfigModeAndQuarantinesStaleStarting() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)

        let looseCfg = root.appendingPathComponent("loose.toml")
        try Data("socks-listen = \"127.0.0.1:45811\"\n".utf8).write(to: looseCfg)
        chmod(looseCfg.path, 0o444)

        let inst = InstanceDefinition(
            id: "badperm",
            name: "Bad Perm",
            pluginId: "yamabiko",
            configSource: .externalConfig(ExternalConfigSource(path: looseCfg.path)),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45811),
            executableOverride: "/usr/bin/true"
        )
        try store.upsert(inst)
        let sup = InstanceSupervisor(paths: paths)
        XCTAssertThrowsError(try sup.start(instanceId: "badperm")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .permissionDenied)
        }

        // Write a stale starting placeholder (>5s old) and verify startup reconciliation quarantines it.
        let stale = RuntimePidState(
            instanceId: "badperm",
            state: .starting,
            operationId: "op1",
            generation: 1,
            owner: "cli",
            pid: nil,
            pgid: nil,
            sid: nil,
            uid: nil,
            executablePath: nil,
            expectedExecutablePath: "/usr/bin/true",
            startTimeEpochUs: nil,
            logPath: paths.logFileURL(for: "badperm").path,
            logStartOffset: 0,
            renderedConfigPath: nil,
            pluginSource: .builtIn,
            manifestSHA256: "abc",
            startedAtEpochSec: Date().timeIntervalSince1970 - 30
        )
        let data = try JSONEncoder().encode(stale)
        try AtomicFileWriter.writePrivate(data, to: paths.pidStateURL(for: "badperm"))
        try sup.reconcileOnStartup()
        XCTAssertEqual(sup.snapshot(instance: inst).observedState, .ambiguous)
        XCTAssertThrowsError(try sup.start(instanceId: "badperm")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .ambiguousTarget)
        }
    }

    func testSupervisorFailsClosedOnForbiddenWildcardBind() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let script = root.appendingPathComponent("sleepy.sh")
        try Data("#!/bin/bash\nsleep 20\n".utf8).write(to: script)
        chmod(script.path, 0o755)

        let store = InstanceStore(paths: paths)
        let inst = InstanceDefinition(
            id: "wild1",
            name: "Wild 1",
            pluginId: "yamabiko",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45815),
            bindPolicy: .loopbackOnly,
            executableOverride: script.path
        )
        try store.upsert(inst)

        let fakeInspector = WildcardMockInspector()
        let sup = InstanceSupervisor(paths: paths, inspector: fakeInspector, ownerTag: "app")
        XCTAssertThrowsError(try sup.start(instanceId: "wild1")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .forbiddenBind)
        }
        XCTAssertNil(try sup.readPidState(instanceId: "wild1"))
    }

    func testChildReaperDirectExitSignaledAndAdoptedExitCallbacks() throws {
        let reaper = ChildReaper()
        let spawner = GatedSpawner()
        let inspector = DarwinProcessInspector()
        let logURL = root.appendingPathComponent("reap.log")

        let directDone = expectation(description: "direct child exited")
        let pending = try spawner.begin(request: GatedSpawnRequest(
            executablePath: "/usr/bin/true",
            arguments: ["/usr/bin/true"],
            workingDirectory: root.path,
            environment: ["PATH": "/usr/bin:/bin"],
            logPath: logURL.path,
            discardStdio: true
        ))
        try spawner.commit(pending: pending)
        let ident = inspector.liveIdentity(pid: pending.pid) ?? ProcessIdentity(
            pid: pending.pid,
            pgid: pending.pid,
            sid: pending.pid,
            uid: getuid(),
            startTimeEpochUs: 1,
            executablePath: "/usr/bin/true"
        )
        reaper.watchDirectChild(instanceId: "d1", generation: 1, identity: ident) { _, _, _, _ in
            directDone.fulfill()
        }
        wait(for: [directDone], timeout: 2.0)

        let adoptedDone = expectation(description: "adopted child exited")
        let pending2 = try spawner.begin(request: GatedSpawnRequest(
            executablePath: "/bin/sleep",
            arguments: ["/bin/sleep", "5"],
            workingDirectory: root.path,
            environment: ["PATH": "/usr/bin:/bin"],
            logPath: logURL.path,
            discardStdio: true
        ))
        try spawner.commit(pending: pending2)
        let ident2 = try XCTUnwrap(inspector.liveIdentity(pid: pending2.pid))
        reaper.watchAdoptedProcess(instanceId: "a1", generation: 1, identity: ident2) { _, _, _, kind in
            XCTAssertEqual(kind, .adoptedExitedUnknownStatus)
            adoptedDone.fulfill()
        }
        _ = kill(pending2.pid, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(pending2.pid, &status, 0)
        wait(for: [adoptedDone], timeout: 2.0)
        reaper.cancelAll()
    }

    func testSupervisorNoneConfigPortConflictShutdownAndInspectorEdges() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let script = root.appendingPathComponent("fake-ssh.sh")
        try Data("#!/bin/bash\necho ready\nsleep 20\n".utf8).write(to: script)
        chmod(script.path, 0o755)

        let store = InstanceStore(paths: paths)
        let inst = InstanceDefinition(
            id: "ssh1",
            name: "SSH 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45819),
            executableOverride: script.path
        )
        try store.upsert(inst)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        XCTAssertEqual(sup.snapshot(instance: inst).observedState, .stopped)
        _ = try sup.start(instanceId: "ssh1")
        sup.shutdownAll(policy: .stop)
        XCTAssertEqual(sup.snapshot(instance: inst).observedState, .stopped)
        XCTAssertNoThrow(try sup.stop(instanceId: "ssh1"))
        XCTAssertThrowsError(try sup.start(instanceId: "missing"))

        let missingTail = try LogSinkManager.readTail(
            logURL: root.appendingPathComponent("absent.log"),
            redactor: LogRedactor(patterns: [])
        )
        XCTAssertTrue(missingTail.lines.isEmpty)

        let inspector = DarwinProcessInspector()
        XCTAssertNil(inspector.liveIdentity(pid: -1))
        XCTAssertTrue(inspector.listeningSockets(pid: -1).isEmpty)
        XCTAssertNil(inspector.reversedPeerTCPTuple(clientFd: -1))
        XCTAssertNil(inspector.unixPeerCredentials(fd: -1))
    }

    func testSupervisorAutoReapGenerationBumpAndBadConfigMode() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)

        let fast = InstanceDefinition(
            id: "fast1",
            name: "Fast Exit",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45821),
            executableOverride: "/usr/bin/true"
        )
        try store.upsert(fast)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")
        let rec1 = try sup.start(instanceId: "fast1")
        XCTAssertEqual(rec1.generation, 1)
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline, (try? sup.readPidState(instanceId: "fast1")) != nil {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertNil(try sup.readPidState(instanceId: "fast1"))

        let rec2 = try sup.start(instanceId: "fast1")
        XCTAssertEqual(rec2.generation, 2)

        let badMode = InstanceDefinition(
            id: "badmode",
            name: "Bad Mode",
            pluginId: "ssh-socks",
            configSource: .template(TemplateConfigSource(variables: [:])),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 45822),
            executableOverride: "/usr/bin/true"
        )
        try store.upsert(badMode)
        XCTAssertThrowsError(try sup.start(instanceId: "badmode")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .invalidArgs)
        }
    }

    func testSupervisorPortConflictAndIPv6Inspection() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let store = InstanceStore(paths: paths)
        let sup = InstanceSupervisor(paths: paths, ownerTag: "app")

        let (srvFd, port6) = try openLoopbackIPv6Listener()
        defer { close(srvFd) }
        let clientFd = try SocketIO.connectTCP(
            endpoint: HostPort(host: "::1", port: port6),
            deadline: Date().addingTimeInterval(2)
        )
        defer { close(clientFd) }
        let accepted = accept(srvFd, nil, nil)
        XCTAssertGreaterThanOrEqual(accepted, 0)
        defer { close(accepted) }

        let inspector = DarwinProcessInspector()
        let reversed = try XCTUnwrap(inspector.reversedPeerTCPTuple(clientFd: clientFd))
        XCTAssertEqual(reversed.family, AF_INET6)
        XCTAssertTrue(inspector.hasEstablishedTCPPeer(pid: getpid(), expectedTuple: reversed))
        XCTAssertTrue(inspector.isListenerOwned(endpoint: HostPort(host: "::1", port: port6), expectedPid: getpid()))

        let conflictInst = InstanceDefinition(
            id: "conf1",
            name: "Conflict 1",
            pluginId: "ssh-socks",
            configSource: .none(arguments: ["ssh_target": "host.local"]),
            socksEndpoint: HostPort(host: "::1", port: port6),
            executableOverride: "/usr/bin/true"
        )
        try store.upsert(conflictInst)
        XCTAssertEqual(sup.snapshot(instance: conflictInst).observedState, .portConflict)
        XCTAssertThrowsError(try sup.start(instanceId: "conf1")) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .portConflict)
        }
    }
}

private extension SupervisorLifecycleTests {
    func openLoopbackIPv6Listener() throws -> (Int32, Int) {
        let srvFd = socket(AF_INET6, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(srvFd, 0)
        var addr6 = sockaddr_in6()
        addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr6.sin6_family = sa_family_t(AF_INET6)
        addr6.sin6_port = 0
        _ = inet_pton(AF_INET6, "::1", &addr6.sin6_addr)
        let bound = withUnsafePointer(to: &addr6) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(srvFd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(srvFd, 4), 0)
        var boundAddr = sockaddr_in6()
        var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(srvFd, $0, &len)
            }
        }
        return (srvFd, Int(UInt16(bigEndian: boundAddr.sin6_port)))
    }
}

private struct WildcardMockInspector: ProcessInspecting {
    private let real = DarwinProcessInspector()

    func liveIdentity(pid: Int32) -> ProcessIdentity? { real.liveIdentity(pid: pid) }

    func listeningSockets(pid: Int32) -> [ListeningSocketInfo] {
        [ListeningSocketInfo(family: AF_INET, address: "0.0.0.0", port: 45815, isLoopback: false, isWildcard: true)]
    }

    func isListenerOwned(endpoint: HostPort, expectedPid: Int32) -> Bool { true }
    func hasEstablishedTCPPeer(pid: Int32, expectedTuple: EstablishedTCPTuple) -> Bool { false }
    func reversedPeerTCPTuple(clientFd: Int32) -> EstablishedTCPTuple? { nil }
    func unixPeerCredentials(fd: Int32) -> UnixPeerCredentials? { nil }
}
