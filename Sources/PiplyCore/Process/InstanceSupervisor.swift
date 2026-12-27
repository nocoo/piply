import Darwin
import Foundation

public struct InstanceRuntimeSnapshot: Sendable, Codable, Equatable {
    public let instance: InstanceDefinition
    public let observedState: ObservedState
    public let recordState: PidRecordState?
    public let pid: Int32?
    public let generation: Int?
    public let owner: String?
    public let logSignal: LogSignalRule?

    public init(
        instance: InstanceDefinition,
        observedState: ObservedState,
        recordState: PidRecordState? = nil,
        pid: Int32? = nil,
        generation: Int? = nil,
        owner: String? = nil,
        logSignal: LogSignalRule? = nil
    ) {
        self.instance = instance
        self.observedState = observedState
        self.recordState = recordState
        self.pid = pid
        self.generation = generation
        self.owner = owner
        self.logSignal = logSignal
    }
}

public final class InstanceSupervisor: @unchecked Sendable {
    public let paths: ConfigPaths
    let registry: PluginRegistry
    let instanceStore: InstanceStore
    let launchBuilder: InstanceLaunchBuilder
    let spawner: GatedSpawner
    let inspector: any ProcessInspecting
    let reaper: ChildReaper
    let ownerTag: String
    let readinessTimeoutOverrideSec: Double?
    let clock: @Sendable () -> Double
    let enableAutoRetry: Bool
    let retryQueue = DispatchQueue(label: "ai.hexly.piply.retry", qos: .utility)

    let stateLock = NSLock()
    var directChildPids: Set<Int32> = []
    var redactorCache: [String: LogRedactor] = [:]
    var runtimeObserver: (@Sendable () -> Void)?
    var retryPolicies: [String: BackoffPolicy] = [:]
    var retryTimers: [String: DispatchWorkItem] = [:]
    var backoffInstances: Set<String> = []
    var shuttingDown = false

    public init(
        paths: ConfigPaths,
        registry: PluginRegistry? = nil,
        inspector: any ProcessInspecting = DarwinProcessInspector(),
        ownerTag: String = "cli",
        readinessTimeoutOverrideSec: Double? = nil,
        clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
        enableAutoRetry: Bool = true
    ) {
        self.paths = paths
        self.registry = registry ?? PluginRegistry(paths: paths)
        self.instanceStore = InstanceStore(paths: paths)
        self.launchBuilder = InstanceLaunchBuilder(paths: paths, ownerTag: ownerTag)
        self.spawner = GatedSpawner()
        self.inspector = inspector
        self.reaper = ChildReaper(inspector: inspector)
        self.ownerTag = ownerTag
        self.readinessTimeoutOverrideSec = readinessTimeoutOverrideSec
        self.clock = clock
        self.enableAutoRetry = enableAutoRetry
    }

    public func setRuntimeObserver(_ observer: (@Sendable () -> Void)?) {
        stateLock.lock()
        runtimeObserver = observer
        stateLock.unlock()
    }

    public func readPidState(instanceId: String) throws -> RuntimePidState? {
        let url = paths.pidStateURL(for: instanceId)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(RuntimePidState.self, from: data)
    }

    public func reconcileOnStartup() throws {
        try paths.ensureDirectories()
        let instances = try instanceStore.list()
        for inst in instances {
            try FileLock.withLock(at: paths.instanceLockURL(for: inst.id)) {
                try reconcileLocked(instanceId: inst.id)
            }
        }
    }

    public func startAutoStartInstances() {
        let instances = (try? instanceStore.list()) ?? []
        for inst in instances where inst.autoStart {
            if snapshot(instance: inst).observedState == .stopped {
                _ = try? start(instanceId: inst.id)
            }
        }
    }

    /// Purely passive snapshot: never opens active TCP connections; reuses preloaded plugin to avoid redundant hashing.
    public func snapshot(instance: InstanceDefinition, plugin: LoadedPlugin? = nil) -> InstanceRuntimeSnapshot {
        guard let record = try? readPidState(instanceId: instance.id) else {
            let state: ObservedState = isInBackoff(instanceId: instance.id) ? .backoff : .stopped
            return makeSnapshot(instance: instance, state: state)
        }
        if record.state == .ambiguous {
            return makeSnapshot(instance: instance, state: .ambiguous, record: record, pid: nil)
        }
        if record.state == .starting {
            return makeSnapshot(instance: instance, state: .starting, record: record, pid: nil)
        }
        if record.state == .pendingExec {
            return makeSnapshot(instance: instance, state: .starting, record: record, pid: record.pid)
        }
        guard let ident = record.identity,
              let live = inspector.liveIdentity(pid: ident.pid),
              live.matchesStableIdentity(ident) else {
            let state: ObservedState = isInBackoff(instanceId: instance.id) ? .backoff : .stopped
            return makeSnapshot(instance: instance, state: state)
        }
        let signal = latestLogSignal(instance: instance, record: record, plugin: plugin)
        let obs: ObservedState = record.state == .stopping ? .stopping : .running
        return makeSnapshot(instance: instance, state: obs, record: record, pid: ident.pid, signal: signal)
    }

