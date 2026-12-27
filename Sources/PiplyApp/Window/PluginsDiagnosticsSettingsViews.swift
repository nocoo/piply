import AppKit
import PiplyCore
import SwiftUI

struct PluginsPageView: View {
    @Bindable var viewModel: PiplyViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            PageHeader("Plugins") {
                Button {
                    NSWorkspace.shared.open(viewModel.paths.pluginsDirectoryURL)
                } label: {
                    Label("Open Folder", systemImage: "folder")
                }
                .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                ToolbarAction(
                    title: "Reload Plugins",
                    symbol: "arrow.clockwise",
                    feedback: { ToolbarFeedback(symbol: "arrow.clockwise", color: PiplyTheme.success, spins: true) },
                    action: { viewModel.refreshStaticState() }
                )
            }
            if viewModel.plugins.isEmpty {
                PiplyEmptyState(
                    symbol: "puzzlepiece.extension",
                    title: "No Plugins Found",
                    description: "Bundled or user JSON plugin manifests will appear here once loaded."
                )
                .preferenceSurface()
            } else {
                ForEach(viewModel.plugins, id: \.manifest.id) { plugin in
                    pluginCard(plugin)
                }
            }
            if !viewModel.pluginDiagnostics.isEmpty {
                PreferenceGroup("Skipped Invalid User Plugins") {
                    let items = Array(viewModel.pluginDiagnostics.enumerated())
                    ForEach(items, id: \.element.pluginDirectory) { idx, diag in
                        if idx > 0 { Divider() }
                        PreferenceRow(
                            title: diag.pluginDirectory,
                            detail: diag.error,
                            symbol: "exclamationmark.triangle"
                        ) {
                            PiplyStatusPill(text: "Invalid", tint: PiplyTheme.danger)
                        }
                    }
                }
            }
        }
    }

    private func pluginCard(_ plugin: LoadedPlugin) -> some View {
        let modes = plugin.manifest.runtime.configModes.joined(separator: " · ")
        let opCount = plugin.manifest.operations?.count ?? 0
        return PreferenceGroup(plugin.manifest.name) {
            PreferenceRow(
                title: plugin.manifest.id,
                detail: plugin.manifest.summary,
                symbol: "puzzlepiece.extension"
            ) {
                HStack(spacing: 8) {
                    PiplyStatusPill(
                        text: plugin.source == .builtIn ? "Built-in" : (plugin.isTrusted ? "Trusted" : "Untrusted"),
                        tint: plugin.isTrusted ? PiplyTheme.success : PiplyTheme.caution
                    )
                    if !plugin.isTrusted {
                        Button("Trust") { viewModel.trustPlugin(pluginId: plugin.manifest.id) }
                            .buttonStyle(PiplyButtonStyle(role: .caution, compact: true))
                    }
                    Button("Passive Doctor") { viewModel.runPluginDoctor(pluginId: plugin.manifest.id) }
                        .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                }
            }
            Divider()
            PreferenceRow(
                title: "Contract & Capabilities",
                detail: "Modes: \(modes) · Health: \(plugin.manifest.health.probe)",
                symbol: "doc.text.magnifyingglass"
            ) {
                PiplyStatusPill(
                    text: opCount > 0 ? "\(opCount) L2 ops" : "L1 only",
                    tint: opCount > 0 ? PiplyTheme.accent : PiplyTheme.detail
                )
            }
            if let doc = viewModel.pluginDoctorByPlugin[plugin.manifest.id] {
                doctorResultsRows(doc)
            }
        }
    }

    private func doctorResultsRows(_ doc: PassiveDoctorReport) -> some View {
        ForEach(doc.results, id: \.operationId) { item in
            Divider()
            PreferenceRow(
                title: item.operationId,
                detail: item.detail ?? (item.statusCode.map { "HTTP \($0)" } ?? "Checked"),
                symbol: "stethoscope"
            ) {
                HStack(spacing: 8) {
                    if let ms = item.latencyMs {
                        Text("\(ms) ms")
                            .font(PiplyTheme.mono.monospacedDigit())
                            .foregroundStyle(PiplyTheme.muted)
                    }
                    PiplyStatusPill(
                        text: item.status.rawValue,
                        tint: item.status == .ok ? PiplyTheme.success : PiplyTheme.caution
                    )
                }
            }
        }
    }
}

