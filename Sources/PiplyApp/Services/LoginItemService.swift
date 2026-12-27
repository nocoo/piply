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

typealias CLISymlinkState = CLISymlinkObservation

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
        return EnvironmentDiagnosticsSnapshot.inspectCLISymlink(
            directories: ["/opt/homebrew/bin", "/usr/local/bin"],
            expectedDestination: embeddedCLI
        )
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
        let current = EnvironmentDiagnosticsSnapshot.inspectCLISymlink(
            directories: targetDirs,
            expectedDestination: embeddedCLI
        )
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
}
