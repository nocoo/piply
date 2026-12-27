import AppKit
import Darwin
import Foundation
import PiplyCore
import ServiceManagement

enum LoginRegistrationStatus: String {
    case enabled = "Enabled"
    case requiresApproval = "Requires Approval in System Settings"
    case notRegistered = "Disabled"
    case unsupportedInDevBuild = "Available only in Piply.app bundle"
    case isolatedInTestMode = "Disabled in test mode"
}

enum CLISymlinkState: Equatable {
    case missing(targetDir: String)
    case piplyOwned(path: String, destination: String)
    case foreignSymlink(path: String, destination: String)
    case conflictFile(path: String)
    case conflictDirectory(path: String)
    case inspectionFailed(path: String, error: String)
    case isolatedInTestMode

    var summaryText: String {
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

    var canInstallSafely: Bool {
        switch self {
        case .missing, .piplyOwned: return true
        case .foreignSymlink, .conflictFile, .conflictDirectory, .inspectionFailed, .isolatedInTestMode: return false
        }
    }
}

@MainActor
final class LoginItemService {
    static let shared = LoginItemService()

    private static var isTestMode: Bool {
        ProcessInfo.processInfo.environment["PIPLY_TEST_MODE"] == "1"
    }

    private var isAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    func currentStatus() -> LoginRegistrationStatus {
        if Self.isTestMode { return .isolatedInTestMode }
        guard isAppBundle else { return .unsupportedInDevBuild }
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        default: return .notRegistered
        }
    }

    func apply(enabled: Bool) -> Result<LoginRegistrationStatus, PiplyError> {
        if Self.isTestMode {
            return .failure(PiplyError(code: .runtimeError, message: "Login item changes are disabled in test mode."))
        }
        guard isAppBundle else {
            return .failure(PiplyError(
                code: .runtimeError,
                message: "Install Piply.app to /Applications to toggle launch at login."
            ))
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return .success(currentStatus())
        } catch {
            return .failure(PiplyError(code: .runtimeError, message: error.localizedDescription))
        }
    }

    func openSystemLoginSettings() {
        guard !Self.isTestMode else { return }
        SMAppService.openSystemSettingsLoginItems()
    }

    static func installedCLISymlinkState() -> CLISymlinkState {
        if isTestMode { return .isolatedInTestMode }
        let embeddedCLI = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/piply").path
        return inspectCLISymlinkState(
            directories: ["/opt/homebrew/bin", "/usr/local/bin"],
            expectedDestination: embeddedCLI
        )
    }

    static func inspectCLISymlinkState(
        directories: [String],
        expectedDestination: String
    ) -> CLISymlinkState {
        for dir in directories {
            let link = "\(dir)/piply"
            if let state = inspectLinkPath(link, expectedDestination: expectedDestination) {
                return state
            }
        }
        let targetDir = directories.first { FileManager.default.fileExists(atPath: $0) } ?? directories[0]
        return .missing(targetDir: targetDir)
    }

    static func installCLISymlink(
        directories: [String]? = nil,
        expectedDestination: String? = nil
    ) -> Result<String, PiplyError> {
        if directories == nil && isTestMode {
            return .failure(PiplyError(code: .runtimeError, message: "Global CLI symlink is disabled in test mode."))
        }
        let targetDirs = directories ?? ["/opt/homebrew/bin", "/usr/local/bin"]
        let embeddedCLI = expectedDestination
            ?? Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/piply").path
        guard FileManager.default.isExecutableFile(atPath: embeddedCLI) else {
            return .failure(PiplyError(code: .notFound, message: "Bundled piply CLI not found at '\(embeddedCLI)'."))
        }
        let current = inspectCLISymlinkState(directories: targetDirs, expectedDestination: embeddedCLI)
        switch current {
        case let .missing(dir):
            let linkPath = "\(dir)/piply"
            do {
                try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: embeddedCLI)
                return .success(linkPath)
            } catch {
                return .failure(PiplyError(code: .runtimeError, message: error.localizedDescription))
            }
        case let .piplyOwned(path, _):
            return .success(path)
        case .foreignSymlink, .conflictFile, .conflictDirectory, .inspectionFailed, .isolatedInTestMode:
            return .failure(PiplyError(
                code: .runtimeError,
                message: "\(current.summaryText). Remove or move it manually before linking Piply."
            ))
        }
    }

    private static func inspectLinkPath(_ path: String, expectedDestination: String) -> CLISymlinkState? {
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

    /// Resolves relative symlink targets relative to the link's parent directory, never process CWD (P3-03).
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
