import Darwin
import Foundation
@testable import PiplyCore
import XCTest

final class CoreFoundationTests: XCTestCase {
    private var tempRoot: URL?

    private var root: URL {
        tempRoot ?? URL(fileURLWithPath: "/tmp")
    }

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: "/tmp/piply-cf-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)
        tempRoot = dir
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testConfigPathsResolutionAndGuards() throws {
        let valid = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        XCTAssertLessThanOrEqual(valid.socketURL.path.utf8.count, 103)
        XCTAssertTrue(valid.isTestMode)
        XCTAssertTrue(valid.pidStateURL(for: "us1").path.hasSuffix("us1.pid.json"))
        XCTAssertTrue(valid.generationURL(for: "us1").path.hasSuffix("us1.gen"))
        XCTAssertTrue(valid.renderedConfigURL(for: "us1", generation: 2, ext: "toml").path.hasSuffix("gen-2.toml"))
        XCTAssertTrue(valid.renderedConfigURL(for: "us1", generation: 1, ext: "").path.hasSuffix("gen-1.conf"))
        XCTAssertTrue(valid.logFileURL(for: "us1").path.hasSuffix("us1.log"))

        let defaultNonTest = try ConfigPaths.resolve(explicitRoot: nil, env: [:])
        XCTAssertFalse(defaultNonTest.isTestMode)
        XCTAssertFalse(defaultNonTest.isCustomRoot)

        XCTAssertThrowsError(try ConfigPaths.resolve(explicitRoot: nil, env: ["PIPLY_TEST_MODE": "1"]))
        XCTAssertThrowsError(try ConfigPaths.resolve(explicitRoot: "/Users/outside", env: ["PIPLY_TEST_MODE": "1"]))

        let tooLong = "/tmp/" + String(repeating: "a", count: 100)
        XCTAssertThrowsError(try ConfigPaths.resolve(explicitRoot: tooLong, env: ["PIPLY_TEST_MODE": "1"])) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .socketPathTooLong)
        }
        XCTAssertThrowsError(
            try ConfigPaths.resolve(explicitRoot: "/tmp/piply\0bad", env: ["PIPLY_TEST_MODE": "1"])
        ) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .invalidArgs)
        }
    }

    func testFileSecurityPermissionsAndContainment() throws {
        let file600 = root.appendingPathComponent("ok600.toml")
        try Data("a".utf8).write(to: file600)
        chmod(file600.path, 0o600)
        XCTAssertNoThrow(try FileSecurity.validatePrivateRegularFile(at: file600))

        let file400 = root.appendingPathComponent("ok400.toml")
        try Data("a".utf8).write(to: file400)
        chmod(file400.path, 0o400)
        XCTAssertNoThrow(try FileSecurity.validatePrivateRegularFile(at: file400))

        let file444 = root.appendingPathComponent("bad444.toml")
        try Data("a".utf8).write(to: file444)
        chmod(file444.path, 0o444)
        XCTAssertThrowsError(try FileSecurity.validatePrivateRegularFile(at: file444)) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .permissionDenied)
        }

        let sym = root.appendingPathComponent("sym.toml")
        try FileManager.default.createSymbolicLink(at: sym, withDestinationURL: file600)
        XCTAssertThrowsError(try FileSecurity.validatePrivateRegularFile(at: sym)) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .permissionDenied)
        }

        let missing = root.appendingPathComponent("missing.toml")
        XCTAssertThrowsError(try FileSecurity.validatePrivateRegularFile(at: missing)) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .notFound)
        }

        XCTAssertThrowsError(try FileSecurity.createPrivateDirectory(at: file600))
        let looseDir = root.appendingPathComponent("loose")
        try FileManager.default.createDirectory(at: looseDir, withIntermediateDirectories: true)
        chmod(looseDir.path, 0o755)
        try FileSecurity.createPrivateDirectory(at: looseDir)
        var info = stat()
        XCTAssertEqual(lstat(looseDir.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o7777, 0o700)

        let inside = root.appendingPathComponent("sub/file.txt")
        let contained = try FileSecurity.validateContainedPath(inside, inside: root)
        XCTAssertTrue(contained.path.hasPrefix(root.standardizedFileURL.resolvingSymlinksInPath().path))
        let outside = URL(fileURLWithPath: "/etc/hosts")
        XCTAssertThrowsError(try FileSecurity.validateContainedPath(outside, inside: root))
    }

    func testAtomicWriterAndFileLock() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        try paths.ensureDirectories()
        let nested = root.appendingPathComponent("sub/secret.json")
        try AtomicFileWriter.writePrivate(Data("{\"ok\":true}".utf8), to: nested)
        var fileStat = stat()
        XCTAssertEqual(lstat(nested.path, &fileStat), 0)
        XCTAssertEqual(fileStat.st_mode & 0o7777, 0o600)

        let held = try FileLock.acquire(at: paths.ownerLockURL, nonBlocking: true)
        XCTAssertNotNil(held)
        XCTAssertNil(try FileLock.acquire(at: paths.ownerLockURL, nonBlocking: true))
        held?.release()

        let result = try FileLock.withLock(at: paths.ownerLockURL) {
            try FileLock.withLock(at: paths.registryLockURL) {
                try FileLock.withLock(at: paths.instanceLockURL(for: "us1")) {
                    42
                }
            }
        }
        XCTAssertEqual(result, 42)
    }

    func testConfigStorePersistenceAndGuards() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let store = ConfigStore(paths: paths)
        var updated = try store.load()
        updated.quitPolicy = .detach
        try store.save(updated)
        XCTAssertEqual(try store.load().quitPolicy, .detach)

        try AtomicFileWriter.writePrivate(Data("{\"schemaVersion\":99}".utf8), to: paths.configFileURL)
        XCTAssertThrowsError(try store.load()) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .unsupportedSchemaVersion)
        }
        XCTAssertThrowsError(try store.save(updated)) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .unsupportedSchemaVersion)
        }

        try AtomicFileWriter.writePrivate(Data("{not-json".utf8), to: paths.configFileURL)
        XCTAssertThrowsError(try store.load()) { err in
            XCTAssertEqual((err as? PiplyError)?.code, .corruptData)
        }
    }

    func testInstanceStoreCRUD() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let store = InstanceStore(paths: paths)
        let cfgFile = root.appendingPathComponent("us1.toml")
        try AtomicFileWriter.writePrivate(Data("socks-listen = \"127.0.0.1:10808\"\n".utf8), to: cfgFile)

        let inst1 = InstanceDefinition(
            id: "us1",
            name: "US 1",
            pluginId: "yamabiko",
            configSource: .externalConfig(ExternalConfigSource(path: cfgFile.path)),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 10808),
            metricsEndpoint: HostPort(host: "127.0.0.1", port: 19302),
            controlEndpoint: .unixSocket("/tmp/piply-us1.sock"),
            bindPolicy: .loopbackOnly
        )
        try store.upsert(inst1)
        XCTAssertEqual(try store.list().count, 1)
        try store.setDesiredState(id: "us1", state: .running)
        XCTAssertEqual(try store.get(id: "us1")?.desiredState, .running)
        XCTAssertThrowsError(try store.setDesiredState(id: "nope", state: .stopped))

        var updated = inst1
        updated.name = "US 1 Updated"
        try store.upsert(updated)
        XCTAssertEqual(try store.get(id: "us1")?.name, "US 1 Updated")

        _ = try store.remove(id: "us1")
        XCTAssertTrue(try store.list().isEmpty)
        XCTAssertThrowsError(try store.remove(id: "us1"))
    }

    func testInstanceStoreEndpointConflicts() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let store = InstanceStore(paths: paths)
        let inst1 = InstanceDefinition(
            id: "us1",
            name: "US 1",
            pluginId: "yamabiko",
            configSource: .none(arguments: [:]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 10808),
            metricsEndpoint: HostPort(host: "127.0.0.1", port: 19302),
            controlEndpoint: .unixSocket("/tmp/piply-us1.sock")
        )
        try store.upsert(inst1)

        let socksDup = InstanceDefinition(
            id: "us2",
            name: "US 2",
            pluginId: "yamabiko",
            configSource: .none(arguments: [:]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 10808)
        )
        XCTAssertThrowsError(try store.upsert(socksDup))

        let metricsDup = InstanceDefinition(
            id: "us2",
            name: "US 2",
            pluginId: "yamabiko",
            configSource: .none(arguments: [:]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 10809),
            metricsEndpoint: HostPort(host: "127.0.0.1", port: 19302)
        )
        XCTAssertThrowsError(try store.upsert(metricsDup))

        let ctrlDup = InstanceDefinition(
            id: "us2",
            name: "US 2",
            pluginId: "yamabiko",
            configSource: .none(arguments: [:]),
            socksEndpoint: HostPort(host: "127.0.0.1", port: 10809),
            controlEndpoint: .unixSocket("/tmp/piply-us1.sock")
        )
        XCTAssertThrowsError(try store.upsert(ctrlDup))
    }

    func testInstanceAndTrustStoreSchemaErrors() throws {
        let paths = try ConfigPaths.resolve(explicitRoot: root.path, env: ["PIPLY_TEST_MODE": "1"])
        let store = InstanceStore(paths: paths)
        try AtomicFileWriter.writePrivate(Data("{\"schemaVersion\":99}".utf8), to: paths.instancesFileURL)
        XCTAssertThrowsError(try store.loadFile())
        try AtomicFileWriter.writePrivate(Data("{bad".utf8), to: paths.instancesFileURL)
        XCTAssertThrowsError(try store.loadFile())

        let trust = TrustStore(paths: paths)
        XCTAssertTrue(try trust.load().entries.isEmpty)
        try trust.saveEntry(PluginTrustEntry(
            pluginId: "custom",
            manifestSHA256: "abc",
            resolvedExecutable: "/usr/bin/true",
            trustedAtEpochSec: 100
        ))
        XCTAssertEqual(try trust.load().entries["custom"]?.manifestSHA256, "abc")
        try AtomicFileWriter.writePrivate(Data("{\"schemaVersion\":99}".utf8), to: paths.trustFileURL)
        XCTAssertThrowsError(try trust.load())
        try AtomicFileWriter.writePrivate(Data("{bad".utf8), to: paths.trustFileURL)
        XCTAssertThrowsError(try trust.load())
    }
}
