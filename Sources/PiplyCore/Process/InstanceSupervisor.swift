import Darwin
import Foundation

public struct InstanceRuntimeSnapshot: Sendable, Codable, Equatable {
    public let instance: InstanceDefinition
    public let observedState: ObservedState
    public let pid: Int32?
    public let generation: Int?
    public let owner: String?
    public let logSignal: LogSignalRule?
}

public final class InstanceSupervisor: @unchecked Sendable {
    public let paths: ConfigPaths
    private let registry: PluginRegistry
    private let instanceStore: InstanceStore
    private let launchBuilder: InstanceLaunchBuilder
    private let spawner: GatedSpawner
    private let inspector: any ProcessInspecting
    private let reaper: ChildReaper
    private let ownerTag: String
    private let stateLock = NSLock()
    private var ambiguousIds: Set<String> = []

    public init(
        paths: ConfigPaths,
        registry: PluginRegistry? = nil,
        inspector: any ProcessInspecting = DarwinProcessInspector(),
        ownerTag: String = "cli"
    ) {
        self.paths = paths
        self.registry = registry ?? PluginRegistry(paths: paths)
        self.instanceStore = InstanceStore(paths: paths)
        self.launchBuilder = InstanceLaunchBuilder(paths: paths, ownerTag: ownerTag)
        self.spawner = GatedSpawner()
        self.inspector = inspector
        self.reaper = ChildReaper(inspector: inspector)
        self.ownerTag = ownerTag
    }

    public func readPidState(instanceId: String) throws -> RuntimePidState? {
        let url = paths.pidStateURL(for: instanceId)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(RuntimePidState.self, from: data)
    }

    /// Reconciles runtime state files under caller's exclusive owner.lock.
    public func reconcileOnStartup() throws {
        try paths.ensureDirectories()
        let instances = try instanceStore.list()
        for inst in instances {
            try FileLock.withLock(at: paths.instanceLockURL(for: inst.id)) {
                try reconcileLocked(instanceId: inst.id)
            }
        }
    }

    public func snapshot(instance: InstanceDefinition) -> InstanceRuntimeSnapshot {
        if isAmbiguous(instance.id) {
            return makeSnapshot(instance: instance, state: .ambiguous)
        }
        guard let record = try? readPidState(instanceId: instance.id) else {
            let state: ObservedState = isPortOccupiedExternally(endpoint: instance.socksEndpoint)
                ? .portConflict
                : .stopped
            return makeSnapshot(instance: instance, state: state)
        }
        if record.state == .starting {
            return makeSnapshot(instance: instance, state: .starting, record: record)
        }
        guard let ident = record.identity,
              let live = inspector.liveIdentity(pid: ident.pid),
              live.matchesStableIdentity(ident) else {
            return makeSnapshot(instance: instance, state: .stopped)
        }
        let signal = latestLogSignal(instance: instance, record: record)
        let obs: ObservedState = record.state == .stopping ? .stopping : .running
        return makeSnapshot(instance: instance, state: obs, record: record, pid: ident.pid, signal: signal)
    }

