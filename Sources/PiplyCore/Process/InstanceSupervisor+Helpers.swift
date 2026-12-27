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
    let deadline: Date
}

extension InstanceSupervisor {
    func reserveStart(
        instanceId: String,
        expectedRetryEpoch: UInt64?,
        expectedRowUid: String?
    ) throws -> StartReservation {
        try instanceStore.withRegistryTransaction { file, persist in
            guard let idx = file.instances.firstIndex(where: { $0.id == instanceId }) else {
                throw PiplyError(code: .notFound, message: "Instance '\(instanceId)' not found.")
            }
            let instance = file.instances[idx]
            if let expectedRowUid, instance.rowUid != expectedRowUid {
                throw PiplyError(code: .requestConflict, message: "Instance '\(instanceId)' was replaced concurrently.")
            }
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
                        var nextRow = file.instances[idx]
                        nextRow.desiredState = .running
                        nextRow.stampRowIdentity(preserving: file.instances[idx])
                        file.instances[idx] = nextRow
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
        let generation = try nextGeneration(instanceId: instance.id)
        let prepared = try launchBuilder.prepare(
            instance: instance,
            plugin: plugin,
            exePath: exePath,
            generation: generation
        )
        do {
            try writePidState(prepared.startingRecord)
        } catch {
            if let rendered = prepared.startingRecord.renderedConfigPath {
                try? FileManager.default.removeItem(atPath: rendered)
            }
            throw error
        }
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
        reservation: StartReservation,
        prepared: PreparedLaunch,
        expectedRetryEpoch: UInt64?
    ) throws -> VerifiedPendingLaunch {
        let instance = reservation.instance
        let plugin = reservation.plugin
        let starting = prepared.startingRecord
        // Revalidate reservation under inst lock BEFORE spawning so a concurrent Stop cancels without exec (R3-P1-03).
        try validateActiveReservationBeforeSpawn(
            reservation: reservation,
            starting: starting,
            expectedRetryEpoch: expectedRetryEpoch
        )
        if isPortOccupiedExternally(endpoint: instance.socksEndpoint) {
            cleanupIfMatches(starting)
            throw PiplyError(
                code: .portConflict,
                message: "SOCKS port \(instance.socksEndpoint.displayString) is already in use."
            )
        }
        var (record, preIdentity) = try spawnGatedAndCommit(starting: starting, request: prepared.spawnRequest)
        let deadline = Date().addingTimeInterval(resolveReadinessTimeout(for: plugin))
        do {
            let liveAfter = try verifyPostExecIdentity(
                pid: preIdentity.pid,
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
            return VerifiedPendingLaunch(record: record, identity: liveAfter, deadline: deadline)
        } catch {
            rollbackPostExec(identity: preIdentity, record: record, matchExecutable: false)
            throw error
        }
    }

    private func spawnGatedAndCommit(
        starting: RuntimePidState,
        request: GatedSpawnRequest
    ) throws -> (RuntimePidState, ProcessIdentity) {
        let pending: PendingGatedProcess
        do {
            pending = try spawner.begin(request: request)
        } catch {
            cleanupIfMatches(starting)
            throw error
        }
        guard let preIdentity = inspector.liveIdentity(pid: pending.pid) else {
            spawner.abort(pending: pending)
            cleanupIfMatches(starting)
            throw PiplyError(code: .runtimeError, message: "Unable to read kernel identity for spawned child.")
        }
        var record = populateIdentity(starting, from: preIdentity, executable: request.executablePath)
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
        return (record, preIdentity)
    }

    private func validateActiveReservationBeforeSpawn(
        reservation: StartReservation,
        starting: RuntimePidState,
        expectedRetryEpoch: UInt64?
    ) throws {
        let id = reservation.instance.id
        guard !isShuttingDown(),
              let currentRec = try readPidState(instanceId: id),
              currentRec.state == .starting,
              currentRec.operationId == starting.operationId,
              currentRec.launchId == starting.launchId,
              currentRec.generation == starting.generation else {
            throw PiplyError(code: .requestConflict, message: "Start reservation for '\(id)' was cancelled.")
        }
        if let expected = expectedRetryEpoch, currentRetryEpoch(id) != expected {
            cleanupIfMatches(starting)
            throw PiplyError(code: .requestConflict, message: "Automatic retry for '\(id)' was superseded.")
        }
        guard let latest = try instanceStore.get(id: id),
              latest.matchesLaunchContract(reservation.instance) else {
            cleanupIfMatches(starting)
            throw PiplyError(code: .requestConflict, message: "Instance '\(id)' changed before spawn.")
        }
        if expectedRetryEpoch != nil && latest.desiredState != .running {
            cleanupIfMatches(starting)
            throw PiplyError(code: .requestConflict, message: "Automatic retry for '\(id)' cancelled by stop.")
        }
    }

    private func resolveReadinessTimeout(for plugin: LoadedPlugin) -> Double {
        if let override = readinessTimeoutOverrideSec { return override }
        if let configured = plugin.manifest.health.readinessTimeoutSec { return Double(max(1, configured)) }
        return 12
    }

    func commitStartedLaunch(
        reservation: StartReservation,
        livePending: VerifiedPendingLaunch,
        expectedRetryEpoch: UInt64?
    ) throws -> RuntimePidState {
        let id = reservation.instance.id
        let record = livePending.record
        let liveIdentity = livePending.identity
        return try instanceStore.withRegistryTransaction { file, persist in
            try FileLock.withLock(at: paths.instanceLockURL(for: id)) {
                guard let currentRec = try readPidState(instanceId: id),
                      currentRec.operationId == record.operationId,
                      currentRec.launchId == record.launchId,
                      currentRec.generation == record.generation else {
                    throw PiplyError(code: .requestConflict, message: "Launch '\(id)' was superseded before commit.")
                }
                guard !isShuttingDown(),
                      let idx = file.instances.firstIndex(where: { $0.id == id }),
                      file.instances[idx].matchesLaunchContract(reservation.instance) else {
                    throw PiplyError(
                        code: .requestConflict,
                        message: "Instance '\(id)' changed or owner began shutdown during start."
                    )
                }
                if let expected = expectedRetryEpoch,
                   currentRetryEpoch(id) != expected || file.instances[idx].desiredState != .running {
                    throw PiplyError(code: .requestConflict, message: "Automatic retry '\(id)' superseded at commit.")
                }
                // Re-verify deadline, live identity, and listener ownership right before publication (R3-P1-01).
                guard Date() < livePending.deadline else {
                    let msg = "Readiness deadline expired before commit for '\(id)'."
                    throw PiplyError(code: .runtimeError, message: msg)
                }
                try verifyLiveOwnershipAndBindPolicy(
                    instance: reservation.instance,
                    plugin: reservation.plugin,
                    identity: liveIdentity
                )
                return try persistCommittedRunningLocked(
                    file: &file,
                    index: idx,
                    record: record,
                    liveIdentity: liveIdentity,
                    persist: persist
                )
            }
        }
    }

    private func persistCommittedRunningLocked(
        file: inout InstanceRegistryFile,
        index idx: Int,
        record: RuntimePidState,
        liveIdentity: ProcessIdentity,
        persist: (InstanceRegistryFile) throws -> Void
    ) throws -> RuntimePidState {
        let previousRow = file.instances[idx]
        var runningRow = previousRow
        runningRow.desiredState = .running
        runningRow.stampRowIdentity(preserving: previousRow)
        file.instances[idx] = runningRow
        file.revision += 1
        try persist(file)
        var committed = record
        committed.state = .running
        do {
            try writePidState(committed)
        } catch {
            var revertedRow = file.instances[idx]
            revertedRow.desiredState = previousRow.desiredState
            revertedRow.stampRowIdentity(preserving: file.instances[idx])
            file.instances[idx] = revertedRow
            file.revision += 1
            try? persist(file)
            throw error
        }
        watchIfAppOwner(instanceId: record.instanceId, generation: committed.generation, identity: liveIdentity)
        return committed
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

    func commitDesiredStopped(
        instanceId: String,
        expectedStoppedGeneration: Int?,
        expectedRowUid: String? = nil,
        usingStore: InstanceStore? = nil
    ) throws {
        let store = usingStore ?? instanceStore
        try store.withRegistryTransaction { file, persist in
            guard let idx = file.instances.firstIndex(where: { $0.id == instanceId }) else { return }
            if let expectedRowUid, file.instances[idx].rowUid != expectedRowUid {
                throw PiplyError(
                    code: .requestConflict,
                    message: "Instance '\(instanceId)' was replaced concurrently during stop."
                )
            }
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
                var stoppedRow = file.instances[idx]
                stoppedRow.desiredState = .stopped
                stoppedRow.stampRowIdentity(preserving: file.instances[idx])
                file.instances[idx] = stoppedRow
                file.revision += 1
                try persist(file)
            }
        }
    }

    func reconcileLocked(instanceId: String) throws {
        guard let record = try readPidState(instanceId: instanceId) else { return }
        if record.state == .ambiguous {
            if let ident = record.identity {
                watchAdoptedIfAppOwner(instanceId: instanceId, generation: record.generation, identity: ident)
            }
            return
        }
        // Under owner.lock, any residual starting/pendingExec belongs to an interrupted previous owner (R2-P1-04).
        if record.state == .starting || record.state == .pendingExec {
            if let pid = record.pid, inspector.observeProcess(pid: pid) == .gone {
                cleanupIfMatches(record)
            } else {
                var quarantined = record
                quarantined.state = .ambiguous
                try writePidState(quarantined)
                if let ident = record.identity {
                    watchAdoptedIfAppOwner(instanceId: instanceId, generation: record.generation, identity: ident)
                }
            }
            return
        }
        guard let ident = record.identity else {
            cleanupIfMatches(record)
            return
        }
        switch inspector.observeProcess(pid: ident.pid) {
        case let .alive(live) where live.matchesStableIdentity(ident):
            watchAdoptedIfAppOwner(instanceId: instanceId, generation: record.generation, identity: ident)
        case .unknown:
            var quarantined = record
            quarantined.state = .ambiguous
            try writePidState(quarantined)
            watchAdoptedIfAppOwner(instanceId: instanceId, generation: record.generation, identity: ident)
        case .gone, .alive:
            cleanupIfMatches(record)
        }
    }

    func watchAdoptedIfAppOwner(instanceId: String, generation: Int, identity: ProcessIdentity) {
        reaper.watchAdoptedProcess(
            instanceId: instanceId,
            generation: generation,
            identity: identity
        ) { [weak self] id, gen, watchedIdent, kind in
            self?.handleProcessExit(instanceId: id, generation: gen, identity: watchedIdent, exitKind: kind)
        }
    }
}