struct DiagnosticsPageView: View {
    @Bindable var viewModel: PiplyViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            PageHeader("Diagnostics") {
                Button {
                    viewModel.probeAll()
                } label: {
                    Label("Probe All SOCKS5", systemImage: "antenna.radiowaves.left.and.right")
                }
                .buttonStyle(PiplyButtonStyle(role: .primary, compact: true))
                .disabled(viewModel.snapshots.isEmpty)
                ToolbarAction(
                    title: "Refresh Diagnostics",
                    symbol: "arrow.clockwise",
                    feedback: { ToolbarFeedback(symbol: "arrow.clockwise", color: PiplyTheme.success, spins: true) },
                    action: { viewModel.refreshStaticState() }
                )
            }
            PreferenceGroup("Runtime Environment") {
                PreferenceRow(
                    title: "Configuration Root",
                    detail: viewModel.envDiagnostics.configRoot,
                    symbol: "folder.badge.gearshape"
                ) {
                    PiplyStatusPill(
                        text: viewModel.envDiagnostics.rootDirectoryMode,
                        tint: viewModel.envDiagnostics.rootDirectoryPrivate ? PiplyTheme.success : PiplyTheme.danger
                    )
                }
                Divider()
                PreferenceRow(
                    title: "Control Socket",
                    detail: viewModel.envDiagnostics.socketPath,
                    symbol: "dot.radiowaves.left.and.right"
                ) {
                    let online = viewModel.envDiagnostics.onlineOwnerReachable
                    let label = online ? "Online" : (viewModel.envDiagnostics.socketExists ? "Socket" : "Offline")
                    PiplyStatusPill(text: label, tint: online ? PiplyTheme.success : PiplyTheme.caution)
                }
                Divider()
                PreferenceRow(
                    title: "CLI Integration",
                    detail: viewModel.cliSymlinkState.summaryText,
                    symbol: "terminal"
                ) {
                    let status = viewModel.envDiagnostics.cliSymlinkStatus
                    PiplyStatusPill(text: status, tint: status == "linked" ? PiplyTheme.success : PiplyTheme.detail)
                }
            }
            PreferenceGroup("SOCKS5 Endpoint Health") {
                if viewModel.snapshots.isEmpty {
                    PiplyEmptyState(
                        symbol: "antenna.radiowaves.left.and.right",
                        title: "No Endpoints to Probe",
                        description: "Add an instance in the Instances tab to run 5-stage SOCKS5 verification.",
                        minHeight: 140
                    )
                } else {
                    ForEach(Array(viewModel.snapshots.enumerated()), id: \.element.instance.id) { idx, snap in
                        if idx > 0 { Divider() }
                        probeRow(snap)
                    }
                }
            }
        }
    }

    private func probeRow(_ snap: InstanceRuntimeSnapshot) -> some View {
        let rep = viewModel.probeReports[snap.instance.id]
        let detail = snap.pid.map { "\(snap.instance.socksEndpoint.displayString) · PID \($0)" }
            ?? snap.instance.socksEndpoint.displayString
        return PreferenceRow(title: snap.instance.name, detail: detail, symbol: "network") {
            HStack(spacing: 10) {
                if let sig = snap.logSignal {
                    PiplyStatusPill(
                        text: sig.badge,
                        tint: sig.severity == .ok ? PiplyTheme.success : PiplyTheme.caution
                    )
                }
                if let rep {
                    PiplyStatusPill(
                        text: rep.isHealthy ? "Healthy · \(rep.greeting.latencyMs ?? 0)ms" : "Failed",
                        tint: rep.isHealthy ? PiplyTheme.success : PiplyTheme.danger
                    )
                } else {
                    PiplyStatusPill(text: "Not Probed", tint: PiplyTheme.muted)
                }
                Button("Probe") { viewModel.probeInstance(snap.instance.id) }
                    .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true, horizontalPadding: 12))
            }
        }
    }
}

