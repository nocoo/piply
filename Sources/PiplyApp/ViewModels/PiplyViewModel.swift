import AppKit
import Darwin
import Foundation
import Observation
import PiplyCore

enum WorkspaceTab: String, CaseIterable, Identifiable {
    case instances = "Instances"
    case plugins = "Plugins"
    case diagnostics = "Diagnostics"
    case settings = "Settings"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .instances: return "point.3.connected.trianglepath.dotted"
        case .plugins: return "puzzlepiece.extension"
        case .diagnostics: return "stethoscope"
        case .settings: return "gearshape"
        }
    }
}

struct StaticCollectDeps: Sendable {
    let configStore: ConfigStore
    let instanceStore: InstanceStore
    let registry: PluginRegistry
    let supervisor: InstanceSupervisor
    let engine: CapabilityEngine
    let inspector: any ProcessInspecting
    let paths: ConfigPaths
}

struct StaticRefreshPayload: Sendable {
    let config: PiplyConfig
    let configError: String?
    let plugins: [LoadedPlugin]
    let pluginDiagnostics: [PluginDiscoveryDiagnostic]
    let instancesRevision: Int
    let snapshots: [InstanceRuntimeSnapshot]
    let capabilities: [String: [CapabilityAvailability]]
    let configPreviews: [String: [ConfigPreviewItem]]
    let envDiagnostics: EnvironmentDiagnosticsSnapshot
}

/// Thread-safe gate tracking UI visibility epoch & shutdown admission for background worker cancellation (P2-04/R2-P1-06).
final class UIWorkerGate: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch = 0
    private var visible = false
    private var frozen = false
    private let workGroup = DispatchGroup()

    func updateVisibility(visible: Bool) -> Int {
        lock.lock()
        defer { lock.unlock() }
        self.visible = visible
        epoch &+= 1
        return epoch
    }

    func isValid(epoch expected: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return visible && epoch == expected && !frozen
    }

    func setFrozen(_ value: Bool) {
        lock.lock()
        frozen = value
        lock.unlock()
    }

    func isFrozen() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return frozen
    }

    func enterWork() { workGroup.enter() }
    func leaveWork() { workGroup.leave() }

    func drainWork(timeoutSec: Double) -> Bool {
        workGroup.wait(timeout: .now() + max(0.1, timeoutSec)) == .success
    }
}

@Observable
@MainActor
final class PiplyViewModel {
    let paths: ConfigPaths
    let configStore: ConfigStore
    let instanceStore: InstanceStore
    let registry: PluginRegistry
    let supervisor: InstanceSupervisor
    let capabilityEngine: CapabilityEngine
    let inspector: any ProcessInspecting
    let verifier: SOCKS5Verifier
    let workQueue = DispatchQueue(label: "ai.hexly.piply.ui.work", qos: .userInitiated)
    let telemetryQueue = DispatchQueue(label: "ai.hexly.piply.ui.telemetry", qos: .utility)
    let workerGate = UIWorkerGate()

    var snapshots: [InstanceRuntimeSnapshot] = []
    var instancesRevision = 0
    var plugins: [LoadedPlugin] = []
    var pluginDiagnostics: [PluginDiscoveryDiagnostic] = []
    var config = PiplyConfig()
    var envDiagnostics: EnvironmentDiagnosticsSnapshot
    var telemetryByInstance: [String: InstanceTelemetryState] = [:]
    var capabilitiesByInstance: [String: [CapabilityAvailability]] = [:]
    var configPreviewByInstance: [String: [ConfigPreviewItem]] = [:]
    var flowsByInstance: [String: [JSONValue]] = [:]
    var flowsErrorByInstance: [String: String] = [:]
    var probeReports: [String: SOCKS5ProbeReport] = [:]
    var logsByInstance: [String: LogTailSnapshot] = [:]
    var pluginDoctorByPlugin: [String: PassiveDoctorReport] = [:]
    var busyInstanceIds: Set<String> = []
    var loginStatus: LoginRegistrationStatus = .notRegistered
    var cliSymlinkState: CLISymlinkState = .missing(targetDir: "/opt/homebrew/bin")
    var selectedTab: WorkspaceTab = .instances
    var selectedInstanceId: String?
    var copiedInstanceId: String?
    var copiedRemoteId: String?
    var statusNotice: String?
    var errorNotice: String?
    var pendingAddInstanceEditor = false
    var pendingOpenLogsForInstanceId: String?
    var pendingExitSwitchPlan: ExitSwitchPlan?
    var pendingFlowCutPlan: FlowCutPlan?
    var onStatusSummaryChanged: ((Int, Bool, Bool) -> Void)?

