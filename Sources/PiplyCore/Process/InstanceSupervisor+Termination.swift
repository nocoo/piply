import Darwin
import Foundation

extension InstanceSupervisor {
    func handleStopFailure(
        record: RuntimePidState,
        prevState: PidRecordState,
        identity: ProcessIdentity,
        error: PiplyError,
        bypassLease: Bool = false
    ) {
        var updated = record
        if error.code == .ambiguousTarget {
            updated.state = .ambiguous
            try? writePidState(updated, bypassLease: bypassLease)
            restoreSupervisionWatcher(record: updated, identity: identity)
            return
        }
        updated.state = prevState
        try? writePidState(updated, bypassLease: bypassLease)
        if prevState == .running || inspector.observeProcess(pid: identity.pid) != .gone {
            restoreSupervisionWatcher(record: updated, identity: identity)
        }
    }

    func restoreSupervisionWatcher(record: RuntimePidState, identity: ProcessIdentity) {
        guard ownerTag == "app" else { return }
        if isDirectChild(identity.pid) {
            watchIfAppOwner(instanceId: record.instanceId, generation: record.generation, identity: identity)
        } else {
            watchAdoptedIfAppOwner(instanceId: record.instanceId, generation: record.generation, identity: identity)
        }
    }

    func rollbackPostExec(
        identity: ProcessIdentity,
        record: RuntimePidState,
        matchExecutable: Bool
    ) throws {
        if isDirectChild(identity.pid) {
            var status: Int32 = 0
            _ = waitpid(identity.pid, &status, WNOHANG)
        }
        switch inspector.observeProcess(pid: identity.pid) {
        case .gone:
            removeDirectChild(identity.pid)
            cleanupIfMatches(record)
            return
        case .unknown:
            quarantineIfMatches(record)
            restoreSupervisionWatcher(record: record, identity: identity)
            throw PiplyError(
                code: .ambiguousTarget,
                message: "Unable to verify pid \(identity.pid) during rollback; quarantined and supervised."
            )
        case .alive:
            break
        }
        do {
            try terminateVerified(identity: identity, timeoutSec: 2.0, matchExecutable: matchExecutable)
            cleanupIfMatches(record)
        } catch {
            quarantineIfMatches(record)
            restoreSupervisionWatcher(record: record, identity: identity)
            throw error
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
        let capturedEpoch = currentRetryEpoch(instanceId)
        var exitedRecord: RuntimePidState?
        try? FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
            guard let current = try? readPidState(instanceId: instanceId),
                  current.generation == generation,
                  let curIdent = current.identity else { return }
            let exactMatch = curIdent.matchesStableIdentity(identity)
            let transitionalMatch = (current.state == .ambiguous || current.state == .pendingExec)
                && curIdent.pid == identity.pid
                && curIdent.startTimeEpochUs == identity.startTimeEpochUs
                && curIdent.uid == identity.uid
            guard exactMatch || transitionalMatch else { return }
            if current.state == .ambiguous || !exactMatch {
                guard inspector.observeProcess(pid: identity.pid) == .gone else { return }
            }
            exitedRecord = current
            cleanupIfMatches(current)
        }
        if let exitedRecord, exitedRecord.state == .running {
            scheduleRetryIfEligible(
                instanceId: instanceId,
                record: exitedRecord,
                exitKind: exitKind,
                expectedEpoch: capturedEpoch
            )
        }
        notifyObserver()
    }

