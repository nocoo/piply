import Foundation

public struct HealthHealBackoff: Sendable, Equatable {
    public static let defaultStepsSec: [Double] = [15, 60, 300, 900]
    public let stepsSec: [Double]

    public init(stepsSec: [Double] = HealthHealBackoff.defaultStepsSec) {
        self.stepsSec = stepsSec.isEmpty ? Self.defaultStepsSec : stepsSec
    }

    public func delay(forAttemptIndex index: Int) -> Double {
        let clamped = max(0, min(index, stepsSec.count - 1))
        return stepsSec[clamped]
    }
}

public final class HealthMonitor: @unchecked Sendable {
    public typealias ProbeRunner = @Sendable (
        InstanceDefinition,
        Int32?,
        SOCKS5ProbeOptions
    ) -> SOCKS5ProbeReport
    public typealias RestartRunner = @Sendable (InstanceDefinition) throws -> Void

    private let supervisor: InstanceSupervisor
    private let instanceStore: InstanceStore
    private let probeRunner: ProbeRunner
    private let restartRunner: RestartRunner
    private let backoff: HealthHealBackoff
    private let clock: @Sendable () -> Double
    private let tickIntervalSec: Double
    private let wakeRetryPauseSec: Double
    private let queue = DispatchQueue(label: "ai.hexly.piply.health", qos: .utility, attributes: .concurrent)
    private let controlQueue = DispatchQueue(label: "ai.hexly.piply.health.control", qos: .utility)

    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var debouncedSweep: DispatchWorkItem?
    private var running = false
    private var networkOnline = true
    private var inFlightIds: Set<String> = []
    private var healAttemptStep: [String: Int] = [:]

    public init(
        supervisor: InstanceSupervisor,
        instanceStore: InstanceStore,
        probeRunner: ProbeRunner? = nil,
        restartRunner: RestartRunner? = nil,
        backoff: HealthHealBackoff = HealthHealBackoff(),
        clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
        tickIntervalSec: Double = 5.0,
        wakeRetryPauseSec: Double = 1.5
    ) {
        self.supervisor = supervisor
        self.instanceStore = instanceStore
        self.probeRunner = probeRunner ?? { inst, pid, opts in
            SOCKS5Verifier(ownershipChecker: supervisor.inspector).probe(
                endpoint: inst.socksEndpoint,
                expectedPid: pid,
                options: opts
            )
        }
        self.restartRunner = restartRunner ?? { inst in
            _ = try supervisor.restart(instanceId: inst.id, timeoutSec: 3, gracefulControlQuit: nil)
        }
        self.backoff = backoff
        self.clock = clock
        self.tickIntervalSec = max(1.0, tickIntervalSec)
        self.wakeRetryPauseSec = max(0.0, wakeRetryPauseSec)
    }

    public func start() {
        lock.lock()
        guard !running else {
            lock.unlock()
            return
        }
        running = true
        let source = DispatchSource.makeTimerSource(queue: controlQueue)
        source.schedule(deadline: .now() + tickIntervalSec, repeating: tickIntervalSec)
        source.setEventHandler { [weak self] in
            self?.sweepAsync(forceImmediate: false)
        }
        timer = source
        lock.unlock()
        source.resume()
    }

    public func stop() {
        lock.lock()
        running = false
        timer?.cancel()
        timer = nil
        debouncedSweep?.cancel()
        debouncedSweep = nil
        lock.unlock()
    }

    public func setNetworkOnline(_ online: Bool) {
        lock.lock()
        networkOnline = online
        if !online {
            debouncedSweep?.cancel()
            debouncedSweep = nil
        }
        lock.unlock()
    }

    public func isNetworkOnline() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return networkOnline
    }

    /// Debounced immediate sweep used after macOS network path changes or wake events.
    public func triggerImmediateSweep(delaySec: Double = 3.0) {
        lock.lock()
        guard running, networkOnline else {
            lock.unlock()
            return
        }
        debouncedSweep?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.sweepAsync(forceImmediate: true)
        }
        debouncedSweep = work
        lock.unlock()
        controlQueue.asyncAfter(deadline: .now() + max(0.0, delaySec), execute: work)
    }

    /// Synchronous sweep suitable for deterministic unit tests.
    public func sweepSync(forceImmediate: Bool = false) {
        guard isNetworkOnline() else { return }
        let instances = (try? instanceStore.list()) ?? []
        for inst in instances {
            guard let hc = inst.healthCheck, hc.enabled else { continue }
            evaluateInstance(inst, healthCheck: hc, forceImmediate: forceImmediate)
        }
    }

    /// Manual one-shot check for an instance; records health state without triggering self-heal restart.
    @discardableResult
    public func checkInstanceNow(
        _ inst: InstanceDefinition,
        overrideOptions: SOCKS5ProbeOptions? = nil
    ) -> SOCKS5ProbeReport {
        let snap = supervisor.snapshot(instance: inst)
        let opts: SOCKS5ProbeOptions
        if let overrideOptions {
            opts = overrideOptions
        } else if let hc = inst.healthCheck, hc.enabled {
            opts = SOCKS5ProbeOptions(timeoutMs: hc.timeoutMs, connectTarget: hc.target, httpPath: hc.httpPath)
        } else {
            opts = SOCKS5ProbeOptions(timeoutMs: 5000)
        }
        let report = probeRunner(inst, snap.pid, opts)
        if snap.observedState == .running {
            let updated = supervisor.recordProbeReport(report, for: inst.id)
            if updated.status == .healthy {
                resetBackoffStep(for: inst.id)
            }
        }
        return report
    }
}

