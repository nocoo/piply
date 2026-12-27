import Darwin
import Foundation

public struct ConfigPaths: Sendable, Equatable {
    public static let maxSocketPathUTF8Bytes = 103

    public let rootURL: URL
    public let logDirectoryURL: URL
    public let isTestMode: Bool
    public let isCustomRoot: Bool

    public var configFileURL: URL { rootURL.appendingPathComponent("config.json") }
    public var instancesFileURL: URL { rootURL.appendingPathComponent("instances.json") }
    public var trustFileURL: URL { rootURL.appendingPathComponent("trust.json") }
    public var acceptedUpgradesURL: URL { rootURL.appendingPathComponent("accepted-upgrades.json") }
    public var pluginsDirectoryURL: URL { rootURL.appendingPathComponent("plugins", isDirectory: true) }
    public var locksDirectoryURL: URL { rootURL.appendingPathComponent("locks", isDirectory: true) }
    public var runtimeDirectoryURL: URL { rootURL.appendingPathComponent("runtime", isDirectory: true) }
    public var socketURL: URL { rootURL.appendingPathComponent("piply.sock") }

    public var ownerLockURL: URL { locksDirectoryURL.appendingPathComponent("owner.lock") }
    public var registryLockURL: URL { locksDirectoryURL.appendingPathComponent("registry.lock") }

    public func instanceLockURL(for instanceId: String) -> URL {
        locksDirectoryURL.appendingPathComponent("inst-\(instanceId).lock")
    }

    public func pidStateURL(for instanceId: String) -> URL {
        runtimeDirectoryURL.appendingPathComponent("\(instanceId).pid.json")
    }

    public func generationURL(for instanceId: String) -> URL {
        runtimeDirectoryURL.appendingPathComponent("\(instanceId).gen")
    }

    public func renderedConfigURL(for instanceId: String, generation: Int, ext: String) -> URL {
        let dir = runtimeDirectoryURL.appendingPathComponent(instanceId, isDirectory: true)
        let suffix = ext.isEmpty ? "conf" : ext
        return dir.appendingPathComponent("gen-\(generation).\(suffix)")
    }

    public func logFileURL(for instanceId: String) -> URL {
        logDirectoryURL.appendingPathComponent("\(instanceId).log")
    }

    public static func resolve(
        explicitRoot: String? = nil,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> ConfigPaths {
        let testMode = env["PIPLY_TEST_MODE"] == "1"
        let rawRoot = explicitRoot ?? env["PIPLY_CONFIG_DIR"]
        let (canonicalRoot, isCustom) = try resolveRoot(rawRoot: rawRoot, testMode: testMode)
        try validateSocketPath(root: canonicalRoot)
        let logDir = (isCustom || testMode)
            ? canonicalRoot.appendingPathComponent("logs", isDirectory: true)
            : URL(fileURLWithPath: "\(NSHomeDirectory())/Library/Logs/Piply", isDirectory: true)
        return ConfigPaths(
            rootURL: canonicalRoot,
            logDirectoryURL: logDir,
            isTestMode: testMode,
            isCustomRoot: isCustom
        )
    }

    private static func resolveRoot(rawRoot: String?, testMode: Bool) throws -> (URL, Bool) {
        if testMode && (rawRoot == nil || rawRoot?.isEmpty == true) {
            throw PiplyError(
                code: .invalidArgs,
                message: "PIPLY_TEST_MODE=1 requires an explicit isolated --config-dir or PIPLY_CONFIG_DIR."
            )
        }
        let isCustom = rawRoot != nil && rawRoot?.isEmpty == false
        let chosenPath: String
        if let rawRoot, !rawRoot.isEmpty {
            guard !rawRoot.contains("\0"), !rawRoot.contains("\n") else {
                throw PiplyError(code: .invalidArgs, message: "Config root path contains forbidden control bytes.")
            }
            chosenPath = (rawRoot as NSString).expandingTildeInPath
        } else {
            chosenPath = "\(NSHomeDirectory())/Library/Application Support/Piply"
        }
        let canonical = URL(fileURLWithPath: chosenPath).standardizedFileURL
        if testMode {
            let resolved = canonical.resolvingSymlinksInPath().path
            let tmpBase = URL(fileURLWithPath: NSTemporaryDirectory())
                .standardizedFileURL.resolvingSymlinksInPath().path
            let okPrefix = resolved.hasPrefix("/tmp/")
                || resolved.hasPrefix("/private/tmp/")
                || resolved.hasPrefix(tmpBase.hasSuffix("/") ? tmpBase : tmpBase + "/")
            guard okPrefix else {
                throw PiplyError(
                    code: .invalidArgs,
                    message: "PIPLY_TEST_MODE=1 forbids config root outside temporary directory: '\(resolved)'."
                )
            }
        }
        return (canonical, isCustom)
    }

    private static func validateSocketPath(root: URL) throws {
        let sockPath = root.appendingPathComponent("piply.sock").path
        guard !sockPath.contains("\0") else {
            throw PiplyError(code: .invalidArgs, message: "Socket path contains embedded NUL.")
        }
        guard sockPath.utf8.count <= maxSocketPathUTF8Bytes else {
            throw PiplyError(
                code: .socketPathTooLong,
                message: "Control socket path '\(sockPath)' is \(sockPath.utf8.count) UTF-8 bytes (max 103)."
            )
        }
    }

    public func ensureDirectories() throws {
        let dirs = [rootURL, locksDirectoryURL, runtimeDirectoryURL, logDirectoryURL, pluginsDirectoryURL]
        for dir in dirs {
            try FileSecurity.createPrivateDirectory(at: dir)
        }
    }
}
