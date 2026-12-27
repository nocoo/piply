import Darwin
import Foundation

public struct PluginSummaryItem: Sendable, Codable {
    public let id: String
    public let name: String
    public let source: PluginSourceKind
    public let isTrusted: Bool
    public let manifestSHA256: String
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

    public static func inspect(paths: ConfigPaths) -> EnvironmentDiagnosticsSnapshot {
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
        let online = sockValid && sockExists && ControlSocketClient().ping(socketURL: paths.socketURL, timeoutSec: 0.3)
        return EnvironmentDiagnosticsSnapshot(
            configRoot: paths.rootURL.path,
            rootDirectoryMode: rootMode,
            rootDirectoryPrivate: rootPrivate,
            socketPath: paths.socketURL.path,
            socketPathValid: sockValid,
            socketExists: sockExists,
            onlineOwnerReachable: online
        )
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
    public let pluginCount: Int
    public let instanceCount: Int
}