    var panelVisible = false
    var windowVisible = false
    var visibilityEpoch = 0
    var refreshTask: Task<Void, Never>?
    var staticRefreshScheduled = false
    var detailTasks: [String: Task<Void, Never>] = [:]

    init(paths: ConfigPaths, supervisor: InstanceSupervisor, writeLease: OwnerWriteLease? = nil) {
        self.paths = paths
        self.configStore = ConfigStore(paths: paths, writeLease: writeLease)
        self.instanceStore = InstanceStore(paths: paths, writeLease: writeLease)
        self.registry = PluginRegistry(paths: paths, writeLease: writeLease)
        self.supervisor = supervisor
        let insp = DarwinProcessInspector()
        self.inspector = insp
        self.capabilityEngine = CapabilityEngine(
            prover: DarwinPeerIdentityProver(inspector: insp),
            acceptanceStore: UpgradeAcceptanceStore(paths: paths),
            writeLease: writeLease
        )
        self.verifier = SOCKS5Verifier(ownershipChecker: insp)
        self.envDiagnostics = EnvironmentDiagnosticsSnapshot.placeholder(paths: paths)
    }

    func setAdmissionFrozen(_ frozen: Bool) {
        workerGate.setFrozen(frozen)
    }

    nonisolated func drainPendingWork(timeoutSec: Double = 4.0) -> Bool {
        workerGate.drainWork(timeoutSec: timeoutSec)
    }

    var runningCount: Int {
        snapshots.filter { $0.observedState == .running }.count
    }

    var isUIVisible: Bool { panelVisible || windowVisible }

    func setPanelVisible(_ visible: Bool) {
        panelVisible = visible
        updateOnDemandPolling()
    }

    func setWindowVisible(_ visible: Bool) {
        windowVisible = visible
        updateOnDemandPolling()
    }

    func requestOpenAddEditor() {
        selectedTab = .instances
        pendingAddInstanceEditor = true
    }

    func requestOpenLogs(for instanceId: String) {
        selectedTab = .instances
        selectedInstanceId = instanceId
        pendingOpenLogsForInstanceId = instanceId
    }

