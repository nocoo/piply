import Darwin
import Foundation

public struct InstanceRuntimeSnapshot: Sendable, Codable, Equatable {
    public let instance: InstanceDefinition
    public let observedState: ObservedState
    public let recordState: PidRecordState?
    public let pid: Int32?
    public let generation: Int?
    public let launchId: String?
    public let manifestSHA256: String?
    public let executableSHA256: String?
    public let owner: String?
    public let logSignal: LogSignalRule?
    public let startedAtEpochSec: Double?
    public let uptimeSec: Int?
    public let restartCount: Int
    public let health: InstanceHealthStatus
    public let latencyMs: Double?
    public let consecutiveFailures: Int
    public let lastError: String?
    public let binaryOutdated: Bool
    public let diskExecutableSHA256: String?

    public init(
        instance: InstanceDefinition,
        observedState: ObservedState,
        recordState: PidRecordState? = nil,
        pid: Int32? = nil,
        generation: Int? = nil,
        launchId: String? = nil,
        manifestSHA256: String? = nil,
        executableSHA256: String? = nil,
        owner: String? = nil,
        logSignal: LogSignalRule? = nil,
        startedAtEpochSec: Double? = nil,
        uptimeSec: Int? = nil,
        restartCount: Int = 0,
        health: InstanceHealthStatus = .unknown,
        latencyMs: Double? = nil,
        consecutiveFailures: Int = 0,
        lastError: String? = nil,
        binaryOutdated: Bool = false,
        diskExecutableSHA256: String? = nil
    ) {
        self.instance = instance
        self.observedState = observedState
        self.recordState = recordState
        self.pid = pid
        self.generation = generation
        self.launchId = launchId
        self.manifestSHA256 = manifestSHA256
        self.executableSHA256 = executableSHA256
        self.owner = owner
        self.logSignal = logSignal
        self.startedAtEpochSec = startedAtEpochSec
        self.uptimeSec = uptimeSec
        self.restartCount = restartCount
        self.health = health
        self.latencyMs = latencyMs
        self.consecutiveFailures = consecutiveFailures
        self.lastError = lastError
        self.binaryOutdated = binaryOutdated
        self.diskExecutableSHA256 = diskExecutableSHA256
    }
}

public final class InstanceSupervisor: @unchecked Sendable {
    public let paths: ConfigPaths
    let registry: PluginRegistry
    let instanceStore: InstanceStore
    let shutdownStore: InstanceStore
    let writeLease: OwnerWriteLease?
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
    var retryEpochs: [String: UInt64] = [:]
    var backoffInstances: Set<String> = []
    var healthStates: [String: InstanceHealthState] = [:]
    var restartCounts: [String: Int] = [:]
    var pendingStopRestorations: [String: (record: RuntimePidState, prevState: PidRecordState)] = [:]
    var shuttingDown = false
    var beforeSpawnHook: (@Sendable () -> Void)?
    var beforeStartCommitHook: (@Sendable () -> Void)?

    public init(
        paths: ConfigPaths,
        registry: PluginRegistry? = nil,
        inspector: any ProcessInspecting = DarwinProcessInspector(),
        ownerTag: String = "cli",
        readinessTimeoutOverrideSec: Double? = nil,
        clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
        enableAutoRetry: Bool = true,
        writeLease: OwnerWriteLease? = nil
    ) {
        self.paths = paths
        self.registry = registry ?? PluginRegistry(paths: paths, writeLease: writeLease)
        self.instanceStore = InstanceStore(paths: paths, writeLease: writeLease)
        self.shutdownStore = InstanceStore(paths: paths)
        self.writeLease = writeLease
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
            if isShuttingDown() { break }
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
        try startInternal(instanceId: instanceId, expectedRetryEpoch: nil, expectedRowUid: nil)
    }

