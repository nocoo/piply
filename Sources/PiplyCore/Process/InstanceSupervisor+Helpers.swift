import Darwin
import Foundation

extension InstanceSupervisor {
    func checkExistingBeforeStart(instanceId: String) throws -> RuntimePidState? {
        guard let existing = try readPidState(instanceId: instanceId) else { return nil }
        if existing.state == .ambiguous {
            throw PiplyError(
                code: .ambiguousTarget,
                message: "Instance '\(instanceId)' is quarantined as ambiguous; inspect before starting."
            )
        }
        let now = clock()
        if existing.state == .starting || existing.state == .pendingExec,
           now - existing.startedAtEpochSec > 5.0 {
            var quarantined = existing
            quarantined.state = .ambiguous
            try writePidState(quarantined)
            throw PiplyError(
                code: .ambiguousTarget,
                message: "Instance '\(instanceId)' had a stale \(existing.state.rawValue) record and was quarantined."
            )
        }
        if let ident = existing.identity,
           let live = inspector.liveIdentity(pid: ident.pid),
           live.matchesStableIdentity(ident) {
            return existing
        }
        return nil
    }

    func reconcileLocked(instanceId: String) throws {
        guard let record = try readPidState(instanceId: instanceId) else { return }
        if record.state == .ambiguous { return }
        if record.state == .starting || record.state == .pendingExec {
            if clock() - record.startedAtEpochSec > 5.0 {
                var quarantined = record
                quarantined.state = .ambiguous
                try writePidState(quarantined)
            }
            return
        }
        guard let ident = record.identity,
              let live = inspector.liveIdentity(pid: ident.pid),
              live.matchesStableIdentity(ident) else {
            if let pid = record.pid, !isPidDefinitelyAbsent(pid), inspector.liveIdentity(pid: pid) == nil {
                var quarantined = record
                quarantined.state = .ambiguous
                try writePidState(quarantined)
                return
            }
            cleanupStoppedRecord(record)
            return
        }
        reaper.watchAdoptedProcess(
            instanceId: instanceId,
            generation: record.generation,
            identity: ident
        ) { [weak self] id, gen, watchedIdent, kind in
            self?.handleProcessExit(instanceId: id, generation: gen, identity: watchedIdent, exitKind: kind)
        }
    }

    func launchLocked(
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
        do {
            try writePidState(prepared.startingRecord)
            return try spawnAndPublish(
                instance: instance,
                plugin: plugin,
                starting: prepared.startingRecord,
                request: prepared.spawnRequest
            )
        } catch {
            cleanupPreExecOnError(instanceId: instance.id, generation: generation, starting: prepared.startingRecord)
            throw error
        }
    }

    func cleanupPreExecOnError(instanceId: String, generation: Int, starting: RuntimePidState) {
        if let existing = try? readPidState(instanceId: instanceId) {
            if existing.generation == generation && existing.state == .starting {
                cleanupStoppedRecord(existing)
            }
        } else if let rendered = starting.renderedConfigPath {
            try? FileManager.default.removeItem(atPath: rendered)
        }
    }

    func spawnAndPublish(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        starting: RuntimePidState,
        request: GatedSpawnRequest
    ) throws -> RuntimePidState {
        let pending = try spawner.begin(request: request)
        guard let preIdentity = inspector.liveIdentity(pid: pending.pid) else {
            spawner.abort(pending: pending)
            cleanupStoppedRecord(starting)
            throw PiplyError(code: .runtimeError, message: "Unable to read kernel identity for spawned child.")
        }
        var record = populateIdentity(starting, from: preIdentity, executable: request.executablePath)
        record.state = .pendingExec
        do {
            try writePidState(record)
            try spawner.commit(pending: pending)
        } catch {
            spawner.abort(pending: pending)
            cleanupStoppedRecord(record)
            throw error
        }
        recordDirectChild(pending.pid)

        let timeoutSec = readinessTimeoutOverrideSec ?? Double(max(1, plugin.manifest.health.readinessTimeoutSec ?? 12))
        let deadline = Date().addingTimeInterval(timeoutSec)
        do {
            let liveAfter = try verifyPostExecIdentity(
                pid: pending.pid,
                preIdentity: preIdentity,
                expectedExecutable: request.executablePath
            )
            record.executablePath = liveAfter.executablePath
            record.startTimeEpochUs = liveAfter.startTimeEpochUs
            try writePidState(record)
            try verifyPostStartReadiness(
                instance: instance,
                plugin: plugin,
                identity: liveAfter,
                deadline: deadline
            )
            record.state = .running
            try writePidState(record)
            watchIfAppOwner(instanceId: instance.id, generation: starting.generation, identity: liveAfter)
            return record
        } catch {
            // Roll back our unreaped direct child using (pid, uid, startTimeEpochUs) so an in-flight
            // execve executablePath transition cannot make rollback skip SIGTERM/SIGKILL.
            rollbackPostExec(identity: preIdentity, record: record, matchExecutable: false)
            throw error
        }
    }