    public func start(instanceId: String) throws -> RuntimePidState {
        try paths.ensureDirectories()
        guard let instance = try instanceStore.get(id: instanceId) else {
            throw PiplyError(code: .notFound, message: "Instance '\(instanceId)' not found.")
        }
        if isAmbiguous(instanceId) {
            throw PiplyError(
                code: .ambiguousTarget,
                message: "Instance '\(instanceId)' is quarantined as ambiguous; inspect before starting."
            )
        }
        let plugin = try registry.loadPlugin(id: instance.pluginId)
        let exePath = try registry.resolveExecutable(for: plugin, override: instance.executableOverride)
        try registry.requireTrustedForExecution(plugin: plugin, executablePath: exePath)
        try launchBuilder.validatePreSpawn(instance: instance, plugin: plugin)

        return try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
            if let existing = try readPidState(instanceId: instanceId),
               let ident = existing.identity,
               let live = inspector.liveIdentity(pid: ident.pid),
               live.matchesStableIdentity(ident) {
                return existing
            }
            if isPortOccupiedExternally(endpoint: instance.socksEndpoint) {
                throw PiplyError(
                    code: .portConflict,
                    message: "SOCKS port \(instance.socksEndpoint.displayString) is already in use."
                )
            }
            let record = try launchLocked(instance: instance, plugin: plugin, exePath: exePath)
            try instanceStore.setDesiredState(id: instanceId, state: .running)
            return record
        }
    }

    public func stop(
        instanceId: String,
        timeoutSec: Int? = nil,
        gracefulControlQuit: ((RuntimePidState) -> Bool)? = nil
    ) throws {
        try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
            guard var record = try readPidState(instanceId: instanceId),
                  let ident = record.identity,
                  let live = inspector.liveIdentity(pid: ident.pid),
                  live.matchesStableIdentity(ident) else {
                try? FileManager.default.removeItem(at: paths.pidStateURL(for: instanceId))
                try? instanceStore.setDesiredState(id: instanceId, state: .stopped)
                return
            }
            record.state = .stopping
            try writePidState(record)
            reaper.cancelWatch(instanceId: instanceId, generation: record.generation)

            let waitSec = max(1, timeoutSec ?? 3)
            if let quitHook = gracefulControlQuit, quitHook(record) {
                if waitForExit(identity: ident, timeoutSec: Double(waitSec)) {
                    cleanupStoppedRecord(record)
                    try? instanceStore.setDesiredState(id: instanceId, state: .stopped)
                    return
                }
            }

            try terminateVerified(identity: ident, timeoutSec: Double(waitSec))
            cleanupStoppedRecord(record)
            try? instanceStore.setDesiredState(id: instanceId, state: .stopped)
        }
    }

    public func shutdownAll(policy: QuitPolicy) {
        reaper.cancelAll()
        guard policy == .stop else { return }
        let instances = (try? instanceStore.list()) ?? []
        for inst in instances {
            try? stop(instanceId: inst.id, timeoutSec: 3)
        }
    }

    private func reconcileLocked(instanceId: String) throws {
        guard let record = try readPidState(instanceId: instanceId) else { return }
        if record.state == .starting {
            if Date().timeIntervalSince1970 - record.startedAtEpochSec > 5.0 {
                markAmbiguous(instanceId)
            }
            return
        }
        guard let ident = record.identity,
              let live = inspector.liveIdentity(pid: ident.pid),
              live.matchesStableIdentity(ident) else {
            cleanupStoppedRecord(record)
            return
        }
        reaper.watchAdoptedProcess(
            instanceId: instanceId,
            generation: record.generation,
            identity: ident
        ) { [weak self] id, gen, watchedIdent, _ in
            self?.clearPidRecordIfMatching(instanceId: id, generation: gen, identity: watchedIdent)
        }
    }

    private func launchLocked(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        exePath: String
    ) throws -> RuntimePidState {
        let generation = try nextGeneration(instanceId: instance.id)
        let prepared = try launchBuilder.prepare(
            instance: instance,
            plugin: plugin,
            exePath: exePath,
            generation: generation
        )
        try writePidState(prepared.startingRecord)
        return try spawnAndPublish(
            instance: instance,
            starting: prepared.startingRecord,
            request: prepared.spawnRequest
        )
    }

    private func spawnAndPublish(
        instance: InstanceDefinition,
        starting: RuntimePidState,
        request: GatedSpawnRequest
    ) throws -> RuntimePidState {
        let pending = try spawner.begin(request: request)
        guard let preIdentity = inspector.liveIdentity(pid: pending.pid) else {
            spawner.abort(pending: pending)
            throw PiplyError(code: .runtimeError, message: "Unable to read kernel identity for spawned child.")
        }

        var pendingRecord = starting
        pendingRecord.state = .pendingExec
        pendingRecord.pid = preIdentity.pid
        pendingRecord.pgid = preIdentity.pgid
        pendingRecord.sid = preIdentity.sid
        pendingRecord.uid = preIdentity.uid
        pendingRecord.startTimeEpochUs = preIdentity.startTimeEpochUs
        pendingRecord.executablePath = request.executablePath
        do {
            try writePidState(pendingRecord)
            try spawner.commit(pending: pending)
        } catch {
            spawner.abort(pending: pending)
            cleanupStoppedRecord(pendingRecord)
            throw error
        }

        let liveAfter = inspector.liveIdentity(pid: pending.pid) ?? preIdentity
        var running = pendingRecord
        running.state = .running
        running.executablePath = liveAfter.executablePath.isEmpty ? request.executablePath : liveAfter.executablePath
        running.startTimeEpochUs = liveAfter.startTimeEpochUs
        try writePidState(running)

        do {
            try verifyPostStartBindPolicy(instance: instance, identity: liveAfter)
        } catch {
            try? terminateVerified(identity: liveAfter, timeoutSec: 2.0)
            cleanupStoppedRecord(running)
            throw error
        }

        if ownerTag == "app" {
            reaper.watchDirectChild(
                instanceId: instance.id,
                generation: starting.generation,
                identity: liveAfter
            ) { [weak self] id, gen, watchedIdent, _ in
                self?.clearPidRecordIfMatching(instanceId: id, generation: gen, identity: watchedIdent)
            }
        }
        return running
    }

    private func verifyPostStartBindPolicy(instance: InstanceDefinition, identity: ProcessIdentity) throws {
        var privatePorts: Set<Int> = []
        if let metrics = instance.metricsEndpoint {
            privatePorts.insert(metrics.port)
        }
        if case let .loopbackTCP(ctrl) = instance.controlEndpoint {
            privatePorts.insert(ctrl.port)
        }
        let deadline = Date().addingTimeInterval(0.35)
        var sockets = inspector.listeningSockets(pid: identity.pid)
        while sockets.isEmpty && Date() < deadline {
            if inspector.liveIdentity(pid: identity.pid) == nil { break }
            Thread.sleep(forTimeInterval: 0.02)
            sockets = inspector.listeningSockets(pid: identity.pid)
        }
        try BindAuditor.audit(
            sockets: sockets,
            policy: instance.bindPolicy,
            socksPort: instance.socksEndpoint.port,
            privatePorts: privatePorts
        )
    }
}