    func scheduleRetryIfEligible(
        instanceId: String,
        record: RuntimePidState,
        exitKind: ChildExitKind,
        expectedEpoch: UInt64
    ) {
        guard enableAutoRetry, ownerTag == "app", !isShuttingDown() else { return }
        guard let instance = try? instanceStore.get(id: instanceId),
              instance.desiredState == .running,
              let plugin = try? registry.loadPlugin(id: instance.pluginId) else { return }

        let deterministic = isDeterministicExit(exitKind: exitKind, record: record, plugin: plugin)
        let now = clock()
        let uptime = max(0, now - record.startedAtEpochSec)

        stateLock.lock()
        guard !shuttingDown, (retryEpochs[instanceId] ?? 0) == expectedEpoch else {
            stateLock.unlock()
            return
        }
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
            self?.runScheduledRetry(instanceId: instanceId, expectedEpoch: expectedEpoch)
        }
        retryTimers[instanceId] = item
        stateLock.unlock()
        retryQueue.asyncAfter(deadline: .now() + jittered, execute: item)
    }

    func runScheduledRetry(instanceId: String, expectedEpoch: UInt64) {
        guard !isShuttingDown(), currentRetryEpoch(instanceId) == expectedEpoch else { return }
        clearBackoffFlag(instanceId: instanceId)
        do {
            _ = try startInternal(instanceId: instanceId, expectedRetryEpoch: expectedEpoch)
        } catch let err as PiplyError {
            if isTransientRetryLaunchFailure(err) {
                rescheduleAfterTransientRetryFailure(instanceId: instanceId, expectedEpoch: expectedEpoch)
            }
            notifyObserver()
        } catch {
            rescheduleAfterTransientRetryFailure(instanceId: instanceId, expectedEpoch: expectedEpoch)
            notifyObserver()
        }
    }

    private func isTransientRetryLaunchFailure(_ error: PiplyError) -> Bool {
        switch error.code {
        case .runtimeError, .gracefulTimeout, .indeterminate:
            return true
        case .portConflict, .requestConflict, .ambiguousTarget, .notFound, .invalidArgs,
             .untrustedPlugin, .forbiddenBind, .permissionDenied, .identityUnverified,
             .unsupportedSchemaVersion, .corruptData, .socketPathTooLong, .capabilityUnsupported:
            return false
        }
    }

    private func rescheduleAfterTransientRetryFailure(instanceId: String, expectedEpoch: UInt64) {
        guard enableAutoRetry, ownerTag == "app", !isShuttingDown() else { return }
        guard let instance = try? instanceStore.get(id: instanceId),
              instance.desiredState == .running else { return }
        let now = clock()
        stateLock.lock()
        guard !shuttingDown, (retryEpochs[instanceId] ?? 0) == expectedEpoch else {
            stateLock.unlock()
            return
        }
        var policy = retryPolicies[instanceId] ?? BackoffPolicy()
        let delay = policy.nextDelay(now: now, isDeterministicFailure: false)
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
            self?.runScheduledRetry(instanceId: instanceId, expectedEpoch: expectedEpoch)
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

    func enforceDetachLogCeiling(instance: InstanceDefinition) {
        guard let plugin = try? registry.loadPlugin(id: instance.pluginId) else { return }
        let sink = plugin.manifest.runtime.logSink
        guard sink.mode == .hostManagedFile else { return }
        let maxBytes = UInt64(max(1024, sink.maxRetainedBytes ?? Int(LogSinkManager.defaultMaxRotatedBytes)))
        try? LogSinkManager.enforceRetentionCeiling(logURL: paths.logFileURL(for: instance.id), maxBytes: maxBytes)
    }

    func terminateVerified(
        identity: ProcessIdentity,
        timeoutSec: Double,
        matchExecutable: Bool,
        bypassLease: Bool = false
    ) throws {
        switch inspector.observeProcess(pid: identity.pid) {
        case .gone:
            removeDirectChild(identity.pid)
            return
        case .unknown:
            throw PiplyError(code: .ambiguousTarget, message: "Cannot verify pid \(identity.pid) before SIGTERM.")
        case let .alive(live) where !matches(live, identity, matchExecutable: matchExecutable):
            removeDirectChild(identity.pid)
            return
        case .alive:
            break
        }
        let activeLease = bypassLease ? nil : writeLease
        try OwnerWriteLease.run(activeLease) {
            _ = kill(identity.pid, SIGTERM)
        }
        if try waitForConfirmedExit(identity: identity, timeoutSec: timeoutSec, matchExecutable: matchExecutable) {
            return
        }
        switch inspector.observeProcess(pid: identity.pid) {
        case .gone:
            removeDirectChild(identity.pid)
            return
        case .unknown:
            throw PiplyError(code: .ambiguousTarget, message: "Cannot verify pid \(identity.pid) before SIGKILL.")
        case let .alive(stillLive) where !matches(stillLive, identity, matchExecutable: matchExecutable):
            removeDirectChild(identity.pid)
            return
        case .alive:
            break
        }
        try OwnerWriteLease.run(activeLease) {
            _ = kill(identity.pid, SIGKILL)
        }
        if !(try waitForConfirmedExit(identity: identity, timeoutSec: 2.0, matchExecutable: matchExecutable)) {
            throw PiplyError(code: .gracefulTimeout, message: "Process \(identity.pid) survived termination timeout.")
        }
    }

    func waitForConfirmedExit(
        identity: ProcessIdentity,
        timeoutSec: Double,
        matchExecutable: Bool
    ) throws -> Bool {
        let isDirect = isDirectChild(identity.pid)
        let deadline = Date().addingTimeInterval(timeoutSec)
        var sawUnknown = false
        while Date() < deadline {
            if isDirect {
                var status: Int32 = 0
                _ = waitpid(identity.pid, &status, WNOHANG)
            }
            switch inspector.observeProcess(pid: identity.pid) {
            case .gone:
                removeDirectChild(identity.pid)
                return true
            case let .alive(live) where !matches(live, identity, matchExecutable: matchExecutable):
                removeDirectChild(identity.pid)
                return true
            case .alive:
                sawUnknown = false
            case .unknown:
                sawUnknown = true
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if sawUnknown {
            throw PiplyError(code: .ambiguousTarget, message: "Unable to confirm exit of pid \(identity.pid).")
        }
        return false
    }

    private func matches(_ live: ProcessIdentity, _ expected: ProcessIdentity, matchExecutable: Bool) -> Bool {
        matchExecutable ? live.matchesStableIdentity(expected) : live.matchesProcessInstance(expected)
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
            launchId: record?.launchId,
            manifestSHA256: record?.manifestSHA256,
            executableSHA256: record?.executableSHA256,
            owner: record?.owner,
            logSignal: signal
        )
    }

    func cleanupIfMatches(_ record: RuntimePidState, bypassLease: Bool = false) {
        let activeLease = bypassLease ? nil : writeLease
        try? OwnerWriteLease.run(activeLease) {
            if let current = try? readPidState(instanceId: record.instanceId),
               current.operationId == record.operationId,
               current.generation == record.generation {
                try? FileManager.default.removeItem(at: paths.pidStateURL(for: record.instanceId))
            }
            if let rendered = record.renderedConfigPath {
                try? FileManager.default.removeItem(atPath: rendered)
            }
        }
    }

    func quarantineIfMatches(_ record: RuntimePidState, bypassLease: Bool = false) {
        if let current = try? readPidState(instanceId: record.instanceId),
           current.operationId == record.operationId,
           current.generation == record.generation {
            var quarantined = current
            quarantined.state = .ambiguous
            try? writePidState(quarantined, bypassLease: bypassLease)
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

    func writePidState(_ state: RuntimePidState, bypassLease: Bool = false) throws {
        let activeLease = bypassLease ? nil : writeLease
        try OwnerWriteLease.run(activeLease) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(state)
            try AtomicFileWriter.writePrivate(data, to: paths.pidStateURL(for: state.instanceId))
        }
    }

    public func beginShutdown() {
        stateLock.lock()
        shuttingDown = true
        for id in Set(retryTimers.keys).union(retryEpochs.keys) {
            retryEpochs[id, default: 0] &+= 1
        }
        for item in retryTimers.values { item.cancel() }
        retryTimers.removeAll()
        backoffInstances.removeAll()
        stateLock.unlock()
        reaper.cancelAll()
    }

    func invalidateRetry(instanceId: String) {
        stateLock.lock()
        retryEpochs[instanceId, default: 0] &+= 1
        retryTimers.removeValue(forKey: instanceId)?.cancel()
        backoffInstances.remove(instanceId)
        stateLock.unlock()
    }

    func currentRetryEpoch(_ instanceId: String) -> UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }; return retryEpochs[instanceId] ?? 0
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

    func recordDirectChild(_ pid: Int32) { stateLock.lock(); directChildPids.insert(pid); stateLock.unlock() }
    func removeDirectChild(_ pid: Int32) { stateLock.lock(); directChildPids.remove(pid); stateLock.unlock() }
    func isDirectChild(_ pid: Int32) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return directChildPids.contains(pid)
    }
    func notifyObserver() { stateLock.lock(); let observer = runtimeObserver; stateLock.unlock(); observer?() }
}