    func scheduleCoalescedStaticRefresh() {
        guard !staticRefreshScheduled else { return }
        staticRefreshScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard let self else { return }
            self.staticRefreshScheduled = false
            self.refreshStaticState()
        }
    }

    func refreshStaticState() {
        let includeDetails = isUIVisible
        let deps = StaticCollectDeps(
            configStore: configStore,
            instanceStore: instanceStore,
            registry: registry,
            supervisor: supervisor,
            engine: capabilityEngine,
            inspector: inspector,
            paths: paths
        )
        runOnWorkQueue { [weak self] in
            let payload = autoreleasepool {
                Self.collectStaticState(deps: deps, includeDetails: includeDetails)
            }
            Task { @MainActor in
                self?.applyStaticPayload(payload, includeDetails: includeDetails)
            }
        }
    }

    func refreshPassiveTelemetry() {
        refreshStaticState()
        guard isUIVisible else { return }
        let epoch = visibilityEpoch
        detailTasks["telemetry"]?.cancel()
        detailTasks["telemetry"] = Task { [weak self] in
            await self?.runTelemetryBatch(expectedEpoch: epoch)
        }
    }

    func runOnWorkQueue(
        epoch: Int? = nil,
        onCancel: (@Sendable () -> Void)? = nil,
        work block: @escaping @Sendable () -> Void
    ) {
        let gate = workerGate
        guard !gate.isFrozen() else {
            onCancel?()
            return
        }
        gate.enterWork()
        workQueue.async {
            defer { gate.leaveWork() }
            if let epoch, !gate.isValid(epoch: epoch) {
                onCancel?()
                return
            }
            block()
        }
    }

    func runOnTelemetryQueue(epoch: Int? = nil, _ block: @escaping @Sendable () -> Void) {
        let gate = workerGate
        guard !gate.isFrozen() else { return }
        gate.enterWork()
        telemetryQueue.async {
            defer { gate.leaveWork() }
            if let epoch, !gate.isValid(epoch: epoch) { return }
            block()
        }
    }

    func updateOnDemandPolling() {
        visibilityEpoch = workerGate.updateVisibility(visible: isUIVisible)
        refreshTask?.cancel()
        refreshTask = nil
        if isUIVisible {
            let epoch = visibilityEpoch
            refreshStaticState()
            refreshTask = Task { @MainActor [weak self] in
                var firstTick = true
                while !Task.isCancelled {
                    guard let self, self.isUIVisible, self.visibilityEpoch == epoch else { break }
                    await self.runTelemetryBatch(expectedEpoch: epoch)
                    let intervalMs = firstTick ? 1200 : 2000
                    firstTick = false
                    try? await Task.sleep(for: .milliseconds(intervalMs))
                }
            }
        } else {
            for task in detailTasks.values { task.cancel() }
            detailTasks.removeAll()
            telemetryByInstance.removeAll()
            configPreviewByInstance.removeAll()
            flowsByInstance.removeAll()
            flowsErrorByInstance.removeAll()
            logsByInstance.removeAll()
            probeReports.removeAll()
            pluginDoctorByPlugin.removeAll()
            pendingExitSwitchPlan = nil
            pendingFlowCutPlan = nil
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) {
                malloc_zone_pressure_relief(nil, 0)
            }
        }
    }
}

private extension PiplyViewModel {
    func applyStaticPayload(_ payload: StaticRefreshPayload, includeDetails: Bool) {
        config = payload.config
        if let cfgErr = payload.configError { errorNotice = cfgErr }
        plugins = payload.plugins
        pluginDiagnostics = payload.pluginDiagnostics
        instancesRevision = payload.instancesRevision
        snapshots = payload.snapshots
        if includeDetails {
            capabilitiesByInstance = payload.capabilities
            configPreviewByInstance = payload.configPreviews
            envDiagnostics = payload.envDiagnostics
            loginStatus = LoginItemService.shared.currentStatus()
            cliSymlinkState = LoginItemService.installedCLISymlinkState()
        }
        if selectedInstanceId == nil || !snapshots.contains(where: { $0.instance.id == selectedInstanceId }) {
            selectedInstanceId = snapshots.first?.instance.id
        }
        notifyMenuBarSummary()
    }

    func runTelemetryBatch(expectedEpoch: Int) async {
        let currentSnaps = snapshots
        let currentPlugins = Dictionary(uniqueKeysWithValues: plugins.map { ($0.manifest.id, $0) })
        let engine = capabilityEngine
        let sup = supervisor
        let gate = workerGate
        let queue = telemetryQueue
        guard !gate.isFrozen() else { return }
        gate.enterWork()
        let captured = await withCheckedContinuation { continuation in
            queue.async {
                defer { gate.leaveWork() }
                var nextTelemetry: [String: InstanceTelemetryState] = [:]
                for snap in currentSnaps where snap.observedState == .running {
                    guard gate.isValid(epoch: expectedEpoch) else { break }
                    guard let plugin = currentPlugins[snap.instance.pluginId] else { continue }
                    let pinned = try? sup.readPidState(instanceId: snap.instance.id)
                    var state = InstanceTelemetryState()
                    if plugin.manifest.operation(id: "telemetry.metrics")?.effectClass == .passiveRead {
                        guard gate.isValid(epoch: expectedEpoch) else { break }
                        state.metrics = try? engine.invoke(
                            plugin: plugin,
                            instance: snap.instance,
                            operationId: "telemetry.metrics",
                            policy: .passiveOnly,
                            pinnedState: pinned,
                            includeSafeSchema: true
                        )
                    }
                    if plugin.manifest.operation(id: "telemetry.status")?.effectClass == .passiveRead {
                        guard gate.isValid(epoch: expectedEpoch) else { break }
                        state.status = try? engine.invoke(
                            plugin: plugin,
                            instance: snap.instance,
                            operationId: "telemetry.status",
                            policy: .passiveOnly,
                            pinnedState: pinned,
                            includeSafeSchema: true
                        )
                    }
                    nextTelemetry[snap.instance.id] = state
                }
                continuation.resume(returning: nextTelemetry)
            }
        }
        guard !Task.isCancelled, isUIVisible, visibilityEpoch == expectedEpoch else { return }
        applyMergedTelemetry(captured)
    }

