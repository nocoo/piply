import PiplyCore
import SwiftUI

struct MenuBarPanelView: View {
    static let width: CGFloat = 416

    @Bindable var viewModel: PiplyViewModel
    let onOpenWorkspace: (WorkspaceTab) -> Void
    let onAddInstance: () -> Void
    let onOpenLogs: (String) -> Void
    let onRequestExternalConfirm: @MainActor () -> Void
    let onQuit: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var presented = false

    private var summarySubtitle: String {
        let total = viewModel.snapshots.count
        guard total > 0 else { return "No endpoints" }
        let running = viewModel.runningCount
        if running == total { return "All \(total) running" }
        if running == 0 { return "\(total) idle" }
        return "\(running)/\(total) running"
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            panelContent.fixedSize(horizontal: false, vertical: true)
            ScrollView { panelContent }
        }
        .frame(width: Self.width)
        .background {
            if reduceTransparency {
                PiplyTheme.canvas
            } else {
                WindowMaterial(material: .underWindowBackground, radius: PiplyTheme.panelRadius, alwaysActive: true)
                PiplyTheme.canvas.opacity(0.46)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: PiplyTheme.panelRadius, style: .continuous)
                .strokeBorder(PiplyTheme.edge.opacity(0.8), lineWidth: 0.8)
        }
        .clipShape(.rect(cornerRadius: PiplyTheme.panelRadius, style: .continuous))
        .tint(PiplyTheme.accent)
        .scaleEffect(presented || reduceMotion ? 1 : 0.97, anchor: .topTrailing)
        .opacity(presented || reduceMotion ? 1 : 0)
        .onAppear {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.16)) { presented = true }
        }
    }

    private var panelContent: some View {
        VStack(spacing: 12) {
            headerBar
            heroSummaryBanner
            if let notice = viewModel.errorNotice {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(PiplyTheme.danger)
                    Text(notice)
                        .font(PiplyTheme.caption)
                        .foregroundStyle(PiplyTheme.danger)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(PiplyTheme.danger.opacity(0.1), in: .rect(cornerRadius: 12, style: .continuous))
            }
            instanceSection
            Divider().opacity(0.45)
            footerBar
        }
        .padding(12)
        .padding(.bottom, 2)
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            PiplyBrandLogoView(size: 28)
            Text("Piply").font(.system(size: 18, weight: .bold))
            Text(summarySubtitle)
                .font(PiplyTheme.caption)
                .foregroundStyle(PiplyTheme.detail)
                .lineLimit(1)
            Spacer(minLength: 4)
            HStack(spacing: 8) {
                ToolbarAction(title: "Add Instance", symbol: "plus", action: onAddInstance)
                ToolbarAction(
                    title: "Refresh Status",
                    symbol: "arrow.clockwise",
                    feedback: { ToolbarFeedback(symbol: "arrow.clockwise", color: PiplyTheme.success, spins: true) },
                    action: { viewModel.refreshPassiveTelemetry() }
                )
                ToolbarAction(title: "Open Workspace", symbol: "macwindow") {
                    onOpenWorkspace(.instances)
                }
                .keyboardShortcut(",")
            }
        }
        .padding(.horizontal, 4)
    }

    private var heroSummaryBanner: some View {
        let running = viewModel.runningCount
        let total = viewModel.snapshots.count
        let streamCount = viewModel.snapshots.filter { $0.logSignal?.severity == .ok }.count
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(running > 0 ? Color(red: 0.35, green: 0.87, blue: 0.72) : Color.white.opacity(0.5))
                        .frame(width: 8, height: 8)
                        .shadow(color: running > 0 ? .mint.opacity(0.65) : .clear, radius: 4, y: 1)
                    Text(running > 0 ? "\(running) Active SOCKS5" : "All Endpoints Idle")
                        .font(.system(size: 16.5, weight: .bold))
                }
                Text(
                    total == 0
                        ? "Add a plugin endpoint to begin"
                        : "\(streamCount) stream-ready · Local SOCKS5"
                )
                .font(PiplyTheme.caption)
                .foregroundStyle(.white.opacity(0.84))
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            if total > 0 {
                Button {
                    if running > 0 { viewModel.stopAll() } else { viewModel.startAll() }
                } label: {
                    Label(running > 0 ? "Stop All" : "Start All", systemImage: running > 0 ? "stop.fill" : "play.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(.white.gradient, in: Capsule())
                        .foregroundStyle(Color(red: 0.08, green: 0.14, blue: 0.34))
                        .contentShape(Capsule())
                }
                .buttonStyle(PressFeedback())
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(PiplyTheme.heroGradient)
        .clipShape(.rect(cornerRadius: 18, style: .continuous))
        .shadow(color: PiplyTheme.action.opacity(0.18), radius: 10, y: 4)
    }

    @ViewBuilder
    private var instanceSection: some View {
        if viewModel.snapshots.isEmpty {
            VStack(spacing: 10) {
                PiplyEmptyState(
                    symbol: "point.3.connected.trianglepath.dotted",
                    title: "No SOCKS5 Instances",
                    description: "Register a local yamabiko or SSH SOCKS5 endpoint to manage it here.",
                    minHeight: 150
                )
                Button("Add Instance", action: onAddInstance)
                    .buttonStyle(PiplyButtonStyle(role: .primary, compact: true))
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(viewModel.snapshots, id: \.instance.id) { snap in
                        MenuBarInstanceCard(
                            snapshot: snap,
                            telemetry: viewModel.telemetryByInstance[snap.instance.id],
                            remoteEndpoint: viewModel.configPreviewByInstance[snap.instance.id]?
                                .first(where: \.isEndpoint)?.value,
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
                            onOpenDetail: { onOpenLogs(snap.instance.id) },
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
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 370)
        }
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            Button { onOpenWorkspace(.settings) } label: {
                Label("Preferences", systemImage: "gearshape")
            }
            .foregroundStyle(PiplyTheme.accent)
            .buttonStyle(PressFeedback())
            Spacer()
            PiplyVersionBadge(compact: true)
            Button(action: onQuit) {
                Label("Quit", systemImage: "power")
            }
            .foregroundStyle(PiplyTheme.accent)
            .buttonStyle(PressFeedback())
            .keyboardShortcut("q")
        }
        .font(PiplyTheme.label)
        .padding(.horizontal, 6)
    }
}

private struct MenuBarInstanceCard: View {
    let snapshot: InstanceRuntimeSnapshot
    let telemetry: InstanceTelemetryState?
    let remoteEndpoint: String?
    let capabilities: [CapabilityAvailability]
    let probeReport: SOCKS5ProbeReport?
    let copied: Bool
    let onToggle: (Bool) -> Void
    let onCopy: () -> Void
    let onProbe: () -> Void
    let onRestart: () -> Void
    let onOpenDetail: () -> Void
    let onSwitchExit: (String) -> Void
    @State private var hovered = false

    private var isRunning: Bool { snapshot.observedState == .running }

    private var canSwitchExit: Bool {
        guard isRunning, let exits = telemetry?.exits, exits.count > 1 else { return false }
        return capabilities.contains { $0.operationId == "exits.select" && $0.supported }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            topRow
            bottomRow
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background {
            RoundedRectangle(cornerRadius: PiplyTheme.cardRadius, style: .continuous)
                .fill(PiplyTheme.surface.opacity(hovered ? 0.9 : 0.74))
                .overlay {
                    RoundedRectangle(cornerRadius: PiplyTheme.cardRadius, style: .continuous)
                        .strokeBorder(PiplyTheme.edge, lineWidth: 0.7)
                }
        }
        .onHover { hovered = $0 }
    }

    private var topRow: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .shadow(color: isRunning ? statusColor.opacity(0.55) : .clear, radius: 3, y: 1)
            Text(snapshot.instance.name)
                .font(.system(size: 13.5, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
            if let remoteEndpoint {
                Text(remoteEndpoint)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PiplyTheme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text(snapshot.instance.pluginId)
                    .font(PiplyTheme.micro)
                    .foregroundStyle(PiplyTheme.detail)
                    .padding(.horizontal, 7)
                    .frame(height: 20)
                    .background(PiplyTheme.inset.opacity(0.85), in: Capsule())
            }
            Spacer(minLength: 4)
            Toggle(isOn: Binding(get: { isRunning }, set: { onToggle($0) })) {
                Text(snapshot.instance.name)
            }
            .toggleStyle(PiplyToggleStyle(showsLabel: false, compact: true))
            .labelsHidden()
        }
    }

    private var bottomRow: some View {
        HStack(spacing: 4) {
            metricsCluster
            Spacer(minLength: 4)
            actionCluster
        }
    }

    @ViewBuilder
    private var metricsCluster: some View {
        HStack(spacing: 5) {
            if isRunning && snapshot.health == .degraded {
                compactBadge(text: "Degraded", tint: PiplyTheme.caution)
                    .help(snapshot.lastError ?? "Application health check failed")
            } else if let signal = snapshot.logSignal {
                compactBadge(
                    text: signal.badge,
                    tint: signal.severity == .ok ? PiplyTheme.success : PiplyTheme.caution
                )
            } else if !isRunning {
                compactBadge(text: snapshot.observedState.rawValue.capitalized, tint: statusColor)
            }
            if isRunning && snapshot.binaryOutdated {
                Button(action: onRestart) {
                    compactBadge(text: "Update", tint: PiplyTheme.caution)
                }
                .buttonStyle(PressFeedback())
                .help("Binary changed on disk — click to restart")
            }
            if isRunning, let rtt = displayLatencyMs, rtt > 0 {
                Text("\(Int(rtt.rounded()))ms")
                    .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                    .foregroundStyle(PiplyTheme.detail)
                    .lineLimit(1)
                    .fixedSize()
            }
            if isRunning, let tel = telemetry, tel.hasActiveTraffic {
                liveTrafficBadges(tel)
            } else if let rep = probeReport, !isRunning || displayLatencyMs == nil {
                compactBadge(
                    text: rep.isHealthy ? "Probe OK" : "Probe Fail",
                    tint: rep.isHealthy ? PiplyTheme.success : PiplyTheme.danger
                )
            }
        }
    }

    private var displayLatencyMs: Double? {
        if let rtt = telemetry?.rttMs, rtt > 0 { return rtt }
        return snapshot.latencyMs
    }

    private func compactBadge(text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .frame(height: 19)
            .background(tint.opacity(0.13), in: Capsule())
    }

    private func liveTrafficBadges(_ tel: InstanceTelemetryState) -> some View {
        let down = tel.effectiveDownBytesPerSec
        let up = tel.effectiveUpBytesPerSec
        let speedText = down >= up ? "↓\(Self.formatRate(down))" : "↑\(Self.formatRate(up))"
        let loss = tel.lossPct ?? 0
        let lossTint = loss > 2.0 ? PiplyTheme.danger : (loss > 0.2 ? PiplyTheme.caution : PiplyTheme.success)
        return HStack(spacing: 5) {
            Text(speedText)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced).monospacedDigit())
                .foregroundStyle(PiplyTheme.accent)
                .lineLimit(1)
                .fixedSize()
            if tel.lossPct != nil {
                Text(Self.formatLoss(loss))
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced).monospacedDigit())
                    .foregroundStyle(lossTint)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    private var actionCluster: some View {
        HStack(spacing: 4) {
            Button(action: onCopy) {
                HStack(spacing: 2.5) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 9, weight: .semibold))
                    Text(copied ? "Copied" : "Copy")
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(copied ? PiplyTheme.success : PiplyTheme.detail)
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(PiplyTheme.inset.opacity(0.76), in: Capsule())
                .contentShape(Capsule())
                .fixedSize()
            }
            .buttonStyle(PressFeedback())
            .help("Copy socks5://\(snapshot.instance.socksEndpoint.displayString)")

            Button(action: onOpenDetail) {
                Text("Logs")
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .foregroundStyle(PiplyTheme.detail)
                    .padding(.horizontal, 6)
                    .frame(height: 20)
                    .background(PiplyTheme.inset.opacity(0.76), in: Capsule())
                    .contentShape(Capsule())
                    .fixedSize()
            }
            .buttonStyle(PressFeedback())
            .help("Open instance details and logs")

            moreActionsMenu
        }
    }

    private var moreActionsMenu: some View {
        Menu {
            Button { onProbe() } label: {
                Label("Probe SOCKS5", systemImage: "antenna.radiowaves.left.and.right")
            }
            if isRunning {
                Button { onRestart() } label: {
                    Label("Restart Instance", systemImage: "arrow.clockwise")
                }
            }
            if canSwitchExit, let exits = telemetry?.exits {
                Divider()
                Menu("Switch Exit") {
                    let active = telemetry?.activeExit ?? exits.first ?? ""
                    ForEach(exits, id: \.self) { name in
                        Button { onSwitchExit(name) } label: {
                            if name == active { Label(name, systemImage: "checkmark") } else { Text(name) }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(PiplyTheme.detail)
                .frame(width: 20, height: 20)
                .background(PiplyTheme.inset.opacity(0.76), in: Circle())
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More actions")
    }

    private static func formatRate(_ bps: Double) -> String {
        if bps < 1_048_576 { return String(format: "%.0fK/s", bps / 1024) }
        return String(format: "%.1fM/s", bps / 1_048_576)
    }

    private static func formatLoss(_ loss: Double) -> String {
        if loss < 0.05 { return "0% loss" }
        return String(format: "%.1f%% loss", loss)
    }

    private var statusColor: Color {
        switch snapshot.observedState {
        case .running:
            return snapshot.health == .degraded ? PiplyTheme.caution : PiplyTheme.success
        case .starting, .stopping:
            return PiplyTheme.caution
        case .backoff, .portConflict, .ambiguous:
            return PiplyTheme.danger
        case .stopped:
            return snapshot.health == .dead ? PiplyTheme.danger : PiplyTheme.muted
        }
    }
}