    func startInternal(
        instanceId: String,
        expectedRetryEpoch: UInt64?,
        expectedRowUid: String? = nil
    ) throws -> RuntimePidState {
        try paths.ensureDirectories()
        guard !isShuttingDown() else {
            throw PiplyError(code: .requestConflict, message: "Owner is shutting down; start rejected.")
        }
        // Phase 1: Reserve under strict lock order (registry.lock -> inst-<id>.lock), then release registry for I/O.
        let reservation = try reserveStart(
            instanceId: instanceId,
            expectedRetryEpoch: expectedRetryEpoch,
            expectedRowUid: expectedRowUid
        )
        if let reused = reservation.reusedRecord {
            notifyObserver()
            return reused
        }
        guard let prepared = reservation.prepared else {
            throw PiplyError(code: .runtimeError, message: "Missing launch preparation for '\(instanceId)'.")
        }
        // Unified post-reservation owner: every pre-spawn or post-spawn failure unwinds cleanly (R4-P1-01).
        var spawnedPending: VerifiedPendingLaunch?
        do {
            beforeSpawnHook?()
            let livePending = try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
                try executeSpawnAndReadiness(
                    reservation: reservation,
                    prepared: prepared,
                    expectedRetryEpoch: expectedRetryEpoch
                )
            }
            spawnedPending = livePending
            beforeStartCommitHook?()
            let committed = try commitStartedLaunch(
                reservation: reservation,
                livePending: livePending,
                expectedRetryEpoch: expectedRetryEpoch
            )
            notifyObserver()
            return committed
        } catch {
            try unwindFailedStart(
                instanceId: instanceId,
                starting: prepared.startingRecord,
                spawnedPending: spawnedPending,
                originalError: error
            )
            throw error
        }
    }

    public func stop(
        instanceId: String,
        timeoutSec: Int? = nil,
        expectedRowUid: String? = nil,
        gracefulControlQuit: ((RuntimePidState) -> Bool)? = nil
    ) throws {
        try writeLease?.requireActive()
        let stoppedGeneration: Int?
        if let expectedRowUid {
            let reservation = try verifyAndReserveStopForRow(instanceId: instanceId, expectedRowUid: expectedRowUid)
            switch reservation {
            case let .alreadyIdle(gen):
                stoppedGeneration = gen
            case let .reserved(prevState, reservedRecord):
                do {
                    stoppedGeneration = try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
                        try stopLocked(
                            instanceId: instanceId,
                            timeoutSec: timeoutSec,
                            reservedStop: (reservedRecord, prevState),
                            bypassLease: false,
                            gracefulControlQuit: gracefulControlQuit
                        )
                    }
                } catch {
                    do {
                        try restoreReservedStopIfStillStopping(reservedRecord: reservedRecord, prevState: prevState)
                    } catch let restoreErr {
                        recordPendingStopRestoration(record: reservedRecord, prevState: prevState)
                        throw PiplyError(
                            code: .runtimeError,
                            message: "Stop failed (\(error)) and restore failed (\(restoreErr))."
                        )
                    }
                    throw error
                }
            }
        } else {
            invalidateRetry(instanceId: instanceId)
            stoppedGeneration = try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
                try stopLocked(
                    instanceId: instanceId,
                    timeoutSec: timeoutSec,
                    bypassLease: false,
                    gracefulControlQuit: gracefulControlQuit
                )
            }
        }
        try commitDesiredStopped(
            instanceId: instanceId,
            expectedStoppedGeneration: stoppedGeneration,
            expectedRowUid: expectedRowUid
        )
        notifyObserver()
    }

    public func restart(
        instanceId: String,
        timeoutSec: Int? = nil,
        gracefulControlQuit: ((RuntimePidState) -> Bool)? = nil
    ) throws -> RuntimePidState {
        let target = try instanceStore.ensureRowIdentity(id: instanceId)
        guard let rowUid = target.rowUid else {
            throw PiplyError(code: .runtimeError, message: "Missing row identity for '\(instanceId)'.")
        }
        try stop(
            instanceId: instanceId,
            timeoutSec: timeoutSec,
            expectedRowUid: rowUid,
            gracefulControlQuit: gracefulControlQuit
        )
        let started = try startInternal(instanceId: instanceId, expectedRetryEpoch: nil, expectedRowUid: rowUid)
        incrementRestartCount(for: instanceId)
        clearHealthState(for: instanceId)
        notifyObserver()
        return started
    }

    public func stopAndRemove(
        instanceId: String,
        timeoutSec: Int? = nil,
        gracefulControlQuit: ((RuntimePidState) -> Bool)? = nil
    ) throws -> InstanceDefinition {
        let target = try instanceStore.ensureRowIdentity(id: instanceId)
        guard let rowUid = target.rowUid else {
            throw PiplyError(code: .runtimeError, message: "Missing row identity for '\(instanceId)'.")
        }
        try stop(
            instanceId: instanceId,
            timeoutSec: timeoutSec,
            expectedRowUid: rowUid,
            gracefulControlQuit: gracefulControlQuit
        )
        // Strict lock order: registry.lock -> inst-<id>.lock; guard rowUid so remove+recreate cannot be deleted.
        let removed = try instanceStore.removeIf(id: instanceId, expectedRowUid: rowUid) {
            try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
                if let residual = try readPidState(instanceId: instanceId) {
                    throw PiplyError(
                        code: .requestConflict,
                        message: "Instance '\(instanceId)' became active (\(residual.state.rawValue)) before removal."
                    )
                }
            }
        }
        notifyObserver()
        return removed
    }

    @discardableResult
    public func shutdownAll(
        policy: QuitPolicy,
        detachSweepTimeoutSec: Double = 1.5,
        gracefulControlQuit: ((InstanceDefinition, RuntimePidState) -> Bool)? = nil
    ) -> [String] {
        beginShutdown()
        var residuals: [String] = []
        let instances: [InstanceDefinition]
        do {
            instances = try shutdownStore.list()
        } catch {
            residuals.append("instances.list: \(error)")
            return residuals
        }
        if policy == .stop || policy == .ask {
            for inst in instances {
                do {
                    invalidateRetry(instanceId: inst.id)
                    let stoppedGen = try FileLock.withLock(at: paths.instanceLockURL(for: inst.id)) {
                        try stopLocked(instanceId: inst.id, timeoutSec: 3, bypassLease: true) { state in
                            gracefulControlQuit?(inst, state) ?? false
                        }
                    }
                    try commitDesiredStopped(
                        instanceId: inst.id,
                        expectedStoppedGeneration: stoppedGen,
                        usingStore: shutdownStore
                    )
                } catch {
                    residuals.append("\(inst.id): \(error)")
                }
            }
            return residuals
        }
        if policy == .detach {
            let sweepDeadline = Date().addingTimeInterval(max(0.05, detachSweepTimeoutSec))
            for inst in instances {
                cleanupUncommittedLaunchOnDetach(instance: inst, deadline: sweepDeadline, residuals: &residuals)
                enforceDetachLogCeiling(instance: inst)
            }
        }
        return residuals
    }
}

