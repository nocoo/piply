import Foundation

extension InstanceSupervisor {
    public func healthState(for instanceId: String) -> InstanceHealthState? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return healthStates[instanceId]
    }

    public func recordHealthState(_ state: InstanceHealthState, for instanceId: String) {
        stateLock.lock()
        healthStates[instanceId] = state
        stateLock.unlock()
        notifyObserver()
    }

    @discardableResult
    public func recordProbeReport(_ report: SOCKS5ProbeReport, for instanceId: String) -> InstanceHealthState {
        let now = clock()
        stateLock.lock()
        var current = healthStates[instanceId] ?? InstanceHealthState()
        current.lastCheckAtEpochSec = now
        if report.isHealthy {
            current.status = .healthy
            current.latencyMs = report.primaryLatencyMs
            current.consecutiveFailures = 0
            current.lastSuccessAtEpochSec = now
            current.lastError = nil
            current.nextHealAllowedAtEpochSec = nil
        } else {
            current.status = .degraded
            current.latencyMs = nil
            current.consecutiveFailures += 1
            if let summary = report.failureSummary {
                current.lastError = summary
            } else {
                current.lastError = "probe failed"
            }
        }
        healthStates[instanceId] = current
        stateLock.unlock()
        notifyObserver()
        return current
    }

    public func incrementRestartCount(for instanceId: String) {
        stateLock.lock()
        restartCounts[instanceId, default: 0] += 1
        stateLock.unlock()
    }

    public func clearHealthState(for instanceId: String) {
        stateLock.lock()
        healthStates.removeValue(forKey: instanceId)
        stateLock.unlock()
    }

    func makeSnapshot(
        instance: InstanceDefinition,
        state: ObservedState,
        record: RuntimePidState? = nil,
        pid: Int32? = nil,
        signal: LogSignalRule? = nil
    ) -> InstanceRuntimeSnapshot {
        stateLock.lock()
        let recordedHealth = healthStates[instance.id]
        let restarts = restartCounts[instance.id] ?? 0
        stateLock.unlock()

        let startedAt = (state == .running) ? record?.startedAtEpochSec : nil
        let uptimeSec: Int? = startedAt.map { max(0, Int((clock() - $0).rounded(.down))) }

        var diskSHA: String?
        var outdated = false
        if state == .running, let runningSHA = record?.executableSHA256 {
            // Compare against the configured path on disk so symlink swaps and scripts detect drift accurately.
            if let exePath = record?.expectedExecutablePath,
               let currentDiskSHA = UpgradeAcceptanceStore.fileSHA256Hex(atPath: exePath) {
                diskSHA = currentDiskSHA
                outdated = currentDiskSHA != runningSHA
            }
        }

        let resolvedHealth = resolveHealthStatus(
            observedState: state,
            instance: instance,
            recorded: recordedHealth
        )
        return InstanceRuntimeSnapshot(
            instance: instance,
            observedState: state,
            recordState: record?.state,
            pid: pid,
            generation: record?.generation,
            launchId: record?.launchId,
            manifestSHA256: record?.manifestSHA256,
            executableSHA256: record?.executableSHA256,
            owner: record?.owner,
            logSignal: signal,
            startedAtEpochSec: startedAt,
            uptimeSec: uptimeSec,
            restartCount: restarts,
            health: resolvedHealth,
            latencyMs: state == .running ? recordedHealth?.latencyMs : nil,
            consecutiveFailures: state == .running ? (recordedHealth?.consecutiveFailures ?? 0) : 0,
            lastError: recordedHealth?.lastError,
            binaryOutdated: outdated,
            diskExecutableSHA256: diskSHA
        )
    }

    private func resolveHealthStatus(
        observedState: ObservedState,
        instance: InstanceDefinition,
        recorded: InstanceHealthState?
    ) -> InstanceHealthStatus {
        switch observedState {
        case .running:
            if let recorded, recorded.status != .unknown { return recorded.status }
            return instance.healthCheck?.enabled == true ? .unknown : .healthy
        case .backoff, .portConflict, .ambiguous:
            return .dead
        case .stopped:
            return instance.desiredState == .running ? .dead : .unknown
        case .starting, .stopping:
            return .unknown
        }
    }
}