    func applyMergedTelemetry(_ captured: [String: InstanceTelemetryState]) {
        let now = Date().timeIntervalSince1970
        var merged: [String: InstanceTelemetryState] = [:]
        for (id, rawState) in captured {
            var next = rawState
            next.mergeHistory(from: telemetryByInstance[id], now: now)
            merged[id] = next
        }
        telemetryByInstance = merged
    }

    func notifyMenuBarSummary() {
        let hasCritical = snapshots.contains { snap in
            snap.observedState == .portConflict
                || snap.observedState == .ambiguous
                || snap.observedState == .backoff
                || snap.health == .dead
        }
        let hasWarning = snapshots.contains { snap in
            snap.health == .degraded
                || snap.binaryOutdated
                || snap.logSignal?.severity == .warning
        }
        onStatusSummaryChanged?(runningCount, hasCritical, hasWarning)
    }

    nonisolated static func collectStaticState(
        deps: StaticCollectDeps,
        includeDetails: Bool
    ) -> StaticRefreshPayload {
        var configError: String?
        let cfg: PiplyConfig
        do {
            cfg = try deps.configStore.load()
        } catch {
            cfg = PiplyConfig()
            configError = "\(error)"
        }
        let discovery = try? deps.registry.discoverWithDiagnostics()
        let discoveredPlugins = discovery?.plugins ?? []
        let discoveredDiagnostics = discovery?.diagnostics ?? []
        let pluginsById = Dictionary(uniqueKeysWithValues: discoveredPlugins.map { ($0.manifest.id, $0) })
        let regFile = (try? deps.instanceStore.loadFile()) ?? InstanceRegistryFile()
        let defs = regFile.instances
        let snaps = defs.map { deps.supervisor.snapshot(instance: $0, plugin: pluginsById[$0.pluginId]) }
        var capMap: [String: [CapabilityAvailability]] = [:]
        var previewMap: [String: [ConfigPreviewItem]] = [:]
        if includeDetails {
            for snap in snaps {
                guard let plugin = pluginsById[snap.instance.pluginId] else { continue }
                let pinned = try? deps.supervisor.readPidState(instanceId: snap.instance.id)
                let verified = Self.verifiedIdentity(
                    supervisor: deps.supervisor,
                    inspector: deps.inspector,
                    id: snap.instance.id
                )
                capMap[snap.instance.id] = deps.engine.availableCapabilities(
                    plugin: plugin,
                    instance: snap.instance,
                    hasVerifiedIdentity: verified != nil,
                    pinnedState: pinned
                )
                previewMap[snap.instance.id] = ConfigPreviewExtractor.extract(instance: snap.instance, plugin: plugin)
            }
        }
        let envDiag = includeDetails
            ? EnvironmentDiagnosticsSnapshot.inspect(paths: deps.paths, knownOnlineOwner: true)
            : EnvironmentDiagnosticsSnapshot.placeholder(paths: deps.paths)
        return StaticRefreshPayload(
            config: cfg,
            configError: configError,
            plugins: discoveredPlugins,
            pluginDiagnostics: discoveredDiagnostics,
            instancesRevision: regFile.revision,
            snapshots: snaps,
            capabilities: capMap,
            configPreviews: previewMap,
            envDiagnostics: envDiag
        )
    }

    nonisolated static func verifiedIdentity(
        supervisor: InstanceSupervisor,
        inspector: any ProcessInspecting,
        id: String
    ) -> ProcessIdentity? {
        guard let rec = try? supervisor.readPidState(instanceId: id),
              let ident = rec.identity,
              let live = inspector.liveIdentity(pid: ident.pid),
              live.matchesStableIdentity(ident) else {
            return nil
        }
        return ident
    }
}
