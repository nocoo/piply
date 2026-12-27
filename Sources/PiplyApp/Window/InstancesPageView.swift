import PiplyCore
import SwiftUI

struct InstancesPageView: View {
    private struct PendingFlowCut {
        let instanceId: String
        let pattern: String
        let scope: String
    }

    @Bindable var viewModel: PiplyViewModel
    @State private var showEditor = false
    @State private var editingInstance: InstanceDefinition?
    @State private var cutPattern = ""
    @State private var pendingCutConfirmation: PendingFlowCut?

    private var selectedSnapshot: InstanceRuntimeSnapshot? {
        viewModel.snapshots.first { $0.instance.id == viewModel.selectedInstanceId } ?? viewModel.snapshots.first
    }

    var body: some View {
        HStack(spacing: 0) {
            listColumn
            Divider()
            detailColumn
        }
        .sheet(isPresented: $showEditor) {
            InstanceEditorSheet(
                plugins: viewModel.plugins,
                existing: editingInstance,
                onSave: { def in
                    viewModel.saveInstance(def)
                    showEditor = false
                },
                onCancel: { showEditor = false }
            )
        }
        .alert(
            "Confirm Group Flow Cut",
            isPresented: Binding(
                get: { pendingCutConfirmation != nil },
                set: { if !$0 { pendingCutConfirmation = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { pendingCutConfirmation = nil }
            Button("Close Matching Flows", role: .destructive) {
                if let pending = pendingCutConfirmation {
                    viewModel.cutFlowsByName(instanceId: pending.instanceId, pattern: pending.pattern)
                }
                pendingCutConfirmation = nil
            }
        } message: {
            if let pending = pendingCutConfirmation {
                Text("Pattern '\(pending.pattern)': \(pending.scope)")
            }
        }
    }

    private var listColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Instances").font(PiplyTheme.title)
                Spacer()
                Button("Add") {
                    editingInstance = nil
                    showEditor = true
                }
                .buttonStyle(PiplyButtonStyle(role: .primary, compact: true))
            }
            .padding(.horizontal, 14)
            .padding(.top, 18)

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(viewModel.snapshots, id: \.instance.id) { snap in
                        instanceRow(snap)
                    }
                }
                .padding(.horizontal, 10)
            }
        }
        .frame(width: 240)
    }

    private func instanceRow(_ snap: InstanceRuntimeSnapshot) -> some View {
        let selected = snap.instance.id == selectedSnapshot?.instance.id
        return Button {
            viewModel.selectedInstanceId = snap.instance.id
            viewModel.loadLogs(snap.instance.id)
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(snap.observedState == .running ? PiplyTheme.success : PiplyTheme.muted)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(snap.instance.name).font(PiplyTheme.label).lineLimit(1)
                    Text(snap.instance.socksEndpoint.displayString)
                        .font(PiplyTheme.mono)
                        .foregroundStyle(PiplyTheme.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                selected ? PiplyTheme.surface : Color.clear,
                in: .rect(cornerRadius: PiplyTheme.rowRadius, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var detailColumn: some View {
        if let snap = selectedSnapshot {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerControls(for: snap)
                    probeSection(for: snap)
                    dynamicCapabilitySection(for: snap)
                    logsSection(for: snap)
                }
                .padding(20)
            }
        } else {
            VStack(spacing: 10) {
                Text("Select or create a SOCKS5 instance").font(PiplyTheme.heading)
                Button("Add Instance") {
                    editingInstance = nil
                    showEditor = true
                }
                .buttonStyle(PiplyButtonStyle(role: .primary))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func headerControls(for snap: InstanceRuntimeSnapshot) -> some View {
        let isRunning = snap.observedState == .running
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(snap.instance.name).font(PiplyTheme.title)
                let meta = "\(snap.instance.pluginId) · \(snap.instance.socksEndpoint.displayString)"
                    + " · \(snap.observedState.rawValue)"
                Text(meta)
                    .font(PiplyTheme.mono)
                    .foregroundStyle(PiplyTheme.muted)
            }
            Spacer()
            Button(isRunning ? "Stop" : "Start") {
                if isRunning {
                    viewModel.stopInstance(snap.instance.id)
                } else {
                    viewModel.startInstance(snap.instance.id)
                }
            }
            .buttonStyle(PiplyButtonStyle(role: isRunning ? .caution : .primary, compact: true))
            Button("Edit") {
                editingInstance = snap.instance
                showEditor = true
            }
            .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
            Button("Remove") { viewModel.deleteInstance(snap.instance.id) }
                .buttonStyle(PiplyButtonStyle(role: .destructive, compact: true))
        }
    }

    private func probeSection(for snap: InstanceRuntimeSnapshot) -> some View {
        PreferenceGroup(title: "5-Stage SOCKS5 Verification") {
            PreferenceRow(title: "Endpoint Probe", subtitle: snap.instance.socksEndpoint.displayString) {
                Button("Run Probe") { viewModel.probeInstance(snap.instance.id) }
                    .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
            }
            if let rep = viewModel.probeReports[snap.instance.id] {
                Divider().opacity(0.4)
                HStack(spacing: 8) {
                    stageBadge("Own", rep.listenerOwnership.status)
                    stageBadge("Greet", rep.greeting.status)
                    stageBadge("Subneg", rep.subnegotiation.status)
                    stageBadge("Connect", rep.connect.status)
                    stageBadge("Echo", rep.roundTrip.status)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private func stageBadge(_ label: String, _ status: SOCKS5StageStatus) -> some View {
        let tint: Color = switch status {
        case .ok: PiplyTheme.success
        case .authRequired: PiplyTheme.caution
        case .failed: PiplyTheme.danger
        case .skipped: PiplyTheme.muted
        }
        return Text("\(label): \(status.rawValue)")
            .font(PiplyTheme.micro)
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(PiplyTheme.inset, in: Capsule())
    }

    @ViewBuilder
    private func dynamicCapabilitySection(for snap: InstanceRuntimeSnapshot) -> some View {
        let caps = viewModel.capabilitiesByInstance[snap.instance.id] ?? []
        let telemetry = viewModel.telemetryByInstance[snap.instance.id]
        if !caps.isEmpty {
            PreferenceGroup(title: "Plugin Capabilities & Safe Schema") {
                if let exits = telemetry?.exits, !exits.isEmpty,
                   caps.contains(where: { $0.operationId == "exits.select" && $0.supported }) {
                    PreferenceRow(title: "Active Exit", subtitle: telemetry?.activeExit ?? "-") {
                        PiplySelectMenu(
                            title: "Active Exit",
                            options: exits.map { ($0, $0) },
                            selection: Binding(
                                get: { telemetry?.activeExit ?? exits[0] },
                                set: { viewModel.switchExit(instanceId: snap.instance.id, exitName: $0) }
                            ),
                            compact: true
                        )
                        .frame(width: 150)
                    }
                    Divider().opacity(0.4)
                }
                if let cutCap = caps.first(where: { $0.operationId == "flows.cutByName" && $0.supported }) {
                    cutFlowsRow(for: snap, capability: cutCap)
                    Divider().opacity(0.4)
                }
                if let schema = telemetry?.metrics?.schemaSummary, !schema.isEmpty {
                    PreferenceRow(
                        title: "Safe Unknown Fields",
                        subtitle: schema.map { "\($0.path): \($0.valueType)" }.joined(separator: ", ")
                    ) {
                        Text("\(schema.count)").font(PiplyTheme.mono).foregroundStyle(PiplyTheme.muted)
                    }
                }
            }
        }
    }

    private func cutFlowsRow(for snap: InstanceRuntimeSnapshot, capability: CapabilityAvailability) -> some View {
        let scope = capability.matchScopeDescription ?? "Matches exact host and dot-prefixed suffixes."
        return PreferenceRow(title: "Cut Flows by Name", subtitle: scope) {
            HStack(spacing: 6) {
                TextField("host or suffix", text: $cutPattern)
                    .piplyField(height: 28)
                    .frame(width: 150)
                Button("Cut") {
                    let pat = cutPattern.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !pat.isEmpty else { return }
                    pendingCutConfirmation = PendingFlowCut(instanceId: snap.instance.id, pattern: pat, scope: scope)
                }
                .buttonStyle(PiplyButtonStyle(role: .caution, compact: true))
            }
        }
    }

    private func logsSection(for snap: InstanceRuntimeSnapshot) -> some View {
        PreferenceGroup(title: "Redacted Bounded Logs") {
            PreferenceRow(title: "Single Log Sink", subtitle: viewModel.paths.logFileURL(for: snap.instance.id).path) {
                Button("Reload Logs") { viewModel.loadLogs(snap.instance.id) }
                    .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
            }
            if let tail = viewModel.logsByInstance[snap.instance.id], !tail.lines.isEmpty {
                ScrollView {
                    Text(tail.lines.joined(separator: "\n"))
                        .font(PiplyTheme.mono)
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .textSelection(.enabled)
                }
                .frame(height: 150)
                .background(PiplyTheme.console)
            }
        }
    }
}
