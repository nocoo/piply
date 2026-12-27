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

    var snapshots: [InstanceRuntimeSnapshot] = []
    var plugins: [LoadedPlugin] = []
    var config = PiplyConfig()
    var telemetryByInstance: [String: InstanceTelemetryState] = [:]
    var capabilitiesByInstance: [String: [CapabilityAvailability]] = [:]
    var flowsByInstance: [String: [JSONValue]] = [:]
    var probeReports: [String: SOCKS5ProbeReport] = [:]
    var logsByInstance: [String: LogTailSnapshot] = [:]
    var pluginDoctorByPlugin: [String: PassiveDoctorReport] = [:]
    var loginStatus: LoginRegistrationStatus = .notRegistered
    var cliSymlinkState: CLISymlinkState = .missing(targetDir: "/opt/homebrew/bin")
    var selectedTab: WorkspaceTab = .instances
    var selectedInstanceId: String?
    var copiedInstanceId: String?
    var statusNotice: String?
    var errorNotice: String?
    var onStatusSummaryChanged: ((Int, Bool, Bool) -> Void)?

    private var panelVisible = false
    private var windowVisible = false
    private var refreshTask: Task<Void, Never>?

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
        refreshStaticState()
    }

    var runningCount: Int {
        snapshots.filter { $0.observedState == .running }.count
    }

    func setPanelVisible(_ visible: Bool) {
        panelVisible = visible
        updateOnDemandPolling()
    }

    func setWindowVisible(_ visible: Bool) {
        windowVisible = visible
        updateOnDemandPolling()
    }

    func refreshStaticState() {
        config = (try? configStore.load()) ?? PiplyConfig()
        plugins = (try? registry.discoverAll()) ?? []
        let defs = (try? instanceStore.list()) ?? []
        snapshots = defs.map { supervisor.snapshot(instance: $0) }
        if selectedInstanceId == nil {
            selectedInstanceId = snapshots.first?.instance.id
        }
        loginStatus = LoginItemService.shared.currentStatus()
        cliSymlinkState = LoginItemService.installedCLISymlinkState()
        updateCapabilities()
        notifyMenuBarSummary()
    }

    func refreshPassiveTelemetry() {
        refreshStaticState()
        let currentSnaps = snapshots
        let currentPlugins = Dictionary(uniqueKeysWithValues: plugins.map { ($0.manifest.id, $0) })
        let engine = capabilityEngine
        Task.detached(priority: .utility) { [weak self] in
            var nextTelemetry: [String: InstanceTelemetryState] = [:]
            for snap in currentSnaps where snap.observedState == .running {
                guard let plugin = currentPlugins[snap.instance.pluginId] else { continue }
                var state = InstanceTelemetryState()
                if plugin.manifest.operation(id: "telemetry.metrics")?.effectClass == .passiveRead {
                    state.metrics = try? engine.invoke(
                        plugin: plugin,
                        instance: snap.instance,
                        operationId: "telemetry.metrics",
                        policy: .passiveOnly,
                        includeSafeSchema: true
                    )
                }
                if plugin.manifest.operation(id: "telemetry.status")?.effectClass == .passiveRead {
                    state.status = try? engine.invoke(
                        plugin: plugin,
                        instance: snap.instance,
                        operationId: "telemetry.status",
                        policy: .passiveOnly,
                        includeSafeSchema: true
                    )
                }
                nextTelemetry[snap.instance.id] = state
            }
            let captured = nextTelemetry
            await MainActor.run {
                guard let self, self.panelVisible || self.windowVisible else { return }
                self.telemetryByInstance = captured
            }
        }
    }

    func startInstance(_ id: String) {
        runAction("Started \(id)") {
            _ = try self.supervisor.start(instanceId: id)
        }
    }

    func stopInstance(_ id: String) {
        runAction("Stopped \(id)") {
            guard let inst = try self.instanceStore.get(id: id) else { return }
            let plugin = try? self.registry.loadPlugin(id: inst.pluginId)
            let preferOp = plugin?.manifest.runtime.gracefulShutdown?.preferOperation
            let timeout = plugin?.manifest.runtime.gracefulShutdown?.timeoutSec ?? 3
            try self.supervisor.stop(instanceId: id, timeoutSec: timeout) { state in
                guard let plugin, let opId = preferOp, let ident = state.identity else { return false }
                let res = try? self.capabilityEngine.invoke(
                    plugin: plugin,
                    instance: inst,
                    operationId: opId,
                    policy: .explicitMutation,
                    expectedIdentity: ident
                )
                return res?.outcome == .applied
            }
        }
    }

    func restartInstance(_ id: String) {
        stopInstance(id)
        startInstance(id)
    }

    func startAll() {
        for snap in snapshots where snap.observedState != .running {
            startInstance(snap.instance.id)
        }
    }

    func stopAll() {
        for snap in snapshots where snap.observedState == .running {
            stopInstance(snap.instance.id)
        }
    }

    func saveInstance(_ definition: InstanceDefinition) {
        runAction("Saved \(definition.id)") {
            try self.instanceStore.upsert(definition)
        }
        selectedInstanceId = definition.id
    }

    func deleteInstance(_ id: String) {
        stopInstance(id)
        runAction("Removed \(id)") {
            _ = try self.instanceStore.remove(id: id)
        }
        if selectedInstanceId == id {
            selectedInstanceId = snapshots.first?.instance.id
        }
    }

    func copySocksEndpoint(_ inst: InstanceDefinition) {
        let uri = "socks5://\(inst.socksEndpoint.displayString)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(uri, forType: .string)
        copiedInstanceId = inst.id
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            if copiedInstanceId == inst.id { copiedInstanceId = nil }
        }
    }

    func probeInstance(_ id: String) {
        guard let snap = snapshots.first(where: { $0.instance.id == id }) else { return }
        let verifier = self.verifier
        let opts = SOCKS5ProbeOptions(timeoutMs: config.probeTimeoutMs)
        Task.detached(priority: .userInitiated) { [weak self] in
            let report = verifier.probe(endpoint: snap.instance.socksEndpoint, expectedPid: snap.pid, options: opts)
            await MainActor.run {
                self?.probeReports[id] = report
            }
        }
    }

    func probeAll() {
        for snap in snapshots { probeInstance(snap.instance.id) }
    }

    func loadLogs(_ id: String) {
        guard let snap = snapshots.first(where: { $0.instance.id == id }),
              let plugin = plugins.first(where: { $0.manifest.id == snap.instance.pluginId }) else {
            return
        }
        let redactor = LogRedactor(
            patterns: plugin.manifest.runtime.logRedactPatterns ?? [],
            signals: plugin.manifest.health.logSignals ?? []
        )
        let logURL = paths.logFileURL(for: id)
        let maxLines = config.logBufferLines
        let maxBytes = config.logBufferMaxBytes
        if let tail = try? LogSinkManager.readTail(
            logURL: logURL,
            maxLines: maxLines,
            maxBytes: maxBytes,
            redactor: redactor
        ) {
            logsByInstance[id] = tail
        }
    }

    func switchExit(instanceId: String, exitName: String) {
        runAction("Switched \(instanceId) -> \(exitName)") {
            guard let inst = try self.instanceStore.get(id: instanceId) else { return }
            let plugin = try self.registry.loadPlugin(id: inst.pluginId)
            let ident = self.verifiedIdentity(instanceId: instanceId)
            _ = try self.capabilityEngine.invoke(
                plugin: plugin,
                instance: inst,
                operationId: "exits.select",
                inputs: ["exitName": exitName],
                policy: .explicitMutation,
                expectedIdentity: ident
            )
        }
        refreshPassiveTelemetry()
    }

    func loadFlows(instanceId: String) {
        guard let inst = snapshots.first(where: { $0.instance.id == instanceId })?.instance,
              let plugin = plugins.first(where: { $0.manifest.id == inst.pluginId }) else { return }
        let engine = capabilityEngine
        Task.detached(priority: .userInitiated) { [weak self] in
            let res = try? engine.invoke(
                plugin: plugin,
                instance: inst,
                operationId: "flows.list",
                policy: .passiveOnly
            )
            let items = res?.projected["flows"].flatMap { $0.array(at: []) } ?? []
            await MainActor.run {
                self?.flowsByInstance[instanceId] = items
            }
        }
    }

    func cutFlowsByName(instanceId: String, pattern: String) {
        runAction("Cut flows matching '\(pattern)'") {
            guard let inst = try self.instanceStore.get(id: instanceId) else { return }
            let plugin = try self.registry.loadPlugin(id: inst.pluginId)
            let ident = self.verifiedIdentity(instanceId: instanceId)
            _ = try self.capabilityEngine.invoke(
                plugin: plugin,
                instance: inst,
                operationId: "flows.cutByName",
                inputs: ["name": pattern],
                policy: .explicitMutation,
                expectedIdentity: ident
            )
        }
        loadFlows(instanceId: instanceId)
    }

    func runPluginDoctor(pluginId: String) {
        guard let plugin = plugins.first(where: { $0.manifest.id == pluginId }),
              let inst = snapshots.first(where: { $0.instance.pluginId == pluginId })?.instance else {
            errorNotice = "Configure at least one instance for '\(pluginId)' before running doctor."
            return
        }
        let engine = capabilityEngine
        Task.detached(priority: .userInitiated) { [weak self] in
            let rep = engine.runPassiveDoctor(plugin: plugin, instance: inst, budgetSec: 9.0)
            await MainActor.run {
                self?.pluginDoctorByPlugin[pluginId] = rep
            }
        }
    }

    func trustPlugin(pluginId: String) {
        runAction("Trusted plugin \(pluginId)") {
            let plugin = try self.registry.loadPlugin(id: pluginId)
            let exe = try self.registry.resolveExecutable(for: plugin)
            try self.registry.trustUserPlugin(id: pluginId, resolvedExecutable: exe)
        }
    }

    func saveConfig(_ updated: PiplyConfig) {
        runAction("Saved settings") {
            try self.configStore.save(updated)
        }
    }

    func toggleLoginItem(_ enabled: Bool) {
        switch LoginItemService.shared.apply(enabled: enabled) {
        case let .success(status):
            loginStatus = status
            var next = config
            next.launchAtLogin = enabled
            saveConfig(next)
        case let .failure(err):
            errorNotice = err.message
        }
    }

    func installCLISymlink() {
        switch LoginItemService.installCLISymlink() {
        case let .success(path):
            statusNotice = "Linked CLI at \(path)"
            cliSymlinkState = LoginItemService.installedCLISymlinkState()
        case let .failure(err):
            errorNotice = err.message
        }
    }
}