private extension HealthMonitor {
    func sweepAsync(forceImmediate: Bool) {
        guard isNetworkOnline() else { return }
        let instances = (try? instanceStore.list()) ?? []
        for inst in instances {
            guard let hc = inst.healthCheck, hc.enabled else { continue }
            queue.async { [weak self] in
                self?.evaluateInstance(inst, healthCheck: hc, forceImmediate: forceImmediate)
            }
        }
    }

    func evaluateInstance(_ inst: InstanceDefinition, healthCheck hc: HealthCheckConfig, forceImmediate: Bool) {
        guard isNetworkOnline() else { return }
        let snap = supervisor.snapshot(instance: inst)
        guard snap.observedState == .running, let gen = snap.generation else { return }

        let now = clock()
        let prev = supervisor.healthState(for: inst.id)
        if !forceImmediate, let lastCheck = prev?.lastCheckAtEpochSec, now - lastCheck < Double(hc.intervalSec) {
            return
        }
        guard acquireInFlight(inst.id) else { return }
        defer { releaseInFlight(inst.id) }

        let opts = SOCKS5ProbeOptions(timeoutMs: hc.timeoutMs, connectTarget: hc.target, httpPath: hc.httpPath)
        var report = probeRunner(inst, snap.pid, opts)
        var wakeConfirmedFailure = false
        if forceImmediate && !report.isHealthy && isNetworkOnline() {
            if wakeRetryPauseSec > 0 {
                Thread.sleep(forTimeInterval: wakeRetryPauseSec)
            }
            let recheckSnap = supervisor.snapshot(instance: inst)
            guard recheckSnap.observedState == .running, recheckSnap.generation == gen else { return }
            report = probeRunner(inst, recheckSnap.pid, opts)
            wakeConfirmedFailure = !report.isHealthy
        }

        let afterSnap = supervisor.snapshot(instance: inst)
        guard afterSnap.observedState == .running, afterSnap.generation == gen else { return }
        let checkTime = clock()
        if report.isHealthy {
            handleHealthyResult(inst: inst, report: report, prev: prev, now: checkTime)
        } else {
            let ctx = FailedCheckContext(
                inst: inst,
                healthCheck: hc,
                report: report,
                prev: prev,
                now: checkTime,
                wakeConfirmedFailure: wakeConfirmedFailure
            )
            handleFailedResult(ctx)
        }
    }

    struct FailedCheckContext {
        let inst: InstanceDefinition
        let healthCheck: HealthCheckConfig
        let report: SOCKS5ProbeReport
        let prev: InstanceHealthState?
        let now: Double
        let wakeConfirmedFailure: Bool
    }

    func handleHealthyResult(
        inst: InstanceDefinition,
        report: SOCKS5ProbeReport,
        prev: InstanceHealthState?,
        now: Double
    ) {
        resetBackoffStep(for: inst.id)
        let state = InstanceHealthState(
            status: .healthy,
            latencyMs: report.primaryLatencyMs,
            consecutiveFailures: 0,
            lastCheckAtEpochSec: now,
            lastSuccessAtEpochSec: now,
            lastError: nil,
            healRestartCount: prev?.healRestartCount ?? 0,
            nextHealAllowedAtEpochSec: nil
        )
        supervisor.recordHealthState(state, for: inst.id)
    }

    func handleFailedResult(_ ctx: FailedCheckContext) {
        let inst = ctx.inst
        let hc = ctx.healthCheck
        let now = ctx.now
        let failures = (ctx.prev?.consecutiveFailures ?? 0) + 1
        var state = InstanceHealthState(
            status: .degraded,
            latencyMs: nil,
            consecutiveFailures: failures,
            lastCheckAtEpochSec: now,
            lastSuccessAtEpochSec: ctx.prev?.lastSuccessAtEpochSec,
            lastError: ctx.report.failureSummary ?? "health check failed",
            healRestartCount: ctx.prev?.healRestartCount ?? 0,
            nextHealAllowedAtEpochSec: ctx.prev?.nextHealAllowedAtEpochSec
        )
        let shouldHeal = failures >= hc.failureThreshold || ctx.wakeConfirmedFailure
        let allowedAt = state.nextHealAllowedAtEpochSec ?? 0
        guard shouldHeal && isNetworkOnline() && now >= allowedAt else {
            supervisor.recordHealthState(state, for: inst.id)
            return
        }
        let step = nextBackoffStep(for: inst.id)
        let delaySec = backoff.delay(forAttemptIndex: step)
        state.nextHealAllowedAtEpochSec = now + delaySec
        state.healRestartCount += 1
        supervisor.recordHealthState(state, for: inst.id)

        do {
            try restartRunner(inst)
            var postHeal = state
            postHeal.consecutiveFailures = 0
            postHeal.status = .unknown
            supervisor.recordHealthState(postHeal, for: inst.id)
        } catch {
            var failedHeal = state
            failedHeal.lastError = "self-heal restart failed: \(error)"
            supervisor.recordHealthState(failedHeal, for: inst.id)
        }
    }

    func acquireInFlight(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return inFlightIds.insert(id).inserted
    }

    func releaseInFlight(_ id: String) {
        lock.lock()
        inFlightIds.remove(id)
        lock.unlock()
    }

    func nextBackoffStep(for id: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let current = healAttemptStep[id] ?? 0
        healAttemptStep[id] = current + 1
        return current
    }

    func resetBackoffStep(for id: String) {
        lock.lock()
        healAttemptStep.removeValue(forKey: id)
        lock.unlock()
    }
}