    func rollbackPostExec(
        identity: ProcessIdentity,
        record: RuntimePidState,
        matchExecutable: Bool
    ) {
        if inspector.liveIdentity(pid: identity.pid) == nil, isPidDefinitelyAbsent(identity.pid) {
            removeDirectChild(identity.pid)
            cleanupStoppedRecord(record)
            return
        }
        do {
            try terminateVerified(identity: identity, timeoutSec: 2.0, matchExecutable: matchExecutable)
            cleanupStoppedRecord(record)
        } catch {
            var quarantined = record
            quarantined.state = .ambiguous
            try? writePidState(quarantined)
        }
    }

    func populateIdentity(
        _ base: RuntimePidState,
        from ident: ProcessIdentity,
        executable: String
    ) -> RuntimePidState {
        var copy = base
        copy.pid = ident.pid
        copy.pgid = ident.pgid
        copy.sid = ident.sid
        copy.uid = ident.uid
        copy.startTimeEpochUs = ident.startTimeEpochUs
        copy.executablePath = executable
        return copy
    }

    func watchIfAppOwner(instanceId: String, generation: Int, identity: ProcessIdentity) {
        guard ownerTag == "app" else { return }
        reaper.watchDirectChild(
            instanceId: instanceId,
            generation: generation,
            identity: identity
        ) { [weak self] id, gen, ident, kind in
            self?.handleProcessExit(instanceId: id, generation: gen, identity: ident, exitKind: kind)
        }
    }

