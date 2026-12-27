import PiplyCore
import SwiftUI

struct MenuBarPanelView: View {
    static let width: CGFloat = 396

    @Bindable var viewModel: PiplyViewModel
    let onOpenWorkspace: (WorkspaceTab) -> Void
    let onAddInstance: () -> Void
    let onOpenLogs: (String) -> Void
    let onRequestExternalConfirm: @MainActor () -> Void
    let onQuit: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.45)
            instanceList
            if let notice = viewModel.errorNotice {
                Text(notice)
                    .font(PiplyTheme.caption)
                    .foregroundStyle(PiplyTheme.danger)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider().opacity(0.45)
            footerBar
        }
        .frame(width: Self.width)
        .background {
            if reduceTransparency {
                RoundedRectangle(cornerRadius: PiplyTheme.panelRadius, style: .continuous)
                    .fill(PiplyTheme.canvas)
            } else {
                WindowMaterial(material: .popover, radius: PiplyTheme.panelRadius, alwaysActive: true)
            }
        }
        .clipShape(.rect(cornerRadius: PiplyTheme.panelRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: PiplyTheme.panelRadius, style: .continuous)
                .strokeBorder(PiplyTheme.edge, lineWidth: 0.8)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            PiplyBrandLogoView(size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text("Piply").font(PiplyTheme.heading)
                Text("\(viewModel.runningCount) of \(viewModel.snapshots.count) running")
                    .font(PiplyTheme.micro)
                    .foregroundStyle(PiplyTheme.muted)
            }
            Spacer(minLength: 6)
            ToolbarAction(title: "Add Instance", symbol: "plus", action: onAddInstance)
            ToolbarAction(title: "Refresh", symbol: "arrow.clockwise") {
                viewModel.refreshPassiveTelemetry()
            }
            ToolbarAction(title: "Workspace", symbol: "macwindow") {
                onOpenWorkspace(.instances)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var instanceList: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                if viewModel.snapshots.isEmpty {
                    VStack(spacing: 8) {
                        Text("No SOCKS5 instances configured")
                            .font(PiplyTheme.label)
                            .foregroundStyle(PiplyTheme.detail)
                        Button("Add Instance", action: onAddInstance)
                            .buttonStyle(PiplyButtonStyle(role: .primary, compact: true))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                } else {
                    ForEach(viewModel.snapshots, id: \.instance.id) { snap in
                        MenuBarInstanceCard(
                            snapshot: snap,
                            telemetry: viewModel.telemetryByInstance[snap.instance.id],
                            capabilities: viewModel.capabilitiesByInstance[snap.instance.id] ?? [],
                            probeReport: viewModel.probeReports[snap.instance.id],
                            copied: viewModel.copiedInstanceId == snap.instance.id,
                            onToggle: { isOn in
                                if isOn {
                                    viewModel.startInstance(snap.instance.id)
                                } else {
                                    viewModel.stopInstance(snap.instance.id)
                                }
                            },
                            onCopy: { viewModel.copySocksEndpoint(snap.instance) },
                            onProbe: { viewModel.probeInstance(snap.instance.id) },
                            onRestart: { viewModel.restartInstance(snap.instance.id) },
                            onOpenDetail: {
                                onOpenLogs(snap.instance.id)
                            },
                            onSwitchExit: { exitName in
                                viewModel.requestExitSwitch(
                                    instanceId: snap.instance.id,
                                    exitName: exitName,
                                    onNeedsConfirmation: onRequestExternalConfirm
                                )
                            }
                        )
                    }
                }
            }
            .padding(12)
        }
        .frame(maxHeight: 460)
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            Button(viewModel.runningCount > 0 ? "Stop All" : "Start All") {
                if viewModel.runningCount > 0 {
                    viewModel.stopAll()
                } else {
                    viewModel.startAll()
                }
            }
            .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
            .disabled(viewModel.snapshots.isEmpty)

            Spacer(minLength: 4)
            Text("v\(PiplyVersion.current)")
                .font(PiplyTheme.micro)
                .foregroundStyle(PiplyTheme.muted)
            Button("Quit", action: onQuit)
                .buttonStyle(PiplyButtonStyle(role: .destructive, compact: true))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct MenuBarInstanceCard: View {
    let snapshot: InstanceRuntimeSnapshot
    let telemetry: InstanceTelemetryState?
    let capabilities: [CapabilityAvailability]
    let probeReport: SOCKS5ProbeReport?
    let copied: Bool
    let onToggle: (Bool) -> Void
    let onCopy: () -> Void
    let onProbe: () -> Void
    let onRestart: () -> Void
    let onOpenDetail: () -> Void
    let onSwitchExit: (String) -> Void

    private var isRunning: Bool { snapshot.observedState == .running }

    private var canSwitchExit: Bool {
        guard isRunning, let exits = telemetry?.exits, exits.count > 1 else { return false }
        return capabilities.contains { $0.operationId == "exits.select" && $0.supported }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            topRow
            if isRunning || probeReport != nil {
                detailRow
            }
        }
        .padding(11)
        .background(PiplyTheme.surface, in: .rect(cornerRadius: PiplyTheme.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: PiplyTheme.cardRadius, style: .continuous)
                .strokeBorder(PiplyTheme.edge, lineWidth: 0.7)
        }
    }

    private var topRow: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(snapshot.instance.name)
                        .font(PiplyTheme.label)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(snapshot.instance.pluginId)
                        .font(PiplyTheme.micro)
                        .foregroundStyle(PiplyTheme.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(PiplyTheme.inset, in: Capsule())
                }
                Button(action: onCopy) {
                    HStack(spacing: 4) {
                        Text(snapshot.instance.socksEndpoint.displayString)
                            .font(PiplyTheme.mono)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 9.5))
                    }
                    .foregroundStyle(copied ? PiplyTheme.success : PiplyTheme.detail)
                }
                .buttonStyle(.plain)
                .help("Copy socks5:// endpoint")
            }
            Spacer(minLength: 4)
            Toggle(
                isOn: Binding(get: { isRunning }, set: { onToggle($0) })
            ) {
                Text(snapshot.instance.name)
            }
            .toggleStyle(PiplyToggleStyle(showsLabel: false))
        }
    }

    private var detailRow: some View {
        HStack(spacing: 6) {
            if let signal = snapshot.logSignal {
                Text(signal.badge)
                    .font(PiplyTheme.micro)
                    .foregroundStyle(signal.severity == .ok ? PiplyTheme.success : PiplyTheme.caution)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(PiplyTheme.inset, in: Capsule())
            }
            if let rtt = telemetry?.rttMs {
                Text("\(Int(rtt.rounded()))ms")
                    .font(PiplyTheme.mono)
                    .foregroundStyle(PiplyTheme.detail)
            } else if let rep = probeReport {
                Text(rep.isHealthy ? "SOCKS OK" : "SOCKS Fail")
                    .font(PiplyTheme.micro)
                    .foregroundStyle(rep.isHealthy ? PiplyTheme.success : PiplyTheme.danger)
            }
            Spacer(minLength: 4)
            if canSwitchExit, let exits = telemetry?.exits {
                exitMenu(exits: exits)
            }
            Button("Probe", action: onProbe)
                .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true, horizontalPadding: 8))
            Button("Logs", action: onOpenDetail)
                .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true, horizontalPadding: 8))
            if isRunning {
                Button("↻", action: onRestart)
                    .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true, horizontalPadding: 7))
                    .help("Restart")
            }
        }
    }

    private func exitMenu(exits: [String]) -> some View {
        let active = telemetry?.activeExit ?? exits.first ?? ""
        return Menu {
            ForEach(exits, id: \.self) { name in
                Button {
                    onSwitchExit(name)
                } label: {
                    if name == active {
                        Label(name, systemImage: "checkmark")
                    } else {
                        Text(name)
                    }
                }
            }
        } label: {
            Text(active)
                .font(PiplyTheme.micro)
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(PiplyTheme.inset, in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var statusColor: Color {
        switch snapshot.observedState {
        case .running: return PiplyTheme.success
        case .starting, .stopping, .backoff: return PiplyTheme.caution
        case .portConflict, .ambiguous: return PiplyTheme.danger
        case .stopped: return PiplyTheme.muted
        }
    }
}
