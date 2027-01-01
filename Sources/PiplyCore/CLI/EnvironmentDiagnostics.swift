import Darwin
import Foundation

public struct PluginSummaryItem: Sendable, Codable {
    public let id: String
    public let name: String
    public let source: PluginSourceKind
    public let isTrusted: Bool
    public let manifestSHA256: String
}

public enum CLISymlinkObservation: Sendable, Equatable {
    case missing(targetDir: String)
    case piplyOwned(path: String, destination: String)
    case foreignSymlink(path: String, destination: String)
    case conflictFile(path: String)
    case conflictDirectory(path: String)
    case inspectionFailed(path: String, error: String)
    case isolatedInTestMode

    public var statusCode: String {
        switch self {
        case .missing: return "missing"
        case .piplyOwned: return "linked"
        case .foreignSymlink: return "conflict_foreign_symlink"
        case .conflictFile: return "conflict_file"
        case .conflictDirectory: return "conflict_directory"
        case .inspectionFailed: return "inspection_failed"
        case .isolatedInTestMode: return "isolated_test_mode"
        }
    }

    public var summaryText: String {
        switch self {
        case let .missing(dir):
            return "Not installed (will link \(dir)/piply)"
        case let .piplyOwned(path, dest):
            return "\(path) -> \(dest)"
        case let .foreignSymlink(path, dest):
            return "Conflict: external symlink \(path) -> \(dest)"
        case let .conflictFile(path):
            return "Conflict: regular file exists at \(path)"
        case let .conflictDirectory(path):
            return "Conflict: directory exists at \(path)"
        case let .inspectionFailed(path, error):
            return "Unable to inspect \(path): \(error)"
        case .isolatedInTestMode:
            return "Isolated (PIPLY_TEST_MODE=1)"
        }
    }

    public var canInstallSafely: Bool {
        switch self {
        case .missing, .piplyOwned: return true
        case .foreignSymlink, .conflictFile, .conflictDirectory, .inspectionFailed, .isolatedInTestMode: return false
        }
    }
}

/// Shared live environment diagnostics snapshot used by both CLI `doctor` and UI Diagnostics page (P3-03).
public struct EnvironmentDiagnosticsSnapshot: Sendable, Codable, Equatable {
    public let configRoot: String
    public let rootDirectoryMode: String
    public let rootDirectoryPrivate: Bool
    public let socketPath: String
    public let socketPathValid: Bool
    public let socketExists: Bool
    public let onlineOwnerReachable: Bool
    public let cliSymlinkStatus: String

    /// Inert initial placeholder so `@MainActor` UI init never performs blocking disk/socket I/O (P2-03).
    public static func placeholder(paths: ConfigPaths) -> EnvironmentDiagnosticsSnapshot {
        EnvironmentDiagnosticsSnapshot(
            configRoot: paths.rootURL.path,
            rootDirectoryMode: "pending",
            rootDirectoryPrivate: false,
            socketPath: paths.socketURL.path,
            socketPathValid: true,
            socketExists: false,
            onlineOwnerReachable: false,
            cliSymlinkStatus: paths.isTestMode ? "isolated_test_mode" : "pending"
        )
    }