    func handleProcessExit(
        instanceId: String,
        generation: Int,
        identity: ProcessIdentity,
        exitKind: ChildExitKind
    ) {
        removeDirectChild(identity.pid)
        var exitedRecord: RuntimePidState?
        try? FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
            guard let current = try? readPidState(instanceId: instanceId),
                  current.generation == generation,
                  current.identity?.matchesStableIdentity(identity) == true else { return }
            exitedRecord = current
            cleanupStoppedRecord(current)
        }
        if let exitedRecord, exitedRecord.state == .running {
            scheduleRetryIfEligible(instanceId: instanceId, record: exitedRecord, exitKind: exitKind)
        }
        notifyObserver()
    }

    func scheduleRetryIfEligible(
        instanceId: String,
        record: RuntimePidState,
        exitKind: ChildExitKind
    ) {
        guard enableAutoRetry, ownerTag == "app", !isShuttingDown() else { return }
        guard let instance = try? instanceStore.get(id: instanceId),
              instance.desiredState == .running,
              let plugin = try? registry.loadPlugin(id: instance.pluginId) else { return }

        let deterministic = isDeterministicExit(exitKind: exitKind, record: record, plugin: plugin)
        let now = clock()
        let uptime = max(0, now - record.startedAtEpochSec)

        stateLock.lock()
        var policy = retryPolicies[instanceId] ?? BackoffPolicy()
        policy.recordStableRun(uptimeSec: uptime)
        let delay = policy.nextDelay(now: now, isDeterministicFailure: deterministic)
        retryPolicies[instanceId] = policy
        guard let baseDelay = delay else {
            backoffInstances.remove(instanceId)
            stateLock.unlock()
            return
        }
        retryTimers[instanceId]?.cancel()
        backoffInstances.insert(instanceId)
        let jittered = max(0.05, baseDelay * Double.random(in: 0.85...1.15))
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isShuttingDown() else { return }
            self.clearBackoffFlag(instanceId: instanceId)
            _ = try? self.start(instanceId: instanceId)
            self.notifyObserver()
        }
        retryTimers[instanceId] = item
        stateLock.unlock()
        retryQueue.asyncAfter(deadline: .now() + jittered, execute: item)
    }

    func isDeterministicExit(
        exitKind: ChildExitKind,
        record: RuntimePidState,
        plugin: LoadedPlugin
    ) -> Bool {
        if case let .directExited(code) = exitKind,
           let blocked = plugin.manifest.runtime.nonRetryableExitCodes,
           blocked.contains(Int(code)) {
            return true
        }
        if let patterns = plugin.manifest.runtime.nonRetryableLogPatterns, !patterns.isEmpty {
            let redactor = cachedRedactor(for: plugin)
            if let tail = try? LogSinkManager.readTail(
                logURL: URL(fileURLWithPath: record.logPath),
                maxLines: 50,
                maxBytes: 16384,
                redactor: redactor,
                minOffset: record.logStartOffset
            ) {
                for line in tail.lines {
                    for pattern in patterns where line.range(of: pattern, options: .regularExpression) != nil {
                        return true
                    }
                }
            }
        }
        return false
    }

    func handleDetachLogPolicy(
        instance: InstanceDefinition,
        gracefulControlQuit: ((InstanceDefinition, RuntimePidState) -> Bool)?
    ) {
        guard let plugin = try? registry.loadPlugin(id: instance.pluginId) else { return }
        let sink = plugin.manifest.runtime.logSink
        guard sink.mode == .hostManagedFile else { return }
        let maxBytes = UInt64(max(1024, sink.maxRetainedBytes ?? Int(LogSinkManager.defaultMaxRotatedBytes)))
        try? LogSinkManager.enforceRetentionCeiling(logURL: paths.logFileURL(for: instance.id), maxBytes: maxBytes)
        if sink.detachedOutputPolicy == .boundedTruncate {
            try? stop(instanceId: instance.id, timeoutSec: 3) { state in
                gracefulControlQuit?(instance, state) ?? false
            }
        }
    }

    func terminateVerified(
        identity: ProcessIdentity,
        timeoutSec: Double,
        matchExecutable: Bool
    ) throws {
        guard let live = inspector.liveIdentity(pid: identity.pid),
              matches(live, identity, matchExecutable: matchExecutable) else { return }
        _ = kill(identity.pid, SIGTERM)
        if waitForExit(identity: identity, timeoutSec: timeoutSec, matchExecutable: matchExecutable) { return }
        guard let stillLive = inspector.liveIdentity(pid: identity.pid),
              matches(stillLive, identity, matchExecutable: matchExecutable) else { return }
        _ = kill(identity.pid, SIGKILL)
        if !waitForExit(identity: identity, timeoutSec: 2.0, matchExecutable: matchExecutable) {
            throw PiplyError(code: .gracefulTimeout, message: "Process \(identity.pid) survived termination timeout.")
        }
    }

    func waitForExit(
        identity: ProcessIdentity,
        timeoutSec: Double,
        matchExecutable: Bool
    ) -> Bool {
        let isDirect = isDirectChild(identity.pid)
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if isDirect {
                var status: Int32 = 0
                _ = waitpid(identity.pid, &status, WNOHANG)
            }
            guard let live = inspector.liveIdentity(pid: identity.pid),
                  matches(live, identity, matchExecutable: matchExecutable) else {
                removeDirectChild(identity.pid)
                return true
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    private func matches(_ live: ProcessIdentity, _ expected: ProcessIdentity, matchExecutable: Bool) -> Bool {
        matchExecutable ? live.matchesStableIdentity(expected) : live.matchesProcessInstance(expected)
    }

    func isPidDefinitelyAbsent(_ pid: Int32) -> Bool {
        guard pid > 0 else { return true }
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    func isPortOccupiedExternally(endpoint: HostPort) -> Bool {
        let deadline = Date().addingTimeInterval(0.15)
        if let fd = try? SocketIO.connectTCP(endpoint: endpoint, deadline: deadline) {
            close(fd)
            return true
        }
        return false
    }

    func latestLogSignal(
        instance: InstanceDefinition,
        record: RuntimePidState,
        plugin preloaded: LoadedPlugin?
    ) -> LogSignalRule? {
        guard let plugin = preloaded ?? (try? registry.loadPlugin(id: instance.pluginId)) else { return nil }
        guard let signals = plugin.manifest.health.logSignals, !signals.isEmpty else { return nil }
        let redactor = cachedRedactor(for: plugin)
        let tail = try? LogSinkManager.readTail(
            logURL: URL(fileURLWithPath: record.logPath),
            maxLines: 200,
            maxBytes: 65536,
            redactor: redactor,
            minOffset: record.logStartOffset
        )
        return tail?.latestSignal
    }

    func cachedRedactor(for plugin: LoadedPlugin) -> LogRedactor {
        let key = "\(plugin.manifest.id):\(plugin.manifestSHA256)"
        stateLock.lock()
        if let existing = redactorCache[key] {
            stateLock.unlock()
            return existing
        }
        stateLock.unlock()
        let built = LogRedactor(
            patterns: plugin.manifest.runtime.logRedactPatterns ?? [],
            signals: plugin.manifest.health.logSignals ?? []
        )
        stateLock.lock()
        redactorCache[key] = built
        stateLock.unlock()
        return built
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
            recordState: record?.state,
            pid: pid,
            generation: record?.generation,
            owner: record?.owner,
            logSignal: signal
        )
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

    func beginShutdown() {
        stateLock.lock()
        shuttingDown = true
        for item in retryTimers.values { item.cancel() }
        retryTimers.removeAll()
        backoffInstances.removeAll()
        stateLock.unlock()
        reaper.cancelAll()
    }

    func cancelRetry(instanceId: String) {
        stateLock.lock()
        retryTimers.removeValue(forKey: instanceId)?.cancel()
        backoffInstances.remove(instanceId)
        stateLock.unlock()
    }

    func clearBackoffFlag(instanceId: String) {
        stateLock.lock()
        retryTimers.removeValue(forKey: instanceId)
        backoffInstances.remove(instanceId)
        stateLock.unlock()
    }

    func isInBackoff(instanceId: String) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return backoffInstances.contains(instanceId)
    }

    func isShuttingDown() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return shuttingDown
    }

    func recordDirectChild(_ pid: Int32) {
        stateLock.lock(); directChildPids.insert(pid); stateLock.unlock()
    }

    func removeDirectChild(_ pid: Int32) {
        stateLock.lock(); directChildPids.remove(pid); stateLock.unlock()
    }

    func isDirectChild(_ pid: Int32) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return directChildPids.contains(pid)
    }

    func notifyObserver() {
        stateLock.lock(); let observer = runtimeObserver; stateLock.unlock(); observer?()
    }
}
