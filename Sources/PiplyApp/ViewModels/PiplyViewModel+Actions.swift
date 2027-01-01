import AppKit
import Foundation
import PiplyCore

struct TelemetrySample: Equatable, Sendable {
    let timestamp: Double
    let rttMs: Double
    let lossPct: Double
    let bandwidthMbps: Double
    let upBytesPerSec: Double
    let downBytesPerSec: Double
    let deltaBytes: Int
}

struct InstanceTelemetryState: Equatable {
    static let activeRateThresholdBps: Double = 4_096
    static let recentWindowSeconds: Double = 10.0
    static let recentWindowBytesThreshold: Int = 16_384
    static let recentWindowMinAvgBps: Double = 1_024

    var metrics: CapabilityInvocationResult?
    var status: CapabilityInvocationResult?
    var sampledAt: Double = 0
    var upBytesPerSec: Double = 0
    var downBytesPerSec: Double = 0
    var hasDeltaObservation = false
    var history: [TelemetrySample] = []

    var rttMs: Double? { metrics?.projected["rttMs"].flatMap { $0.double(at: []) } }
    var minRttMs: Double? { metrics?.projected["minRttMs"].flatMap { $0.double(at: []) } }
    var lossPct: Double? { metrics?.projected["lossPct"].flatMap { $0.double(at: []) } }
    var bandwidthMbps: Double? { metrics?.projected["bandwidthMbps"].flatMap { $0.double(at: []) } }
    var bytesUp: Int? { metrics?.projected["bytesUp"].flatMap { $0.int(at: []) } }
    var bytesDown: Int? { metrics?.projected["bytesDown"].flatMap { $0.int(at: []) } }
    var maxWire: Int? { metrics?.projected["maxWire"].flatMap { $0.int(at: []) } }
    var delivered: Int? { metrics?.projected["delivered"].flatMap { $0.int(at: []) } }
    var recovered: Int? { metrics?.projected["recovered"].flatMap { $0.int(at: []) } }
    var secured: Bool? { metrics?.projected["secured"].flatMap { $0.bool(at: []) } }
    var activeExit: String? { status?.projected["activeExit"].flatMap { $0.string(at: []) } }
    var exits: [String] { status?.projected["exits"].flatMap { $0.stringArray(at: []) } ?? [] }

    var jitterMs: Double? {
        guard let rtt = rttMs, let minRtt = minRttMs, minRtt > 0 else { return nil }
        return max(0, rtt - minRtt)
    }

    var peakDownBytesPerSec: Double {
        history.map(\.downBytesPerSec).max() ?? downBytesPerSec
    }

    var recentWindowSamples: [TelemetrySample] {
        guard sampledAt > 0 else { return [] }
        let cutoff = sampledAt - Self.recentWindowSeconds
        return history.filter { $0.timestamp >= cutoff }
    }

    var recentBytesTransferred: Int {
        recentWindowSamples.reduce(0) { $0 + $1.deltaBytes }
    }

    var recentAverageDownBytesPerSec: Double {
        let recent = recentWindowSamples
        guard !recent.isEmpty else { return downBytesPerSec }
        return recent.reduce(0.0) { $0 + $1.downBytesPerSec } / Double(recent.count)
    }

    var recentAverageUpBytesPerSec: Double {
        let recent = recentWindowSamples
        guard !recent.isEmpty else { return upBytesPerSec }
        return recent.reduce(0.0) { $0 + $1.upBytesPerSec } / Double(recent.count)
    }

    /// True only when recent local observations show meaningful traffic above keepalive noise.
    var hasActiveTraffic: Bool {
        guard hasDeltaObservation else { return false }
        let instantTotal = downBytesPerSec + upBytesPerSec
        if instantTotal >= Self.activeRateThresholdBps { return true }
        let recentAvg = recentAverageDownBytesPerSec + recentAverageUpBytesPerSec
        return recentBytesTransferred >= Self.recentWindowBytesThreshold
            && recentAvg >= Self.recentWindowMinAvgBps
    }