extension InstanceSupervisor {
    func cleanupUncommittedLaunchOnDetach(
        instance: InstanceDefinition,
        deadline: Date,
        residuals: inout [String]
    ) {
        do {
            let remaining = max(0.0, deadline.timeIntervalSinceNow)
            try FileLock.withLock(at: paths.instanceLockURL(for: instance.id), timeoutSec: remaining) {
                guard let rec = try readPidState(instanceId: instance.id),
                      rec.state == .starting || rec.state == .pendingExec
                      || (rec.state == .stopping
                          && (rec.stopOriginState == .starting || rec.stopOriginState == .pendingExec)) else {
                    return
                }
                if rec.pid == nil {
                    try removeMatchingPidAndRenderStrict(rec, bypassLease: true)
                    return
                }
                let stopWait = max(1, Int(ceil(max(0.1, deadline.timeIntervalSinceNow))))
                _ = try stopLocked(
                    instanceId: instance.id,
                    timeoutSec: min(3, stopWait),
                    bypassLease: true,
                    gracefulControlQuit: nil
                )
            }
        } catch {
            residuals.append("\(instance.id): \(error)")
        }
    }

    func recordPendingStopRestoration(record: RuntimePidState, prevState: PidRecordState) {
        stateLock.lock()
        pendingStopRestorations[record.instanceId] = (record, prevState)
        stateLock.unlock()
    }

    func pendingStopRestoration(for instanceId: String) -> (record: RuntimePidState, prevState: PidRecordState)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return pendingStopRestorations[instanceId]
    }

    func clearPendingStopRestoration(for instanceId: String) {
        stateLock.lock()
        pendingStopRestorations.removeValue(forKey: instanceId)
        stateLock.unlock()
    }

    func reconcilePendingStopRestorationLocked(instanceId: String) throws {
        guard let pending = pendingStopRestoration(for: instanceId) else { return }
        guard var current = try readPidState(instanceId: instanceId),
              current.state == .stopping,
              current.operationId == pending.record.operationId,
              current.launchId == pending.record.launchId,
              current.generation == pending.record.generation else {
            clearPendingStopRestoration(for: instanceId)
            return
        }
        current.state = pending.prevState
        current.stopOriginState = nil
        try writePidState(current)
        if let ident = current.identity, pending.prevState == .running {
            restoreSupervisionWatcher(record: current, identity: ident)
        }
        clearPendingStopRestoration(for: instanceId)
    }

    func resolveAliveStopTarget(
        record: RuntimePidState,
        ident: ProcessIdentity,
        live: ProcessIdentity,
        effectiveState: PidRecordState,
        bypassLease: Bool
    ) -> PreparedStopTarget {
        if live.matchesStableIdentity(ident) {
            return PreparedStopTarget(record: record, prevState: effectiveState, identity: ident, alreadyGone: false)
        }
        // Same kernel process instance (pid, startTimeEpochUs, uid) whose image changed via exec (R9-P1-01):
        // never misclassify as alreadyGone/PID-reuse and delete the PID record while still alive.
        if live.pid == ident.pid && live.startTimeEpochUs == ident.startTimeEpochUs && live.uid == ident.uid {
            var updated = record
            updated.executablePath = live.executablePath
            return PreparedStopTarget(record: updated, prevState: effectiveState, identity: live, alreadyGone: false)
        }
        cleanupIfMatches(record, bypassLease: bypassLease)
        return PreparedStopTarget(record: record, prevState: record.state, identity: ident, alreadyGone: true)
    }
}