private extension PiplyViewModel {
    func updateOnDemandPolling() {
        refreshTask?.cancel()
        refreshTask = nil
        if panelVisible || windowVisible {
            refreshPassiveTelemetry()
            refreshTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(4))
                    guard !Task.isCancelled, let self, self.panelVisible || self.windowVisible else { break }
                    self.refreshPassiveTelemetry()
                }
            }
        } else {
            // Release transient heavy collections immediately when no UI surface is open.
            flowsByInstance.removeAll()
            logsByInstance.removeAll()
        }
    }

    func updateCapabilities() {
        var map: [String: [CapabilityAvailability]] = [:]
        for snap in snapshots {
            guard let plugin = plugins.first(where: { $0.manifest.id == snap.instance.pluginId }) else { continue }
            let hasId = verifiedIdentity(instanceId: snap.instance.id) != nil
            map[snap.instance.id] = capabilityEngine.availableCapabilities(
                plugin: plugin,
                instance: snap.instance,
                hasVerifiedIdentity: hasId
            )
        }
        capabilitiesByInstance = map
    }

    func verifiedIdentity(instanceId: String) -> ProcessIdentity? {
        guard let rec = try? supervisor.readPidState(instanceId: instanceId),
              let ident = rec.identity,
              let live = inspector.liveIdentity(pid: ident.pid),
              live.matchesStableIdentity(ident) else {
            return nil
        }
        return ident
    }

    func runAction(_ okMessage: String, work: () throws -> Void) {
        errorNotice = nil
        do {
            try work()
            statusNotice = okMessage
            refreshStaticState()
        } catch let err as PiplyError {
            errorNotice = "[\(err.code.rawValue)] \(err.message)"
        } catch {
            errorNotice = error.localizedDescription
        }
    }

    func notifyMenuBarSummary() {
        let hasConflict = snapshots.contains { $0.observedState == .portConflict || $0.observedState == .ambiguous }
        let hasWarning = snapshots.contains { $0.logSignal?.severity == .warning }
        onStatusSummaryChanged?(runningCount, hasConflict, hasWarning)
    }
}