    var effectiveDownBytesPerSec: Double {
        downBytesPerSec >= Self.recentWindowMinAvgBps ? downBytesPerSec : recentAverageDownBytesPerSec
    }

    var effectiveUpBytesPerSec: Double {
        upBytesPerSec >= Self.recentWindowMinAvgBps ? upBytesPerSec : recentAverageUpBytesPerSec
    }

    mutating func mergeHistory(from previous: InstanceTelemetryState?, now: Double) {
        sampledAt = now
        var samples = previous?.history ?? []
        var intervalBytes = 0
        if let prev = previous,
           prev.sampledAt > 0,
           now > prev.sampledAt,
           let curUp = bytesUp, let prevUp = prev.bytesUp,
           let curDown = bytesDown, let prevDown = prev.bytesDown {
            let dt = now - prev.sampledAt
            let dUp = curUp >= prevUp ? curUp - prevUp : 0
            let dDown = curDown >= prevDown ? curDown - prevDown : 0
            upBytesPerSec = Double(dUp) / dt
            downBytesPerSec = Double(dDown) / dt
            intervalBytes = dUp + dDown
            hasDeltaObservation = true
        } else {
            hasDeltaObservation = previous?.hasDeltaObservation ?? false
        }
        if let rtt = rttMs {
            samples.append(TelemetrySample(
                timestamp: now,
                rttMs: rtt,
                lossPct: lossPct ?? 0,
                bandwidthMbps: bandwidthMbps ?? 0,
                upBytesPerSec: upBytesPerSec,
                downBytesPerSec: downBytesPerSec,
                deltaBytes: intervalBytes
            ))
            if samples.count > 24 { samples.removeFirst(samples.count - 24) }
        }
        history = samples
    }
}

@MainActor
extension PiplyViewModel {
    func startInstance(_ id: String) {
        runAsyncInstanceAction(id: id, okMessage: "Started \(id)") { sup, _, _, _ in
            _ = try sup.start(instanceId: id)
        }
    }

    func stopInstance(_ id: String) {
        runAsyncInstanceAction(id: id, okMessage: "Stopped \(id)") { sup, store, reg, engine in
            guard let inst = try store.get(id: id) else { return }
            let plugin = try? reg.loadPlugin(id: inst.pluginId)
            let timeout = plugin?.manifest.runtime.gracefulShutdown?.timeoutSec ?? 3
            try sup.stop(instanceId: id, timeoutSec: timeout) { state in
                Self.performGracefulQuit(engine: engine, plugin: plugin, inst: inst, state: state)
            }
        }
    }

    func restartInstance(_ id: String) {
        runAsyncInstanceAction(id: id, okMessage: "Restarted \(id)") { sup, store, reg, engine in
            guard let inst = try store.get(id: id) else { return }
            let plugin = try? reg.loadPlugin(id: inst.pluginId)
            let timeout = plugin?.manifest.runtime.gracefulShutdown?.timeoutSec ?? 3
            _ = try sup.restart(instanceId: id, timeoutSec: timeout) { state in
                Self.performGracefulQuit(engine: engine, plugin: plugin, inst: inst, state: state)
            }
        }
    }

    func deleteInstance(_ id: String) {
        runAsyncInstanceAction(id: id, okMessage: "Removed \(id)") { sup, store, reg, engine in
            guard let inst = try store.get(id: id) else { return }
            let plugin = try? reg.loadPlugin(id: inst.pluginId)
            let timeout = plugin?.manifest.runtime.gracefulShutdown?.timeoutSec ?? 3
            _ = try sup.stopAndRemove(instanceId: id, timeoutSec: timeout) { state in
                Self.performGracefulQuit(engine: engine, plugin: plugin, inst: inst, state: state)
            }
        }
    }

    func startAll() {
        let targets = snapshots.filter { $0.observedState != .running }.map(\.instance.id)
        guard !targets.isEmpty else { return }
        runAsyncBatchAction(okMessage: "Started \(targets.count) instance(s)") { sup, _, _, _ in
            var errors: [String] = []
            for id in targets {
                do { _ = try sup.start(instanceId: id) } catch { errors.append("\(id): \(error)") }
            }
            if !errors.isEmpty {
                throw PiplyError(code: .runtimeError, message: errors.joined(separator: "; "))
            }
        }
    }

