import Darwin
import Foundation

public enum ChildExitKind: Sendable, Equatable {
    case directExited(code: Int32)
    case directSignaled(signal: Int32)
    case directUnknownStatus
    case adoptedExitedUnknownStatus
}

public final class ChildReaper: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ai.hexly.piply.reaper", qos: .utility)
    private let lock = NSLock()
    private var sources: [String: DispatchSourceProcess] = [:]
    private let inspector: any ProcessInspecting

    public init(inspector: any ProcessInspecting = DarwinProcessInspector()) {
        self.inspector = inspector
    }

    public func watchDirectChild(
        instanceId: String,
        generation: Int,
        identity: ProcessIdentity,
        onExit: @escaping @Sendable (String, Int, ProcessIdentity, ChildExitKind) -> Void
    ) {
        let key = "\(instanceId)#\(generation)"
        let source = DispatchSource.makeProcessSource(identifier: identity.pid, eventMask: .exit, queue: queue)
        register(source, key: key)

        source.setEventHandler { [weak self] in
            guard let self, let active = self.take(key: key) else { return }
            active.cancel()
            let exitKind = self.reapDirectBounded(pid: identity.pid)
            onExit(instanceId, generation, identity, exitKind)
        }
        source.resume()

        // Single early-exit guard checking watch ownership BEFORE invoking waitpid.
        queue.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self, self.isRegistered(key: key) else { return }
            var status: Int32 = 0
            let res = self.waitNoHang(pid: identity.pid, status: &status)
            if res == identity.pid, let active = self.take(key: key) {
                active.cancel()
                onExit(instanceId, generation, identity, self.decodeStatus(status))
            }
        }
    }

    /// Watches an adopted (non-direct-child) process without ever calling `waitpid` (which returns ECHILD).
    public func watchAdoptedProcess(
        instanceId: String,
        generation: Int,
        identity: ProcessIdentity,
        onExit: @escaping @Sendable (String, Int, ProcessIdentity, ChildExitKind) -> Void
    ) {
        let key = "\(instanceId)#\(generation)"
        let source = DispatchSource.makeProcessSource(identifier: identity.pid, eventMask: .exit, queue: queue)
        register(source, key: key)

        source.setEventHandler { [weak self] in
            guard let self, let active = self.take(key: key) else { return }
            active.cancel()
            onExit(instanceId, generation, identity, .adoptedExitedUnknownStatus)
        }
        source.resume()

        // Post-registration revalidation using unified observation (never treat .unknown as exited, R2-P1-03).
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.isRegistered(key: key) else { return }
            switch self.inspector.observeProcess(pid: identity.pid) {
            case let .alive(live) where live.matchesStableIdentity(identity):
                return
            case .unknown:
                return
            case .gone, .alive:
                if let active = self.take(key: key) {
                    active.cancel()
                    onExit(instanceId, generation, identity, .adoptedExitedUnknownStatus)
                }
            }
        }
    }

    public func cancelWatch(instanceId: String, generation: Int) {
        let key = "\(instanceId)#\(generation)"
        take(key: key)?.cancel()
    }

    public func cancelAll() {
        lock.lock()
        let all = Array(sources.values)
        sources.removeAll()
        lock.unlock()
        all.forEach { $0.cancel() }
    }

    private func register(_ source: DispatchSourceProcess, key: String) {
        lock.lock()
        let old = sources.updateValue(source, forKey: key)
        lock.unlock()
        old?.cancel()
    }

    private func isRegistered(key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sources[key] != nil
    }

    private func take(key: String) -> DispatchSourceProcess? {
        lock.lock()
        let src = sources.removeValue(forKey: key)
        lock.unlock()
        return src
    }

    private func reapDirectBounded(pid: Int32) -> ChildExitKind {
        for attempt in 0..<5 {
            var status: Int32 = 0
            let res = waitNoHang(pid: pid, status: &status)
            if res == pid {
                return decodeStatus(status)
            }
            if res < 0 {
                return .directUnknownStatus
            }
            if attempt < 4 {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        return .directUnknownStatus
    }

    private func waitNoHang(pid: Int32, status: inout Int32) -> Int32 {
        while true {
            let res = waitpid(pid, &status, WNOHANG)
            if res < 0 && errno == EINTR { continue }
            return res
        }
    }

    private func decodeStatus(_ status: Int32) -> ChildExitKind {
        let sig = status & 0x7F
        if sig != 0 {
            return .directSignaled(signal: sig)
        }
        return .directExited(code: (status >> 8) & 0xFF)
    }
}
