import AppKit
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

struct InstanceTelemetryState: Equatable {
    var metrics: CapabilityInvocationResult?
    var status: CapabilityInvocationResult?

    var rttMs: Double? { metrics?.projected["rttMs"].flatMap { $0.double(at: []) } }
    var lossPct: Double? { metrics?.projected["lossPct"].flatMap { $0.double(at: []) } }
    var activeExit: String? { status?.projected["activeExit"].flatMap { $0.string(at: []) } }
    var exits: [String] { status?.projected["exits"].flatMap { $0.stringArray(at: []) } ?? [] }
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
    let snapshots: [InstanceRuntimeSnapshot]
    let capabilities: [String: [CapabilityAvailability]]
    let envDiagnostics: EnvironmentDiagnosticsSnapshot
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

    var snapshots: [InstanceRuntimeSnapshot] = []
    var plugins: [LoadedPlugin] = []
    var pluginDiagnostics: [PluginDiscoveryDiagnostic] = []
    var config = PiplyConfig()
    var envDiagnostics: EnvironmentDiagnosticsSnapshot
    var telemetryByInstance: [String: InstanceTelemetryState] = [:]
    var capabilitiesByInstance: [String: [CapabilityAvailability]] = [:]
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

    init(paths: ConfigPaths, supervisor: InstanceSupervisor) {
        self.paths = paths
        self.configStore = ConfigStore(paths: paths)
        self.instanceStore = InstanceStore(paths: paths)
        self.registry = PluginRegistry(paths: paths)
        self.supervisor = supervisor
        let insp = DarwinProcessInspector()
        self.inspector = insp
        self.capabilityEngine = CapabilityEngine(prover: DarwinPeerIdentityProver(inspector: insp))
        self.verifier = SOCKS5Verifier(ownershipChecker: insp)
        self.envDiagnostics = EnvironmentDiagnosticsSnapshot.inspect(paths: paths)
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
            let payload = Self.collectStaticState(deps: deps)
            Task { @MainActor in
                self?.applyStaticPayload(payload)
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

    func runOnWorkQueue(_ block: @escaping @Sendable () -> Void) {
        workQueue.async(execute: block)
    }

    func updateOnDemandPolling() {
        visibilityEpoch &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        if isUIVisible {
            let epoch = visibilityEpoch
            refreshStaticState()
            refreshTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self, self.isUIVisible, self.visibilityEpoch == epoch else { break }
                    await self.runTelemetryBatch(expectedEpoch: epoch)
                    try? await Task.sleep(for: .seconds(4))
                }
            }
        } else {
            for task in detailTasks.values { task.cancel() }
            detailTasks.removeAll()
            telemetryByInstance.removeAll()
            flowsByInstance.removeAll()
            flowsErrorByInstance.removeAll()
            logsByInstance.removeAll()
        }
    }
}

private extension PiplyViewModel {
    func applyStaticPayload(_ payload: StaticRefreshPayload) {
        config = payload.config
        if let cfgErr = payload.configError { errorNotice = cfgErr }
        plugins = payload.plugins
        pluginDiagnostics = payload.pluginDiagnostics
        snapshots = payload.snapshots
        capabilitiesByInstance = payload.capabilities
        envDiagnostics = payload.envDiagnostics
        if selectedInstanceId == nil || !snapshots.contains(where: { $0.instance.id == selectedInstanceId }) {
            selectedInstanceId = snapshots.first?.instance.id
        }
        loginStatus = LoginItemService.shared.currentStatus()
        cliSymlinkState = LoginItemService.installedCLISymlinkState()
        notifyMenuBarSummary()
    }

    func runTelemetryBatch(expectedEpoch: Int) async {
        let currentSnaps = snapshots
        let currentPlugins = Dictionary(uniqueKeysWithValues: plugins.map { ($0.manifest.id, $0) })
        let engine = capabilityEngine
        let sup = supervisor
        let captured = await withCheckedContinuation { continuation in
            workQueue.async {
                var nextTelemetry: [String: InstanceTelemetryState] = [:]
                for snap in currentSnaps where snap.observedState == .running {
                    guard let plugin = currentPlugins[snap.instance.pluginId] else { continue }
                    let pinned = try? sup.readPidState(instanceId: snap.instance.id)
                    var state = InstanceTelemetryState()
                    if plugin.manifest.operation(id: "telemetry.metrics")?.effectClass == .passiveRead {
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
        telemetryByInstance = captured
    }

    func notifyMenuBarSummary() {
        let hasConflict = snapshots.contains { $0.observedState == .portConflict || $0.observedState == .ambiguous }
        let hasWarning = snapshots.contains { $0.logSignal?.severity == .warning }
        onStatusSummaryChanged?(runningCount, hasConflict, hasWarning)
    }

    nonisolated static func collectStaticState(deps: StaticCollectDeps) -> StaticRefreshPayload {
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
        let defs = (try? deps.instanceStore.list()) ?? []
        let snaps = defs.map { deps.supervisor.snapshot(instance: $0, plugin: pluginsById[$0.pluginId]) }
        var capMap: [String: [CapabilityAvailability]] = [:]
        for snap in snaps {
            guard let plugin = pluginsById[snap.instance.pluginId] else { continue }
            let verified = Self.verifiedIdentity(
                supervisor: deps.supervisor,
                inspector: deps.inspector,
                id: snap.instance.id
            )
            capMap[snap.instance.id] = deps.engine.availableCapabilities(
                plugin: plugin,
                instance: snap.instance,
                hasVerifiedIdentity: verified != nil
            )
        }
        return StaticRefreshPayload(
            config: cfg,
            configError: configError,
            plugins: discoveredPlugins,
            pluginDiagnostics: discoveredDiagnostics,
            snapshots: snaps,
            capabilities: capMap,
            envDiagnostics: EnvironmentDiagnosticsSnapshot.inspect(paths: deps.paths)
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
