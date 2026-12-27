import Darwin
import Foundation

struct StartReservation {
    let instance: InstanceDefinition
    let plugin: LoadedPlugin
    let expectedRevision: Int
    let reusedRecord: RuntimePidState?
    let prepared: PreparedLaunch?
}

struct VerifiedPendingLaunch {
    let record: RuntimePidState
    let identity: ProcessIdentity
}

extension InstanceSupervisor {
    func reserveStart(instanceId: String, expectedRetryEpoch: UInt64?) throws -> StartReservation {
        try instanceStore.withRegistryTransaction { file, persist in
            guard let idx = file.instances.firstIndex(where: { $0.id == instanceId }) else {
                throw PiplyError(code: .notFound, message: "Instance '\(instanceId)' not found.")
            }
            let instance = file.instances[idx]
            try verifyRetryReservation(instance: instance, expectedRetryEpoch: expectedRetryEpoch)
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

            let rev = file.revision
            return try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
                if let reused = try checkReusableRunningRecord(instanceId: instanceId) {
                    if file.instances[idx].desiredState != .running {
                        file.instances[idx].desiredState = .running
                        file.revision += 1
                        try persist(file)
                    }
                    return StartReservation(
                        instance: instance,
                        plugin: plugin,
                        expectedRevision: file.revision,
                        reusedRecord: reused,
                        prepared: nil
                    )
                }
                return try reserveFreshLaunchLocked(
                    instance: instance,
                    plugin: plugin,
                    exePath: exePath,
                    revision: rev
                )
            }
        }
    }

    private func verifyRetryReservation(instance: InstanceDefinition, expectedRetryEpoch: UInt64?) throws {
        guard let expectedEpoch = expectedRetryEpoch else { return }
        guard !isShuttingDown(),
              currentRetryEpoch(instance.id) == expectedEpoch,
              instance.desiredState == .running else {
            throw PiplyError(code: .requestConflict, message: "Automatic retry superseded by explicit action.")
        }
    }

    private func reserveFreshLaunchLocked(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        exePath: String,
        revision: Int
    ) throws -> StartReservation {
        if isPortOccupiedExternally(endpoint: instance.socksEndpoint) {
            throw PiplyError(
                code: .portConflict,
                message: "SOCKS port \(instance.socksEndpoint.displayString) is already in use."
            )
        }
        let generation = try nextGeneration(instanceId: instance.id)
        let prepared = try launchBuilder.prepare(
            instance: instance,
            plugin: plugin,
            exePath: exePath,
            generation: generation
        )
        try writePidState(prepared.startingRecord)
        return StartReservation(
            instance: instance,
            plugin: plugin,
            expectedRevision: revision,
            reusedRecord: nil,
            prepared: prepared
        )
    }

    func checkReusableRunningRecord(instanceId: String) throws -> RuntimePidState? {
        guard let existing = try readPidState(instanceId: instanceId) else { return nil }
        if existing.state == .ambiguous {
            throw PiplyError(
                code: .ambiguousTarget,
                message: "Instance '\(instanceId)' is quarantined as ambiguous; inspect before starting."
            )
        }
        if existing.state == .starting || existing.state == .pendingExec {
            if clock() - existing.startedAtEpochSec > 5.0 {
                var quarantined = existing
                quarantined.state = .ambiguous
                try writePidState(quarantined)
                let msg = "Instance '\(instanceId)' had a stale \(existing.state.rawValue) record and was quarantined."
                throw PiplyError(code: .ambiguousTarget, message: msg)
            }
            throw PiplyError(code: .requestConflict, message: "Instance '\(instanceId)' launch is already in progress.")
        }
        if existing.state == .stopping {
            throw PiplyError(code: .requestConflict, message: "Instance '\(instanceId)' is currently stopping.")
        }
        guard let ident = existing.identity else { return nil }
        switch inspector.observeProcess(pid: ident.pid) {
        case let .alive(live) where live.matchesStableIdentity(ident):
            return existing
        case .unknown:
            var quarantined = existing
            quarantined.state = .ambiguous
            try writePidState(quarantined)
            let msg = "Unable to verify running pid \(ident.pid); quarantined."
            throw PiplyError(code: .ambiguousTarget, message: msg)
        case .gone, .alive:
            cleanupIfMatches(existing)
            return nil
        }
    }

    func executeSpawnAndReadiness(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        prepared: PreparedLaunch
    ) throws -> VerifiedPendingLaunch {
        let starting = prepared.startingRecord
        let pending: PendingGatedProcess
        do {
            pending = try spawner.begin(request: prepared.spawnRequest)
        } catch {
            cleanupIfMatches(starting)
            throw error
        }
        guard let preIdentity = inspector.liveIdentity(pid: pending.pid) else {
            spawner.abort(pending: pending)
            cleanupIfMatches(starting)
            throw PiplyError(code: .runtimeError, message: "Unable to read kernel identity for spawned child.")
        }
        var record = populateIdentity(starting, from: preIdentity, executable: prepared.spawnRequest.executablePath)
        record.state = .pendingExec
        do {
            try writePidState(record)
            try spawner.commit(pending: pending)
        } catch {
            spawner.abort(pending: pending)
            recordDirectChild(pending.pid)
            rollbackPostExec(identity: preIdentity, record: record, matchExecutable: false)
            throw error
        }
        recordDirectChild(pending.pid)

        let timeoutSec = resolveReadinessTimeout(for: plugin)
        let deadline = Date().addingTimeInterval(timeoutSec)
        do {
            let liveAfter = try verifyPostExecIdentity(
                pid: pending.pid,
                preIdentity: preIdentity,
                expectedExecutable: prepared.spawnRequest.executablePath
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
            return VerifiedPendingLaunch(record: record, identity: liveAfter)
        } catch {
            rollbackPostExec(identity: preIdentity, record: record, matchExecutable: false)
            throw error
        }
    }

    private func resolveReadinessTimeout(for plugin: LoadedPlugin) -> Double {
        if let override = readinessTimeoutOverrideSec { return override }
        if let configured = plugin.manifest.health.readinessTimeoutSec { return Double(max(1, configured)) }
        return 12
    }

    func commitStartedLaunch(
        reservation: StartReservation,
        record: RuntimePidState,
        liveIdentity: ProcessIdentity,
        expectedRetryEpoch: UInt64?
    ) throws -> RuntimePidState {
        let id = reservation.instance.id
        return try instanceStore.withRegistryTransaction { file, persist in
            try FileLock.withLock(at: paths.instanceLockURL(for: id)) {
                guard let currentRec = try readPidState(instanceId: id),
                      currentRec.operationId == record.operationId,
                      currentRec.generation == record.generation else {
                    throw PiplyError(code: .requestConflict, message: "Launch '\(id)' was superseded before commit.")
                }
                var retryValid = true
                if let expected = expectedRetryEpoch {
                    retryValid = currentRetryEpoch(id) == expected
                        && file.instances.first { $0.id == id }?.desiredState == .running
                }
                guard !isShuttingDown(),
                      retryValid,
                      file.revision == reservation.expectedRevision,
                      let idx = file.instances.firstIndex(where: { $0.id == id }) else {
                    rollbackPostExec(identity: liveIdentity, record: record, matchExecutable: false)
                    throw PiplyError(
                        code: .requestConflict,
                        message: "Instance '\(id)' changed or owner began shutdown during start."
                    )
                }
                var committed = record
                committed.state = .running
                try writePidState(committed)
                file.instances[idx].desiredState = .running
                file.revision += 1
                try persist(file)
                watchIfAppOwner(instanceId: id, generation: committed.generation, identity: liveIdentity)
                return committed
            }
        }
    }

    func stopLocked(
        instanceId: String,
        timeoutSec: Int?,
        gracefulControlQuit: ((RuntimePidState) -> Bool)?
    ) throws -> Int? {
        guard var record = try readPidState(instanceId: instanceId) else { return nil }
        guard let ident = record.identity else {
            if record.state == .ambiguous {
                throw PiplyError(
                    code: .ambiguousTarget,
                    message: "Instance '\(instanceId)' is quarantined as ambiguous without process identity."
                )
            }
            cleanupIfMatches(record)
            return record.generation
        }
        switch inspector.observeProcess(pid: ident.pid) {
        case .unknown:
            record.state = .ambiguous
            try writePidState(record)
            throw PiplyError(
                code: .ambiguousTarget,
                message: "Unable to verify identity of pid \(ident.pid); quarantined as ambiguous."
            )
        case .gone:
            cleanupIfMatches(record)
            return record.generation
        case let .alive(live) where !live.matchesStableIdentity(ident):
            cleanupIfMatches(record)
            return record.generation
        case .alive:
            break
        }
        let prevState = record.state
        record.state = .stopping
        try writePidState(record)
        reaper.cancelWatch(instanceId: instanceId, generation: record.generation)

        var rawWait = 3
        if let timeoutSec { rawWait = timeoutSec }
        let waitSec = max(1, rawWait)
        do {
            if let quitHook = gracefulControlQuit, quitHook(record),
               try waitForConfirmedExit(identity: ident, timeoutSec: Double(waitSec), matchExecutable: true) {
                cleanupIfMatches(record)
                return record.generation
            }
            try terminateVerified(identity: ident, timeoutSec: Double(waitSec), matchExecutable: true)
            cleanupIfMatches(record)
            return record.generation
        } catch let err as PiplyError {
            handleStopFailure(record: record, prevState: prevState, identity: ident, error: err)
            throw err
        }
    }

    func commitDesiredStopped(instanceId: String, expectedStoppedGeneration: Int?) throws {
        try instanceStore.withRegistryTransaction { file, persist in
            guard let idx = file.instances.firstIndex(where: { $0.id == instanceId }) else { return }
            try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
                if let liveRec = try readPidState(instanceId: instanceId) {
                    if let expected = expectedStoppedGeneration, liveRec.generation > expected {
                        throw PiplyError(
                            code: .requestConflict,
                            message: "Instance '\(instanceId)' started a newer generation concurrently."
                        )
                    }
                    if liveRec.state == .running || liveRec.state == .pendingExec || liveRec.state == .starting {
                        throw PiplyError(
                            code: .requestConflict,
                            message: "Instance '\(instanceId)' became active concurrently during stop."
                        )
                    }
                }
                file.instances[idx].desiredState = .stopped
                file.revision += 1
                try persist(file)
            }
        }
    }

    func reconcileLocked(instanceId: String) throws {
        guard let record = try readPidState(instanceId: instanceId) else { return }
        if record.state == .ambiguous { return }
        // Under owner.lock, any residual starting/pendingExec belongs to an interrupted previous owner (R2-P1-04).
        if record.state == .starting || record.state == .pendingExec {
            if let pid = record.pid, inspector.observeProcess(pid: pid) == .gone {
                cleanupIfMatches(record)
            } else {
                var quarantined = record
                quarantined.state = .ambiguous
                try writePidState(quarantined)
            }
            return
        }
        guard let ident = record.identity else {
            cleanupIfMatches(record)
            return
        }
        switch inspector.observeProcess(pid: ident.pid) {
        case let .alive(live) where live.matchesStableIdentity(ident):
            reaper.watchAdoptedProcess(
                instanceId: instanceId,
                generation: record.generation,
                identity: ident
            ) { [weak self] id, gen, watchedIdent, kind in
                self?.handleProcessExit(instanceId: id, generation: gen, identity: watchedIdent, exitKind: kind)
            }
        case .unknown:
            var quarantined = record
            quarantined.state = .ambiguous
            try writePidState(quarantined)
        case .gone, .alive:
            cleanupIfMatches(record)
        }
    }
}