    public static func inspect(
        paths: ConfigPaths,
        expectedCLIPath: String? = nil,
        knownOnlineOwner: Bool? = nil
    ) -> EnvironmentDiagnosticsSnapshot {
        var info = stat()
        let rootMode: String
        let rootPrivate: Bool
        if lstat(paths.rootURL.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR {
            let masked = info.st_mode & 0o7777
            rootMode = String(format: "%04o", masked)
            rootPrivate = masked == 0o700 && info.st_uid == getuid()
        } else {
            rootMode = "absent"
            rootPrivate = false
        }
        let sockValid = (try? ControlSocketSecurity.validateSocketPath(paths.socketURL)) != nil
        var sinfo = stat()
        let sockExists = lstat(paths.socketURL.path, &sinfo) == 0 && (sinfo.st_mode & S_IFMT) == S_IFSOCK
        let online: Bool
        if let knownOnlineOwner {
            online = sockValid && sockExists && knownOnlineOwner
        } else {
            online = sockValid && sockExists && ControlSocketClient().ping(socketURL: paths.socketURL, timeoutSec: 0.3)
        }
        let linkObs: CLISymlinkObservation
        if paths.isTestMode {
            linkObs = .isolatedInTestMode
        } else {
            let expected = expectedCLIPath ?? defaultExpectedCLIPath()
            linkObs = inspectCLISymlink(
                directories: Self.defaultCLISymlinkDirectories,
                expectedDestination: expected
            )
        }
        return EnvironmentDiagnosticsSnapshot(
            configRoot: paths.rootURL.path,
            rootDirectoryMode: rootMode,
            rootDirectoryPrivate: rootPrivate,
            socketPath: paths.socketURL.path,
            socketPathValid: sockValid,
            socketExists: sockExists,
            onlineOwnerReachable: online,
            cliSymlinkStatus: linkObs.statusCode
        )
    }

    public static var defaultCLISymlinkDirectories: [String] {
        [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin").path
        ]
    }

    /// Resolves the companion `Contents/MacOS/piply` path for custom `.app` install locations (R3-P3-01).
    public static func defaultExpectedCLIPath(
        bundleURL: URL = Bundle.main.bundleURL,
        argv0: String? = CommandLine.arguments.first
    ) -> String {
        if bundleURL.pathExtension == "app" {
            return bundleURL.appendingPathComponent("Contents/MacOS/piply").standardizedFileURL.path
        }
        if let argv0, !argv0.isEmpty {
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let resolved = URL(fileURLWithPath: canonicalPath(argv0, relativeTo: cwd))
            let macOSDir = resolved.deletingLastPathComponent()
            let contentsDir = macOSDir.deletingLastPathComponent()
            let appBundle = contentsDir.deletingLastPathComponent()
            if macOSDir.lastPathComponent == "MacOS",
               contentsDir.lastPathComponent == "Contents",
               appBundle.pathExtension == "app" {
                return macOSDir.appendingPathComponent("piply").standardizedFileURL.path
            }
        }
        return "/Applications/Piply.app/Contents/MacOS/piply"
    }

    /// Inspects candidate directories using parent-relative symlink resolution (never process CWD).
    public static func inspectCLISymlink(
        directories: [String],
        expectedDestination: String
    ) -> CLISymlinkObservation {
        for dir in directories {
            let link = "\(dir)/piply"
            if let obs = inspectSingleLink(path: link, expectedDestination: expectedDestination) {
                return obs
            }
        }
        let targetDir = directories.first { FileManager.default.fileExists(atPath: $0) }
            ?? directories.first ?? "/opt/homebrew/bin"
        return .missing(targetDir: targetDir)
    }

    private static func inspectSingleLink(path: String, expectedDestination: String) -> CLISymlinkObservation? {
        var info = stat()
        if lstat(path, &info) != 0 {
            if errno == ENOENT { return nil }
            return .inspectionFailed(path: path, error: String(cString: strerror(errno)))
        }
        let mode = info.st_mode & S_IFMT
        if mode == S_IFLNK {
            guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
                return .inspectionFailed(path: path, error: "Could not resolve symlink target.")
            }
            let linkParent = URL(fileURLWithPath: path).deletingLastPathComponent()
            if canonicalPath(dest, relativeTo: linkParent) == canonicalPath(expectedDestination, relativeTo: nil) {
                return .piplyOwned(path: path, destination: dest)
            }
            return .foreignSymlink(path: path, destination: dest)
        }
        return mode == S_IFDIR ? .conflictDirectory(path: path) : .conflictFile(path: path)
    }

    private static func canonicalPath(_ path: String, relativeTo base: URL?) -> String {
        let url: URL
        if path.hasPrefix("/") || base == nil {
            url = URL(fileURLWithPath: path)
        } else if let base {
            url = URL(fileURLWithPath: path, relativeTo: base)
        } else {
            url = URL(fileURLWithPath: path)
        }
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

public struct DoctorReport: Sendable, Codable {
    public let version: String
    public let configRoot: String
    public let rootDirectoryMode: String
    public let rootDirectoryPrivate: Bool
    public let socketPathValid: Bool
    public let socketExists: Bool
    public let onlineOwnerReachable: Bool
    public let cliSymlinkStatus: String
    public let pluginCount: Int
    public let instanceCount: Int
}