    func stopAll() {
        let targets = snapshots.filter { $0.observedState == .running }.map(\.instance.id)
        guard !targets.isEmpty else { return }
        runAsyncBatchAction(okMessage: "Stopped \(targets.count) instance(s)") { sup, store, reg, engine in
            var errors: [String] = []
            for id in targets {
                do {
                    guard let inst = try store.get(id: id) else { continue }
                    let plugin = try? reg.loadPlugin(id: inst.pluginId)
                    let timeout = plugin?.manifest.runtime.gracefulShutdown?.timeoutSec ?? 3
                    try sup.stop(instanceId: id, timeoutSec: timeout) { state in
                        Self.performGracefulQuit(engine: engine, plugin: plugin, inst: inst, state: state)
                    }
                } catch {
                    errors.append("\(id): \(error)")
                }
            }
            if !errors.isEmpty {
                throw PiplyError(code: .runtimeError, message: errors.joined(separator: "; "))
            }
        }
    }

    func saveInstance(
        _ definition: InstanceDefinition,
        isNew: Bool,
        expectedRevision: Int? = nil,
        completion: @escaping @MainActor (Result<Void, PiplyError>) -> Void
    ) {
        let store = instanceStore
        let reg = registry
        runOnWorkQueue { [weak self] in
            let result: Result<Void, PiplyError>
            do {
                let plugin = try reg.loadPlugin(id: definition.pluginId)
                let mode = definition.configSource.modeKey
                guard plugin.manifest.runtime.configModes.contains(mode) else {
                    throw PiplyError(
                        code: .invalidArgs,
                        message: "Plugin '\(definition.pluginId)' does not support mode '\(mode)'."
                    )
                }
                if isNew {
                    try store.create(definition)
                } else if let expectedRevision {
                    _ = try store.updateIfRevision(definition, expectedRevision: expectedRevision)
                } else {
                    throw PiplyError(code: .requestConflict, message: "Missing registry revision for instance edit.")
                }
                result = .success(())
            } catch let err as PiplyError {
                result = .failure(err)
            } catch {
                result = .failure(PiplyError(code: .runtimeError, message: error.localizedDescription))
            }
            Task { @MainActor in
                guard let self else {
                    completion(result)
                    return
                }
                switch result {
                case .success:
                    self.selectedInstanceId = definition.id
                    self.statusNotice = "Saved \(definition.id)"
                    self.errorNotice = nil
                    self.refreshStaticState()
                case let .failure(err):
                    self.errorNotice = "[\(err.code.rawValue)] \(err.message)"
                }
                completion(result)
            }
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

    func copyRemoteEndpoint(instanceId: String, remote: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(remote, forType: .string)
        copiedRemoteId = instanceId
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            if copiedRemoteId == instanceId { copiedRemoteId = nil }
        }
    }

    func probeInstance(_ id: String) {
        guard let snap = snapshots.first(where: { $0.instance.id == id }) else { return }
        let verifier = self.verifier
        let sup = self.supervisor
        let hc = snap.instance.healthCheck
        let useHC = hc?.enabled == true
        let opts = SOCKS5ProbeOptions(
            timeoutMs: useHC ? (hc?.timeoutMs ?? config.probeTimeoutMs) : config.probeTimeoutMs,
            connectTarget: useHC ? hc?.target : nil,
            httpPath: useHC ? hc?.httpPath : nil
        )
        let epoch = visibilityEpoch
        let gate = workerGate
        let queue = telemetryQueue
        guard !gate.isFrozen() else { return }
        detailTasks["probe-\(id)"]?.cancel()
        detailTasks["probe-\(id)"] = Task { [weak self] in
            gate.enterWork()
            let report: SOCKS5ProbeReport? = await withCheckedContinuation { cont in
                queue.async {
                    defer { gate.leaveWork() }
                    guard gate.isValid(epoch: epoch) else {
                        cont.resume(returning: nil)
                        return
                    }
                    let result = verifier.probe(
                        endpoint: snap.instance.socksEndpoint,
                        expectedPid: snap.pid,
                        options: opts
                    )
                    if snap.observedState == .running {
                        sup.recordProbeReport(result, for: id)
                    }
                    cont.resume(returning: result)
                }
            }
            guard !Task.isCancelled, let report else { return }
            await MainActor.run {
                guard let self, self.isUIVisible, self.visibilityEpoch == epoch else { return }
                self.probeReports[id] = report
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
        let logURL = paths.logFileURL(for: id)
        let maxLines = config.logBufferLines
        let maxBytes = config.logBufferMaxBytes
        let patterns = plugin.manifest.runtime.logRedactPatterns ?? []
        let signals = plugin.manifest.health.logSignals ?? []
        let epoch = visibilityEpoch
        runOnWorkQueue(epoch: epoch) { [weak self] in
            let redactor = LogRedactor(patterns: patterns, signals: signals)
            let tail = try? LogSinkManager.readTail(
                logURL: logURL,
                maxLines: maxLines,
                maxBytes: maxBytes,
                redactor: redactor
            )
            Task { @MainActor in
                guard let self, self.isUIVisible, self.visibilityEpoch == epoch, let tail else { return }
                self.logsByInstance[id] = tail
            }
        }
    }

    func runAsyncInstanceAction(
        id: String,
        okMessage: String,
        work: @escaping @Sendable (InstanceSupervisor, InstanceStore, PluginRegistry, CapabilityEngine) throws -> Void
    ) {
        guard !busyInstanceIds.contains(id) else { return }
        busyInstanceIds.insert(id)
        errorNotice = nil
        let sup = supervisor
        let store = instanceStore
        let reg = registry
        let engine = capabilityEngine
        runOnWorkQueue { [weak self] in
            let outcome: Result<Void, Error>
            do {
                try work(sup, store, reg, engine)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            Task { @MainActor in
                guard let self else { return }
                self.busyInstanceIds.remove(id)
                switch outcome {
                case .success:
                    self.statusNotice = okMessage
                    self.errorNotice = nil
                case let .failure(err):
                    self.errorNotice = "\(err)"
                }
                self.refreshStaticState()
            }
        }
    }

    func runAsyncBatchAction(
        okMessage: String,
        work: @escaping @Sendable (InstanceSupervisor, InstanceStore, PluginRegistry, CapabilityEngine) throws -> Void
    ) {
        errorNotice = nil
        let sup = supervisor
        let store = instanceStore
        let reg = registry
        let engine = capabilityEngine
        runOnWorkQueue { [weak self] in
            let outcome: Result<Void, Error>
            do {
                try work(sup, store, reg, engine)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            Task { @MainActor in
                guard let self else { return }
                switch outcome {
                case .success:
                    self.statusNotice = okMessage
                    self.errorNotice = nil
                case let .failure(err):
                    self.errorNotice = "\(err)"
                }
                self.refreshStaticState()
            }
        }
    }

    nonisolated static func liveVerifiedIdentity(
        sup: InstanceSupervisor,
        insp: any ProcessInspecting,
        id: String
    ) -> ProcessIdentity? {
        guard let rec = try? sup.readPidState(instanceId: id),
              let ident = rec.identity,
              let live = insp.liveIdentity(pid: ident.pid),
              live.matchesStableIdentity(ident) else {
            return nil
        }
        return ident
    }

    nonisolated static func performGracefulQuit(
        engine: CapabilityEngine,
        plugin: LoadedPlugin?,
        inst: InstanceDefinition,
        state: RuntimePidState
    ) -> Bool {
        guard let plugin,
              let opId = plugin.manifest.runtime.gracefulShutdown?.preferOperation,
              let ident = state.identity else {
            return false
        }
        let res = try? engine.invoke(
            plugin: plugin,
            instance: inst,
            operationId: opId,
            policy: .explicitMutation,
            expectedIdentity: ident,
            pinnedState: state,
            mutationContext: .gracefulQuitWhileStopping
        )
        return res?.outcome == .applied
    }
}
