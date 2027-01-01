import PiplyCore
import SwiftUI

struct InstancesPageView: View {
    @Bindable var viewModel: PiplyViewModel
    @State private var showEditor = false
    @State private var editingInstance: InstanceDefinition?
    @State private var editingRevision: Int?
    @State private var cutPattern = ""
    @State private var pendingRemoveInstanceId: String?

    private var selectedSnapshot: InstanceRuntimeSnapshot? {
        viewModel.snapshots.first { $0.instance.id == viewModel.selectedInstanceId } ?? viewModel.snapshots.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PageHeader("Instances") {
                if !viewModel.snapshots.isEmpty {
                    let hasRunning = viewModel.runningCount > 0
                    Button(hasRunning ? "Stop All" : "Start All") {
                        if hasRunning { viewModel.stopAll() } else { viewModel.startAll() }
                    }
                    .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                }
                Button {
                    editingInstance = nil
                    editingRevision = nil
                    showEditor = true
                } label: {
                    Label("Add Instance", systemImage: "plus")
                }
                .buttonStyle(PiplyButtonStyle(role: .primary, compact: true))
                .disabled(viewModel.plugins.isEmpty)
                ToolbarAction(
                    title: "Refresh Instances",
                    symbol: "arrow.clockwise",
                    feedback: { ToolbarFeedback(symbol: "arrow.clockwise", color: PiplyTheme.success, spins: true) },
                    action: { viewModel.refreshPassiveTelemetry() }
                )
            }
            .padding(.horizontal, 30)
            .padding(.top, 52)

            if viewModel.snapshots.isEmpty {
                emptyWorkspace
            } else {
                HStack(alignment: .top, spacing: 18) {
                    listColumn
                    detailColumn
                }
                .padding(.horizontal, 30)
                .padding(.bottom, 26)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .onAppear(perform: consumePendingIntents)
        .onChange(of: viewModel.pendingAddInstanceEditor) { _, _ in consumePendingIntents() }
        .onChange(of: viewModel.pendingOpenLogsForInstanceId) { _, _ in consumePendingIntents() }
        .sheet(isPresented: $showEditor) {
            InstanceEditorSheet(
                plugins: viewModel.plugins,
                existing: editingInstance,
                onSave: { def, isNew, done in
                    viewModel.saveInstance(def, isNew: isNew, expectedRevision: editingRevision) { result in
                        done(result)
                        if case .success = result { showEditor = false }
                    }
                },
                onCancel: { showEditor = false }
            )
        }
        .alert(
            "Confirm Instance Removal",
            isPresented: Binding(
                get: { pendingRemoveInstanceId != nil },
                set: { if !$0 { pendingRemoveInstanceId = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { pendingRemoveInstanceId = nil }
            Button("Stop & Remove", role: .destructive) {
                if let id = pendingRemoveInstanceId { viewModel.deleteInstance(id) }
                pendingRemoveInstanceId = nil
            }
        } message: {
            if let id = pendingRemoveInstanceId {
                Text("Stop instance '\(id)' (if running) and remove its definition from Piply?")
            }
        }
        .alert(
            "Confirm External Config Switch",
            isPresented: Binding(
                get: { viewModel.pendingExitSwitchPlan != nil },
                set: { if !$0 { viewModel.pendingExitSwitchPlan = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { viewModel.pendingExitSwitchPlan = nil }
            Button("Switch Exit", role: .destructive) {
                if let plan = viewModel.pendingExitSwitchPlan {
                    viewModel.executeConfirmedExitSwitch(plan: plan, confirmedExternalWrite: true)
                }
            }
        } message: {
            if let plan = viewModel.pendingExitSwitchPlan {
                Text("Switching '\(plan.instanceId)' to '\(plan.exitName)' may modify its external configuration file.")
            }
        }
        .alert(
            "Confirm Group Flow Cut",
            isPresented: Binding(
                get: { viewModel.pendingFlowCutPlan != nil },
                set: { if !$0 { viewModel.pendingFlowCutPlan = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { viewModel.pendingFlowCutPlan = nil }
            Button("Close Matching Flows", role: .destructive) {
                if let plan = viewModel.pendingFlowCutPlan {
                    viewModel.executeConfirmedFlowCut(plan: plan)
                }
            }
        } message: {
            if let plan = viewModel.pendingFlowCutPlan {
                Text(flowCutConfirmationMessage(plan))
            }
        }
    }

    private var emptyWorkspace: some View {
        VStack(spacing: 14) {
            PiplyEmptyState(
                symbol: "point.3.connected.trianglepath.dotted",
                title: viewModel.plugins.isEmpty ? "No Plugins Discovered" : "No SOCKS5 Instances Yet",
                description: viewModel.plugins.isEmpty
                    ? "Check bundled or user plugin manifests in the Plugins tab."
                    : "Create a local yamabiko or SSH SOCKS5 endpoint to supervise and monitor it here.",
                minHeight: 220
            )
            Button {
                editingInstance = nil
                editingRevision = nil
                showEditor = true
            } label: {
                Label("Add First Instance", systemImage: "plus")
            }
            .buttonStyle(PiplyButtonStyle(role: .primary))
            .disabled(viewModel.plugins.isEmpty)
        }
        .padding(.horizontal, 30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var listColumn: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(viewModel.snapshots, id: \.instance.id) { snap in
                    InstanceSelectorCard(
                        snapshot: snap,
                        telemetry: viewModel.telemetryByInstance[snap.instance.id],
                        remoteEndpoint: viewModel.configPreviewByInstance[snap.instance.id]?
                            .first(where: \.isEndpoint)?.value,
                        selected: snap.instance.id == selectedSnapshot?.instance.id
                    ) {
                        viewModel.selectedInstanceId = snap.instance.id
                        viewModel.loadLogs(snap.instance.id)
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 244)
    }

    @ViewBuilder
    private var detailColumn: some View {
        if let snap = selectedSnapshot {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    instanceHeroCard(for: snap)
                    InstanceHealthGroup(
                        snapshot: snap,
                        telemetry: viewModel.telemetryByInstance[snap.instance.id],
                        probeReport: viewModel.probeReports[snap.instance.id]
                    ) { viewModel.probeInstance(snap.instance.id) }
                    InstanceConfigPreviewGroup(
                        instance: snap.instance,
                        items: viewModel.configPreviewByInstance[snap.instance.id] ?? []
                    )
                    dynamicCapabilityGroup(for: snap)
                    InstanceLogsGroup(
                        logPath: viewModel.paths.logFileURL(for: snap.instance.id).path,
                        tail: viewModel.logsByInstance[snap.instance.id]
                    ) { viewModel.loadLogs(snap.instance.id) }
                }
                .padding(.bottom, 12)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxWidth: .infinity)
        }
    }
}

private extension InstancesPageView {
    func consumePendingIntents() {
        if viewModel.pendingAddInstanceEditor {
            viewModel.pendingAddInstanceEditor = false
            if !viewModel.plugins.isEmpty {
                editingInstance = nil
                editingRevision = nil
                showEditor = true
            }
        }
        if let logTarget = viewModel.pendingOpenLogsForInstanceId {
            viewModel.pendingOpenLogsForInstanceId = nil
            viewModel.selectedInstanceId = logTarget
            viewModel.loadLogs(logTarget)
        }
    }

    func flowCutConfirmationMessage(_ plan: FlowCutPlan) -> String {
        let preview = plan.matchedRows.prefix(5).map { "\($0.name) (\($0.matchKind))" }.joined(separator: ", ")
        let previewPart = preview.isEmpty ? "No currently listed active matches." : "Matches: \(preview)"
        return "Pattern '\(plan.pattern)': \(plan.exactMatchCount) exact, \(plan.suffixMatchCount) suffix. "
            + "\(plan.scopeDescription) \(previewPart)"
    }

    func instanceHeroCard(for snap: InstanceRuntimeSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            heroTitleBlock(for: snap)
            heroActionRow(for: snap)
        }
        .padding(20)
        .preferenceSurface()
    }

    func heroTitleBlock(for snap: InstanceRuntimeSnapshot) -> some View {
        let isRunning = snap.observedState == .running
        let copied = viewModel.copiedInstanceId == snap.instance.id
        let remote = viewModel.configPreviewByInstance[snap.instance.id]?.first(where: \.isEndpoint)?.value
        let copiedRemote = viewModel.copiedRemoteId == snap.instance.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(snap.instance.name).font(.system(size: 21, weight: .bold))
                PiplyStatusPill(
                    text: snap.observedState.rawValue.capitalized,
                    tint: isRunning
                        ? (snap.health == .degraded ? PiplyTheme.caution : PiplyTheme.success)
                        : (snap.health == .dead ? PiplyTheme.danger : PiplyTheme.detail)
                )
                if isRunning && snap.health == .degraded {
                    PiplyStatusPill(text: "Degraded", tint: PiplyTheme.caution)
                }
                if isRunning && snap.binaryOutdated {
                    Button { viewModel.restartInstance(snap.instance.id) } label: {
                        PiplyStatusPill(text: "Binary Updated · Restart", tint: PiplyTheme.caution)
                    }
                    .buttonStyle(PressFeedback())
                }
                if let sig = snap.logSignal {
                    PiplyStatusPill(
                        text: sig.badge,
                        tint: sig.severity == .ok ? PiplyTheme.success : PiplyTheme.caution
                    )
                }
            }
            HStack(spacing: 8) {
                Button { viewModel.copySocksEndpoint(snap.instance) } label: {
                    HStack(spacing: 5) {
                        Text("socks5://\(snap.instance.socksEndpoint.displayString)").font(PiplyTheme.mono)
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(copied ? PiplyTheme.success : PiplyTheme.accent)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(PiplyTheme.accent.opacity(0.11), in: Capsule())
                }
                .buttonStyle(PressFeedback())
                if let remote {
                    remoteServerButton(instanceId: snap.instance.id, remote: remote, copied: copiedRemote)
                }
                if let pid = snap.pid {
                    Text("PID \(pid)").font(PiplyTheme.mono).foregroundStyle(PiplyTheme.muted)
                }
            }
        }
    }

    func remoteServerButton(instanceId: String, remote: String, copied: Bool) -> some View {
        Button { viewModel.copyRemoteEndpoint(instanceId: instanceId, remote: remote) } label: {
            HStack(spacing: 5) {
                Image(systemName: "server.rack").font(.system(size: 10, weight: .semibold))
                Text(remote).font(PiplyTheme.mono)
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 9.5, weight: .semibold))
            }
            .foregroundStyle(copied ? PiplyTheme.success : PiplyTheme.detail)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(PiplyTheme.inset.opacity(0.82), in: Capsule())
        }
        .buttonStyle(PressFeedback())
        .help("Copy remote server address")
    }

    func heroActionRow(for snap: InstanceRuntimeSnapshot) -> some View {
        let isRunning = snap.observedState == .running
        let busy = viewModel.busyInstanceIds.contains(snap.instance.id)
        return HStack(spacing: 8) {
            Button {
                if isRunning {
                    viewModel.stopInstance(snap.instance.id)
                } else {
                    viewModel.startInstance(snap.instance.id)
                }
            } label: {
                Label(isRunning ? "Stop" : "Start", systemImage: isRunning ? "stop.fill" : "play.fill")
            }
            .buttonStyle(PiplyButtonStyle(role: isRunning ? .caution : .primary, compact: true))
            .disabled(busy)
            if isRunning {
                Button { viewModel.restartInstance(snap.instance.id) } label: {
                    Label("Restart", systemImage: "arrow.clockwise")
                }
                .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                .disabled(busy)
            }
            Button {
                editingInstance = snap.instance
                editingRevision = viewModel.instancesRevision
                showEditor = true
            } label: {
                Label("Edit", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
            .disabled(busy)
            Spacer()
            Button("Remove") { pendingRemoveInstanceId = snap.instance.id }
                .buttonStyle(PiplyButtonStyle(role: .destructive, compact: true))
                .disabled(busy)
        }
    }

    @ViewBuilder
    func dynamicCapabilityGroup(for snap: InstanceRuntimeSnapshot) -> some View {
        let caps = viewModel.capabilitiesByInstance[snap.instance.id] ?? []
        let telemetry = viewModel.telemetryByInstance[snap.instance.id]
        let activeCaps = caps.filter(\.supported)
        if !caps.isEmpty {
            PreferenceGroup("Plugin Capabilities") {
                PreferenceRow(
                    title: "Active Operations",
                    detail: activeCaps.isEmpty
                        ? "L1 process supervision only (no L2 endpoints configured)"
                        : activeCaps.map(\.operationId).joined(separator: " · "),
                    symbol: "puzzlepiece.extension"
                ) {
                    PiplyStatusPill(
                        text: "\(activeCaps.count)/\(caps.count) active",
                        tint: activeCaps.isEmpty ? PiplyTheme.detail : PiplyTheme.accent
                    )
                }
                capabilityControlRows(for: snap, caps: caps, telemetry: telemetry)
            }
        }
    }

    @ViewBuilder
    func capabilityControlRows(
        for snap: InstanceRuntimeSnapshot,
        caps: [CapabilityAvailability],
        telemetry: InstanceTelemetryState?
    ) -> some View {
        if let exits = telemetry?.exits, !exits.isEmpty,
           caps.contains(where: { $0.operationId == "exits.select" && $0.supported }) {
            Divider()
            PreferenceRow(
                title: "Active Exit",
                detail: telemetry?.activeExit ?? "-",
                symbol: "arrow.triangle.branch"
            ) {
                PiplySelectMenu(
                    title: "Active Exit",
                    options: exits.map { ($0, $0) },
                    selection: Binding(
                        get: { telemetry?.activeExit ?? exits[0] },
                        set: { viewModel.requestExitSwitch(instanceId: snap.instance.id, exitName: $0) }
                    ),
                    compact: true,
                    width: 170
                )
            }
        }
        if let cutCap = caps.first(where: { $0.operationId == "flows.cutByName" && $0.supported }) {
            Divider()
            cutFlowsRow(for: snap, capability: cutCap)
        }
        if let flowErr = viewModel.flowsErrorByInstance[snap.instance.id] {
            Divider()
            PreferenceRow(title: "Flows Status", detail: flowErr, symbol: "exclamationmark.circle") {
                EmptyView()
            }
        }
        if let schema = telemetry?.metrics?.schemaSummary, !schema.isEmpty {
            Divider()
            PreferenceRow(
                title: "Observed Unknown Fields",
                detail: schema.map { "\($0.path): \($0.valueType)" }.joined(separator: ", "),
                symbol: "doc.badge.gearshape"
            ) {
                PiplyStatusPill(text: "\(schema.count) fields", tint: PiplyTheme.detail)
            }
        }
    }

    func cutFlowsRow(for snap: InstanceRuntimeSnapshot, capability: CapabilityAvailability) -> some View {
        let scope = capability.matchScopeDescription ?? "Matches exact host and dot-prefixed suffixes."
        return PreferenceRow(title: "Cut Flows by Name", detail: scope, symbol: "scissors") {
            HStack(spacing: 8) {
                TextField("host or suffix", text: $cutPattern)
                    .piplyField(height: 34)
                    .frame(width: 150)
                Button("Cut") {
                    let pat = cutPattern.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !pat.isEmpty else { return }
                    viewModel.requestFlowCut(instanceId: snap.instance.id, pattern: pat)
                }
                .buttonStyle(PiplyButtonStyle(role: .caution, compact: true))
            }
        }
    }
}
