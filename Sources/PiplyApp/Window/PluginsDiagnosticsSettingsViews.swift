import AppKit
import PiplyCore
import SwiftUI

struct PluginsPageView: View {
    @Bindable var viewModel: PiplyViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Plugins").font(PiplyTheme.title)
                    Spacer()
                    Button("Open Plugins Folder") {
                        NSWorkspace.shared.open(viewModel.paths.pluginsDirectoryURL)
                    }
                    .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                    Button("Reload") { viewModel.refreshStaticState() }
                        .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                }
                ForEach(viewModel.plugins, id: \.manifest.id) { plugin in
                    pluginCard(plugin)
                }
                if !viewModel.pluginDiagnostics.isEmpty {
                    PreferenceGroup(title: "Skipped Invalid User Plugins") {
                        ForEach(viewModel.pluginDiagnostics, id: \.pluginDirectory) { diag in
                            PreferenceRow(title: diag.pluginDirectory, subtitle: diag.error) {
                                Text("invalid").font(PiplyTheme.mono).foregroundStyle(PiplyTheme.danger)
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    private func pluginCard(_ plugin: LoadedPlugin) -> some View {
        PreferenceGroup(title: "\(plugin.manifest.name) (\(plugin.manifest.id))") {
            PreferenceRow(
                title: plugin.source == .builtIn ? "Built-in Plugin" : "User Plugin",
                subtitle: plugin.manifest.summary
            ) {
                HStack(spacing: 8) {
                    if !plugin.isTrusted {
                        Button("Trust") { viewModel.trustPlugin(pluginId: plugin.manifest.id) }
                            .buttonStyle(PiplyButtonStyle(role: .caution, compact: true))
                    }
                    Button("Passive Doctor") { viewModel.runPluginDoctor(pluginId: plugin.manifest.id) }
                        .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                }
            }
            if let doc = viewModel.pluginDoctorByPlugin[plugin.manifest.id] {
                Divider().opacity(0.4)
                ForEach(doc.results, id: \.operationId) { item in
                    PreferenceRow(title: item.operationId, subtitle: item.detail) {
                        Text(item.status.rawValue)
                            .font(PiplyTheme.mono)
                            .foregroundStyle(item.status == .ok ? PiplyTheme.success : PiplyTheme.caution)
                    }
                }
            }
        }
    }
}

struct DiagnosticsPageView: View {
    @Bindable var viewModel: PiplyViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Diagnostics").font(PiplyTheme.title)
                    Spacer()
                    Button("Probe All SOCKS5") { viewModel.probeAll() }
                        .buttonStyle(PiplyButtonStyle(role: .primary, compact: true))
                }
                PreferenceGroup(title: "Environment") {
                    PreferenceRow(title: "Config Root", subtitle: viewModel.envDiagnostics.configRoot) {
                        Text(viewModel.envDiagnostics.rootDirectoryMode)
                            .font(PiplyTheme.mono)
                            .foregroundStyle(
                                viewModel.envDiagnostics.rootDirectoryPrivate ? PiplyTheme.success : PiplyTheme.danger
                            )
                    }
                    Divider().opacity(0.4)
                    PreferenceRow(title: "Control Socket", subtitle: viewModel.envDiagnostics.socketPath) {
                        let statusText = viewModel.envDiagnostics.onlineOwnerReachable
                            ? "online"
                            : (viewModel.envDiagnostics.socketExists ? "socket present" : "offline")
                        Text(statusText)
                            .font(PiplyTheme.mono)
                            .foregroundStyle(
                                viewModel.envDiagnostics.onlineOwnerReachable ? PiplyTheme.success : PiplyTheme.muted
                            )
                    }
                }
                PreferenceGroup(title: "SOCKS5 Probe Results") {
                    if viewModel.snapshots.isEmpty {
                        PreferenceRow(title: "No instances configured") { EmptyView() }
                    } else {
                        ForEach(viewModel.snapshots, id: \.instance.id) { snap in
                            let rep = viewModel.probeReports[snap.instance.id]
                            let subtitle = snap.instance.socksEndpoint.displayString
                            PreferenceRow(title: snap.instance.name, subtitle: subtitle) {
                                Text(rep == nil ? "Not probed" : (rep?.isHealthy == true ? "Healthy" : "Failed"))
                                    .font(PiplyTheme.mono)
                                    .foregroundStyle(
                                        rep == nil ? PiplyTheme.muted :
                                            (rep?.isHealthy == true ? PiplyTheme.success : PiplyTheme.danger)
                                    )
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
    }
}

struct SettingsPageView: View {
    @Bindable var viewModel: PiplyViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Settings").font(PiplyTheme.title)
                PreferenceGroup(title: "General") {
                    PreferenceRow(title: "Launch at Login", subtitle: viewModel.loginStatus.rawValue) {
                        HStack(spacing: 8) {
                            if viewModel.loginStatus == .requiresApproval {
                                Button("Open Settings") { LoginItemService.shared.openSystemLoginSettings() }
                                    .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                            }
                            Toggle(
                                isOn: Binding(
                                    get: { viewModel.loginStatus == .enabled },
                                    set: { viewModel.toggleLoginItem($0) }
                                )
                            ) { Text("Launch at Login") }
                            .toggleStyle(PiplyToggleStyle(showsLabel: false))
                        }
                    }
                    Divider().opacity(0.4)
                    PreferenceRow(
                        title: "Quit Behavior",
                        subtitle: "Action taken for running instances when Piply quits"
                    ) {
                        PiplySelectMenu(
                            title: "Quit Behavior",
                            options: [
                                (QuitPolicy.stop, "Stop Managed Instances"),
                                (QuitPolicy.detach, "Detach & Keep Running"),
                                (QuitPolicy.ask, "Ask Every Time")
                            ],
                            selection: Binding(
                                get: { viewModel.config.quitPolicy },
                                set: { next in
                                    var cfg = viewModel.config
                                    cfg.quitPolicy = next
                                    viewModel.saveConfig(cfg)
                                }
                            ),
                            compact: true
                        )
                        .frame(width: 210)
                    }
                }
                PreferenceGroup(title: "Port Pool & CLI") {
                    PreferenceRow(title: "Default Port Pool Start") {
                        PiplyStepper(
                            value: viewModel.config.portPool.startPort,
                            range: 1024...65000,
                            step: 10
                        ) { next in
                            var cfg = viewModel.config
                            cfg.portPool.startPort = min(next, cfg.portPool.endPort)
                            viewModel.saveConfig(cfg)
                        }
                    }
                    Divider().opacity(0.4)
                    PreferenceRow(title: "piply CLI Symlink", subtitle: viewModel.cliSymlinkState.summaryText) {
                        Button("Install CLI Link") { viewModel.installCLISymlink() }
                            .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                            .disabled(!viewModel.cliSymlinkState.canInstallSafely)
                    }
                }
            }
            .padding(20)
        }
    }
}