    public func start(instanceId: String) throws -> RuntimePidState {
        try paths.ensureDirectories()
        cancelRetry(instanceId: instanceId)
        guard let instance = try instanceStore.get(id: instanceId) else {
            throw PiplyError(code: .notFound, message: "Instance '\(instanceId)' not found.")
        }
        if let existing = try readPidState(instanceId: instanceId), existing.state == .ambiguous {
            throw PiplyError(
                code: .ambiguousTarget,
                message: "Instance '\(instanceId)' is quarantined as ambiguous; inspect before starting."
            )
        }
        let plugin = try registry.loadPlugin(id: instance.pluginId)
        let exePath = try registry.resolveExecutable(for: plugin, override: instance.executableOverride)
        try registry.requireTrustedForExecution(plugin: plugin, executablePath: exePath)
        try launchBuilder.validatePreSpawn(instance: instance, plugin: plugin)

        var reusedExisting = false
        let record = try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
            if let reused = try checkExistingBeforeStart(instanceId: instanceId) {
                reusedExisting = true
                return reused
            }
            if isPortOccupiedExternally(endpoint: instance.socksEndpoint) {
                throw PiplyError(
                    code: .portConflict,
                    message: "SOCKS port \(instance.socksEndpoint.displayString) is already in use."
                )
            }
            return try launchLocked(instance: instance, plugin: plugin, exePath: exePath)
        }
        // Strict lock order (owner -> registry -> inst): commit desiredState AFTER releasing inst lock.
        do {
            try instanceStore.setDesiredState(
                id: instanceId,
                state: .running,
                expectedLaunchMatch: reusedExisting ? nil : instance
            )
        } catch {
            if !reusedExisting, let ident = record.identity {
                try? FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
                    rollbackPostExec(identity: ident, record: record, matchExecutable: true)
                }
            }
            throw error
        }
        notifyObserver()
        return record
    }

    public func stop(
        instanceId: String,
        timeoutSec: Int? = nil,
        gracefulControlQuit: ((RuntimePidState) -> Bool)? = nil
    ) throws {
        cancelRetry(instanceId: instanceId)
        try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
            guard var record = try readPidState(instanceId: instanceId) else { return }
            guard let ident = record.identity else {
                if record.state == .ambiguous {
                    throw PiplyError(
                        code: .ambiguousTarget,
                        message: "Instance '\(instanceId)' is quarantined as ambiguous without process identity."
                    )
                }
                cleanupStoppedRecord(record)
                return
            }
            let live = inspector.liveIdentity(pid: ident.pid)
            if live == nil {
                if isPidDefinitelyAbsent(ident.pid) {
                    cleanupStoppedRecord(record)
                    return
                }
                record.state = .ambiguous
                try writePidState(record)
                throw PiplyError(
                    code: .ambiguousTarget,
                    message: "Unable to verify identity of pid \(ident.pid); quarantined as ambiguous."
                )
            }
            guard let live, live.matchesStableIdentity(ident) else {
                cleanupStoppedRecord(record)
                return
            }
            record.state = .stopping
            try writePidState(record)
            reaper.cancelWatch(instanceId: instanceId, generation: record.generation)

            let waitSec = max(1, timeoutSec ?? 3)
            if let quitHook = gracefulControlQuit, quitHook(record) {
                if waitForExit(identity: ident, timeoutSec: Double(waitSec), matchExecutable: true) {
                    cleanupStoppedRecord(record)
                    return
                }
            }
            try terminateVerified(identity: ident, timeoutSec: Double(waitSec), matchExecutable: true)
            cleanupStoppedRecord(record)
        }
        try? instanceStore.setDesiredState(id: instanceId, state: .stopped)
        notifyObserver()
    }

    public func restart(
        instanceId: String,
        timeoutSec: Int? = nil,
        gracefulControlQuit: ((RuntimePidState) -> Bool)? = nil
    ) throws -> RuntimePidState {
        try stop(instanceId: instanceId, timeoutSec: timeoutSec, gracefulControlQuit: gracefulControlQuit)
        return try start(instanceId: instanceId)
    }

    public func stopAndRemove(
        instanceId: String,
        timeoutSec: Int? = nil,
        gracefulControlQuit: ((RuntimePidState) -> Bool)? = nil
    ) throws -> InstanceDefinition {
        try stop(instanceId: instanceId, timeoutSec: timeoutSec, gracefulControlQuit: gracefulControlQuit)
        // Strict lock order: registry.lock -> inst-<id>.lock prevents concurrent start between stop and delete.
        let removed = try instanceStore.removeIf(id: instanceId) {
            try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
                if let residual = try readPidState(instanceId: instanceId) {
                    throw PiplyError(
                        code: .requestConflict,
                        message: "Instance '\(instanceId)' became active (\(residual.state.rawValue)) before removal."
                    )
                }
            }
        }
        try? FileManager.default.removeItem(at: paths.generationURL(for: instanceId))
        notifyObserver()
        return removed
    }

    public func shutdownAll(
        policy: QuitPolicy,
        gracefulControlQuit: ((InstanceDefinition, RuntimePidState) -> Bool)? = nil
    ) {
        beginShutdown()
        let instances = (try? instanceStore.list()) ?? []
        if policy == .stop {
            for inst in instances {
                try? stop(instanceId: inst.id, timeoutSec: 3) { state in
                    gracefulControlQuit?(inst, state) ?? false
                }
            }
            return
        }
        if policy == .detach {
            for inst in instances {
                handleDetachLogPolicy(instance: inst, gracefulControlQuit: gracefulControlQuit)
            }
        }
    }
}