private extension InstanceSupervisor {
    func terminateVerified(identity: ProcessIdentity, timeoutSec: Double) throws {
        guard let live = inspector.liveIdentity(pid: identity.pid),
              live.matchesStableIdentity(identity) else {
            return
        }
        _ = kill(identity.pid, SIGTERM)
        if waitForExit(identity: identity, timeoutSec: timeoutSec) {
            return
        }
        guard let stillLive = inspector.liveIdentity(pid: identity.pid),
              stillLive.matchesStableIdentity(identity) else {
            return
        }
        _ = kill(identity.pid, SIGKILL)
        if !waitForExit(identity: identity, timeoutSec: 2.0) {
            throw PiplyError(
                code: .gracefulTimeout,
                message: "Process \(identity.pid) survived termination timeout."
            )
        }
    }

    func waitForExit(identity: ProcessIdentity, timeoutSec: Double) -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            var status: Int32 = 0
            _ = waitpid(identity.pid, &status, WNOHANG)
            guard let live = inspector.liveIdentity(pid: identity.pid),
                  live.matchesStableIdentity(identity) else {
                return true
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    func isPortOccupiedExternally(endpoint: HostPort) -> Bool {
        let deadline = Date().addingTimeInterval(0.15)
        if let fd = try? SocketIO.connectTCP(endpoint: endpoint, deadline: deadline) {
            close(fd)
            return true
        }
        return false
    }

    func latestLogSignal(instance: InstanceDefinition, record: RuntimePidState) -> LogSignalRule? {
        guard let plugin = try? registry.loadPlugin(id: instance.pluginId) else { return nil }
        let redactor = LogRedactor(
            patterns: plugin.manifest.runtime.logRedactPatterns ?? [],
            signals: plugin.manifest.health.logSignals ?? []
        )
        let tail = try? LogSinkManager.readTail(
            logURL: URL(fileURLWithPath: record.logPath),
            maxLines: 200,
            maxBytes: 65536,
            redactor: redactor,
            minOffset: record.logStartOffset
        )
        return tail?.latestSignal
    }

    func makeSnapshot(
        instance: InstanceDefinition,
        state: ObservedState,
        record: RuntimePidState? = nil,
        pid: Int32? = nil,
        signal: LogSignalRule? = nil
    ) -> InstanceRuntimeSnapshot {
        InstanceRuntimeSnapshot(
            instance: instance,
            observedState: state,
            pid: pid ?? record?.pid,
            generation: record?.generation,
            owner: record?.owner,
            logSignal: signal
        )
    }

    func clearPidRecordIfMatching(instanceId: String, generation: Int, identity: ProcessIdentity) {
        try? FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
            guard let current = try? readPidState(instanceId: instanceId),
                  current.generation == generation,
                  current.identity?.matchesStableIdentity(identity) == true else {
                return
            }
            cleanupStoppedRecord(current)
        }
    }

    func cleanupStoppedRecord(_ record: RuntimePidState) {
        try? FileManager.default.removeItem(at: paths.pidStateURL(for: record.instanceId))
        if let rendered = record.renderedConfigPath {
            try? FileManager.default.removeItem(atPath: rendered)
        }
    }

    func nextGeneration(instanceId: String) throws -> Int {
        let url = paths.generationURL(for: instanceId)
        let prev = (try? String(contentsOf: url, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        let next = prev + 1
        try AtomicFileWriter.writePrivate(Data("\(next)\n".utf8), to: url)
        return next
    }

    func writePidState(_ state: RuntimePidState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        try AtomicFileWriter.writePrivate(data, to: paths.pidStateURL(for: state.instanceId))
    }

    func markAmbiguous(_ instanceId: String) {
        stateLock.lock()
        ambiguousIds.insert(instanceId)
        stateLock.unlock()
    }

    func isAmbiguous(_ instanceId: String) -> Bool {
        stateLock.lock()
        let result = ambiguousIds.contains(instanceId)
        stateLock.unlock()
        return result
    }
}
