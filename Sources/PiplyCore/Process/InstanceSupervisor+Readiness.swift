import Darwin
import Foundation

extension InstanceSupervisor {
    func verifyPostExecIdentity(
        pid: Int32,
        preIdentity: ProcessIdentity,
        expectedExecutable: String
    ) throws -> ProcessIdentity {
        let allowed = allowedExecutablePaths(for: expectedExecutable)
        // XNU closes FD_CLOEXEC pipes slightly before proc_pidpath reflects the new exec image;
        // briefly wait for the path to transition away from the pre-exec parent image.
        let settleDeadline = Date().addingTimeInterval(0.5)
        while true {
            switch inspector.observeProcess(pid: pid) {
            case .gone:
                throw PiplyError(code: .runtimeError, message: "Process \(pid) exited immediately after exec.")
            case .unknown:
                if Date() >= settleDeadline {
                    throw PiplyError(code: .runtimeError, message: "Unable to observe executable path after exec.")
                }
                Thread.sleep(forTimeInterval: 0.005)
                continue
            case let .alive(live):
                guard live.matchesProcessInstance(preIdentity) else {
                    throw PiplyError(
                        code: .runtimeError,
                        message: "Process \(pid) identity changed unexpectedly after exec."
                    )
                }
                let observedResolved = URL(fileURLWithPath: live.executablePath).resolvingSymlinksInPath().path
                let matched = allowed.contains(observedResolved) || allowed.contains(live.executablePath)
                if matched {
                    return live
                }
                let stillPreExecImage = live.executablePath == preIdentity.executablePath
                if !stillPreExecImage || Date() >= settleDeadline {
                    let msg = "Observed executable '\(live.executablePath)' does not match '\(expectedExecutable)'."
                    throw PiplyError(code: .runtimeError, message: msg)
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
    }

    func allowedExecutablePaths(for executablePath: String) -> Set<String> {
        var allowed: Set<String> = [
            executablePath,
            URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().path
        ]
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: executablePath)) else {
            return allowed
        }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 256),
              let text = String(data: header, encoding: .utf8),
              text.hasPrefix("#!") else {
            return allowed
        }
        let firstLine = text.components(separatedBy: .newlines).first ?? ""
        let parts = firstLine.dropFirst(2).trimmingCharacters(in: .whitespaces).split(separator: " ")
        guard let interp = parts.first else { return allowed }
        let interpStr = String(interp)
        allowed.insert(interpStr)
        allowed.insert(URL(fileURLWithPath: interpStr).resolvingSymlinksInPath().path)
        if interpStr == "/usr/bin/env", parts.count >= 2 {
            let tool = String(parts[1])
            for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] {
                let candidate = "\(dir)/\(tool)"
                allowed.insert(candidate)
                allowed.insert(URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path)
            }
        }
        return allowed
    }

    func verifyPostStartReadiness(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        identity: ProcessIdentity,
        deadline: Date
    ) throws {
        let probe = plugin.manifest.health.probe
        guard probe == "socks5Handshake" || probe == "processAlive" else {
            throw PiplyError(code: .invalidArgs, message: "Unsupported health.probe '\(probe)' in manifest.")
        }
        let privatePorts = collectPrivatePorts(for: instance)
        let requireSOCKS = probe == "socks5Handshake"
        var sawInspectionFailure = false
        var pollCount = 0
        while Date() < deadline {
            if isShuttingDown() {
                throw PiplyError(code: .requestConflict, message: "Owner is shutting down during readiness wait.")
            }
            try assertProcessStillAlive(instanceId: instance.id, identity: identity)
            guard let sockets = inspector.inspectListeningSockets(pid: identity.pid) else {
                sawInspectionFailure = true
                Thread.sleep(forTimeInterval: 0.03)
                continue
            }
            sawInspectionFailure = false
            try BindAuditor.audit(
                sockets: sockets,
                policy: instance.bindPolicy,
                socksPort: instance.socksEndpoint.port,
                privatePorts: privatePorts
            )
            if !requireSOCKS { return }
            if hasExactSOCKSListener(
                sockets: sockets,
                endpoint: instance.socksEndpoint,
                policy: instance.bindPolicy
            ), try verifySOCKSGreetingAndReaudit(
                instance: instance,
                identity: identity,
                privatePorts: privatePorts,
                deadline: deadline
            ) {
                return
            }
            pollCount += 1
            Thread.sleep(forTimeInterval: pollCount < 10 ? 0.025 : 0.06)
        }
        throw readinessTimeoutError(instance: instance, sawInspectionFailure: sawInspectionFailure)
    }

    private func collectPrivatePorts(for instance: InstanceDefinition) -> Set<Int> {
        var ports: Set<Int> = []
        if let metrics = instance.metricsEndpoint { ports.insert(metrics.port) }
        if case let .loopbackTCP(ctrl) = instance.controlEndpoint { ports.insert(ctrl.port) }
        return ports
    }

    private func assertProcessStillAlive(instanceId: String, identity: ProcessIdentity) throws {
        guard let live = inspector.liveIdentity(pid: identity.pid),
              live.matchesStableIdentity(identity) else {
            throw PiplyError(code: .runtimeError, message: "Instance '\(instanceId)' exited before readiness.")
        }
    }

    func verifyLiveOwnershipAndBindPolicy(
        instance: InstanceDefinition,
        plugin: LoadedPlugin,
        identity: ProcessIdentity
    ) throws {
        try assertProcessStillAlive(instanceId: instance.id, identity: identity)
        guard let sockets = inspector.inspectListeningSockets(pid: identity.pid) else {
            throw PiplyError(
                code: .runtimeError,
                message: "Unable to inspect listening sockets for '\(instance.id)' before commit."
            )
        }
        try BindAuditor.audit(
            sockets: sockets,
            policy: instance.bindPolicy,
            socksPort: instance.socksEndpoint.port,
            privatePorts: collectPrivatePorts(for: instance)
        )
        if plugin.manifest.health.probe == "socks5Handshake" {
            guard hasExactSOCKSListener(
                sockets: sockets,
                endpoint: instance.socksEndpoint,
                policy: instance.bindPolicy
            ) else {
                throw PiplyError(
                    code: .runtimeError,
                    message: "Instance '\(instance.id)' lost required SOCKS5 listener before commit."
                )
            }
        }
    }

    private func verifySOCKSGreetingAndReaudit(
        instance: InstanceDefinition,
        identity: ProcessIdentity,
        privatePorts: Set<Int>,
        deadline: Date
    ) throws -> Bool {
        let rawRemainingMs = Int(deadline.timeIntervalSinceNow * 1000)
        guard rawRemainingMs > 0 else { return false }
        let probeTimeoutMs = min(1500, rawRemainingMs)
        let report = SOCKS5Verifier(ownershipChecker: inspector).probe(
            endpoint: instance.socksEndpoint,
            expectedPid: identity.pid,
            options: SOCKS5ProbeOptions(timeoutMs: probeTimeoutMs)
        )
        guard report.listenerOwnership.status == .ok,
              report.greeting.status == .ok || report.greeting.status == .authRequired else {
            return false
        }
        // Require a complete post-greeting scan, exact SOCKS ownership, bind audit, and live identity (R2-P1-04).
        guard let finalSockets = inspector.inspectListeningSockets(pid: identity.pid) else {
            return false
        }
        try BindAuditor.audit(
            sockets: finalSockets,
            policy: instance.bindPolicy,
            socksPort: instance.socksEndpoint.port,
            privatePorts: privatePorts
        )
        guard hasExactSOCKSListener(
            sockets: finalSockets,
            endpoint: instance.socksEndpoint,
            policy: instance.bindPolicy
        ) else {
            return false
        }
        try assertProcessStillAlive(instanceId: instance.id, identity: identity)
        return true
    }

    private func readinessTimeoutError(instance: InstanceDefinition, sawInspectionFailure: Bool) -> PiplyError {
        if sawInspectionFailure {
            return PiplyError(
                code: .runtimeError,
                message: "Unable to inspect listening sockets for instance '\(instance.id)' before timeout."
            )
        }
        let ep = instance.socksEndpoint.displayString
        return PiplyError(
            code: .runtimeError,
            message: "Instance '\(instance.id)' did not expose a ready SOCKS5 listener on \(ep)."
        )
    }

    func hasExactSOCKSListener(
        sockets: [ListeningSocketInfo],
        endpoint: HostPort,
        policy: BindPolicy
    ) -> Bool {
        let clean = endpoint.host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        let targetAddr = clean == "localhost" ? "127.0.0.1" : clean
        let expectedFamily = targetAddr.contains(":") ? AF_INET6 : AF_INET
        return sockets.contains { sock in
            guard sock.port == endpoint.port && sock.family == expectedFamily else { return false }
            if sock.address == targetAddr { return true }
            return policy == .reviewedCustom && sock.isWildcard
        }
    }

    func unwindFailedStart(
        instanceId: String,
        starting: RuntimePidState,
        spawnedPending: VerifiedPendingLaunch?,
        originalError: Error
    ) throws {
        if let livePending = spawnedPending {
            try unwindPostSpawnOutsideRegistry(
                instanceId: instanceId,
                livePending: livePending,
                originalError: originalError
            )
        } else {
            try unwindPreSpawnReservation(
                instanceId: instanceId,
                starting: starting,
                originalError: originalError
            )
        }
    }

    enum StopReservation {
        case alreadyIdle(generation: Int?)
        case reserved(previousState: PidRecordState, record: RuntimePidState)
    }

    func unwindPreSpawnReservation(
        instanceId: String,
        starting: RuntimePidState,
        originalError: Error
    ) throws {
        do {
            try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
                guard let current = try readPidState(instanceId: instanceId),
                      current.state == .starting,
                      current.pid == nil,
                      current.operationId == starting.operationId,
                      current.launchId == starting.launchId,
                      current.generation == starting.generation else {
                    return
                }
                try removeMatchingPidAndRenderStrict(starting)
            }
        } catch let unwindErr {
            throw PiplyError(
                code: .runtimeError,
                message: "Start failed (\(originalError)) and pre-spawn cleanup failed (\(unwindErr))."
            )
        }
    }

    /// Removes rendered config FIRST, then PID file, propagating non-missing errors so retry can clean both (R6-P2-01).
    func removeMatchingPidAndRenderStrict(_ record: RuntimePidState, bypassLease: Bool = false) throws {
        let activeLease = bypassLease ? nil : writeLease
        try OwnerWriteLease.run(activeLease) {
            if let current = try readPidState(instanceId: record.instanceId),
               current.operationId != record.operationId
               || current.launchId != record.launchId
               || current.generation != record.generation {
                return
            }
            if let rendered = record.renderedConfigPath {
                do {
                    try FileManager.default.removeItem(atPath: rendered)
                } catch let err as NSError where err.domain == NSCocoaErrorDomain && err.code == NSFileNoSuchFileError {
                    // Already removed.
                }
            }
            let pidURL = paths.pidStateURL(for: record.instanceId)
            do {
                try FileManager.default.removeItem(at: pidURL)
            } catch let err as NSError where err.domain == NSCocoaErrorDomain && err.code == NSFileNoSuchFileError {
                // Already removed.
            }
        }
    }

    func restoreReservedStopIfStillStopping(reservedRecord: RuntimePidState, prevState: PidRecordState) throws {
        guard prevState != .stopping else { return }
        try FileLock.withLock(at: paths.instanceLockURL(for: reservedRecord.instanceId)) {
            guard var current = try readPidState(instanceId: reservedRecord.instanceId),
                  current.state == .stopping,
                  current.operationId == reservedRecord.operationId,
                  current.launchId == reservedRecord.launchId,
                  current.generation == reservedRecord.generation else {
                clearPendingStopRestoration(for: reservedRecord.instanceId)
                return
            }
            current.state = prevState
            current.stopOriginState = nil
            try writePidState(current)
            if let ident = current.identity, prevState == .running {
                restoreSupervisionWatcher(record: current, identity: ident)
            }
            clearPendingStopRestoration(for: reservedRecord.instanceId)
        }
    }

    func unwindPostSpawnOutsideRegistry(
        instanceId: String,
        livePending: VerifiedPendingLaunch,
        originalError: Error
    ) throws {
        do {
            try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
                try rollbackPostExec(identity: livePending.identity, record: livePending.record, matchExecutable: false)
            }
        } catch let unwindErr {
            watchIfAppOwner(
                instanceId: instanceId,
                generation: livePending.record.generation,
                identity: livePending.identity
            )
            try? terminateVerified(identity: livePending.identity, timeoutSec: 1, matchExecutable: false)
            throw PiplyError(
                code: .runtimeError,
                message: "Start commit failed (\(originalError)) and rollback failed (\(unwindErr))."
            )
        }
    }

    func verifyAndReserveStopForRow(instanceId: String, expectedRowUid: String) throws -> StopReservation {
        try instanceStore.withRegistryTransaction { file, _ in
            guard let row = file.instances.first(where: { $0.id == instanceId }),
                  row.rowUid == expectedRowUid else {
                throw PiplyError(
                    code: .requestConflict,
                    message: "Instance '\(instanceId)' was removed or replaced before stop."
                )
            }
            // Invalidate retry ONLY after rowUid matches so stale stops never disturb replacements (R5-P1-02).
            invalidateRetry(instanceId: instanceId)
            return try FileLock.withLock(at: paths.instanceLockURL(for: instanceId)) {
                guard var record = try readPidState(instanceId: instanceId) else {
                    return .alreadyIdle(generation: nil)
                }
                if record.identity == nil {
                    if record.state == .ambiguous {
                        throw PiplyError(
                            code: .ambiguousTarget,
                            message: "Instance '\(instanceId)' is quarantined as ambiguous without process identity."
                        )
                    }
                    cleanupIfMatches(record)
                    return .alreadyIdle(generation: record.generation)
                }
                let prevState = record.state
                if record.state == .running || record.state == .starting || record.state == .pendingExec
                    || record.state == .ambiguous {
                    record.stopOriginState = prevState
                    record.state = .stopping
                    try writePidState(record)
                }
                return .reserved(previousState: prevState, record: record)
            }
        }
    }

    struct PreparedStopTarget {
        let record: RuntimePidState
        let prevState: PidRecordState
        let identity: ProcessIdentity
        let alreadyGone: Bool
    }

    func prepareStopTargetLocked(
        instanceId: String,
        reservedStop: (record: RuntimePidState, prevState: PidRecordState)?,
        bypassLease: Bool
    ) throws -> PreparedStopTarget? {
        guard var record = try readPidState(instanceId: instanceId) else {
            if reservedStop != nil {
                throw PiplyError(code: .requestConflict, message: "Reserved stop target '\(instanceId)' disappeared.")
            }
            return nil
        }
        if let reserved = reservedStop {
            guard record.operationId == reserved.record.operationId,
                  record.launchId == reserved.record.launchId,
                  record.generation == reserved.record.generation else {
                throw PiplyError(code: .requestConflict, message: "Instance '\(instanceId)' was replaced before stop.")
            }
        }
        let dummy = ProcessIdentity(pid: 0, pgid: 0, sid: 0, uid: 0, startTimeEpochUs: 0, executablePath: "")
        guard let ident = record.identity else {
            if record.state == .ambiguous {
                throw PiplyError(
                    code: .ambiguousTarget,
                    message: "Instance '\(instanceId)' is quarantined as ambiguous without process identity."
                )
            }
            cleanupIfMatches(record, bypassLease: bypassLease)
            return PreparedStopTarget(record: record, prevState: record.state, identity: dummy, alreadyGone: true)
        }
        let effectiveState = reservedStop?.prevState ?? record.state
        switch inspector.observeProcess(pid: ident.pid) {
        case .unknown:
            record.state = .ambiguous
            try writePidState(record, bypassLease: bypassLease)
            throw PiplyError(
                code: .ambiguousTarget,
                message: "Unable to verify identity of pid \(ident.pid); quarantined as ambiguous."
            )
        case .gone:
            cleanupIfMatches(record, bypassLease: bypassLease)
            return PreparedStopTarget(record: record, prevState: record.state, identity: ident, alreadyGone: true)
        case let .alive(live):
            return resolveAliveStopTarget(
                record: record, ident: ident, live: live, effectiveState: effectiveState, bypassLease: bypassLease
            )
        }
    }

    // swiftlint:disable:next function_parameter_count
    func executeStopTargetLocked(
        record initialRecord: RuntimePidState,
        prevState: PidRecordState,
        ident: ProcessIdentity,
        timeoutSec: Int?,
        bypassLease: Bool,
        gracefulControlQuit: ((RuntimePidState) -> Bool)?
    ) throws -> Int {
        var record = initialRecord
        if record.state != .stopping {
            record.stopOriginState = record.state
            record.state = .stopping
            try writePidState(record, bypassLease: bypassLease)
        }
        reaper.cancelWatch(instanceId: record.instanceId, generation: record.generation)
        let waitSec = max(1, timeoutSec ?? 3)
        do {
            if let quitHook = gracefulControlQuit, quitHook(record),
               try waitForConfirmedExit(identity: ident, timeoutSec: Double(waitSec), matchExecutable: true) {
                cleanupIfMatches(record, bypassLease: bypassLease)
                return record.generation
            }
            try terminateVerified(
                identity: ident,
                timeoutSec: Double(waitSec),
                matchExecutable: true,
                bypassLease: bypassLease
            )
            cleanupIfMatches(record, bypassLease: bypassLease)
            return record.generation
        } catch let err as PiplyError {
            handleStopFailure(
                record: record,
                prevState: prevState,
                identity: ident,
                error: err,
                bypassLease: bypassLease
            )
            throw err
        }
    }
}