struct SettingsPageView: View {
    @Bindable var viewModel: PiplyViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            PageHeader("Settings") {
                PiplyVersionBadge(compact: false)
            }
            PreferenceGroup("Startup & Lifecycle") {
                PreferenceRow(
                    title: "Launch at Login",
                    detail: loginDetailText,
                    symbol: "power"
                ) {
                    HStack(spacing: 10) {
                        if viewModel.loginStatus == .requiresApproval {
                            Button("Open Login Items") { LoginItemService.shared.openSystemLoginSettings() }
                                .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                        }
                        Toggle(
                            "Launch at Login",
                            isOn: Binding(
                                get: { viewModel.loginStatus == .enabled },
                                set: { viewModel.toggleLoginItem($0) }
                            )
                        )
                        .toggleStyle(PiplyToggleStyle(showsLabel: false))
                        .labelsHidden()
                    }
                }
                Divider()
                PreferenceRow(
                    title: "Quit Behavior",
                    detail: "Action taken for running instances when Piply quits",
                    symbol: "rectangle.portrait.and.arrow.right"
                ) {
                    PiplySegmentedPicker(
                        options: [
                            (QuitPolicy.stop, "Stop"),
                            (QuitPolicy.detach, "Detach"),
                            (QuitPolicy.ask, "Ask")
                        ],
                        selection: Binding(
                            get: { viewModel.config.quitPolicy },
                            set: { next in viewModel.updateConfig { $0.quitPolicy = next } }
                        ),
                        minHeight: 30
                    )
                    .frame(width: 230)
                }
            }
            PreferenceGroup("Networking & CLI") {
                let pool = viewModel.config.portPool
                PreferenceRow(
                    title: "Port Pool Start",
                    detail: "Auto-allocation range \(pool.startPort)–\(pool.endPort)",
                    symbol: "number.square"
                ) {
                    PiplyStepper(
                        value: viewModel.config.portPool.startPort,
                        range: 1024...65000,
                        step: 10
                    ) { next in
                        viewModel.updateConfig { cfg in
                            cfg.portPool.startPort = min(next, cfg.portPool.endPort)
                        }
                    }
                }
                Divider()
                PreferenceRow(
                    title: "Probe Timeout",
                    detail: "SOCKS5 handshake and verification timeout budget",
                    symbol: "timer"
                ) {
                    PiplyStepper(
                        value: viewModel.config.probeTimeoutMs,
                        range: 500...10_000,
                        step: 500,
                        suffix: " ms"
                    ) { next in
                        viewModel.updateConfig { $0.probeTimeoutMs = next }
                    }
                }
                Divider()
                PreferenceRow(
                    title: "piply CLI Symlink",
                    detail: viewModel.cliSymlinkState.summaryText,
                    symbol: "terminal"
                ) {
                    Button("Install CLI Link") { viewModel.installCLISymlink() }
                        .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                        .disabled(!viewModel.cliSymlinkState.canInstallSafely)
                }
            }
            PreferenceGroup("About Piply") {
                PreferenceRow(
                    title: "Piply \(PiplyVersion.current)",
                    detail: "Pure Swift 6 · Zero external dependencies · Apple Silicon (arm64)",
                    symbol: "info.circle"
                ) {
                    Button("Reveal Config Folder") {
                        NSWorkspace.shared.open(viewModel.paths.rootURL)
                    }
                    .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                }
            }
        }
    }

    private var loginDetailText: String {
        switch viewModel.loginStatus {
        case .enabled: return "Starts silently in the menu bar when you sign in to macOS"
        case .notRegistered: return "Off by default; launch Piply manually when needed"
        case .requiresApproval: return "Allow Piply in System Settings → General → Login Items"
        case .unsupportedInDevBuild: return "Move Piply.app to /Applications to enable Launch at Login"
        case .isolatedInTestMode: return "Disabled while running in isolated test mode"
        }
    }
}
