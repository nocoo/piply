import Darwin
import Foundation

public struct ProcessIdentity: Sendable, Codable, Equatable {
    public let pid: Int32
    public let pgid: Int32
    public let sid: Int32
    public let uid: UInt32
    public let startTimeEpochUs: Int64
    public let executablePath: String

    public init(
        pid: Int32,
        pgid: Int32,
        sid: Int32,
        uid: UInt32,
        startTimeEpochUs: Int64,
        executablePath: String
    ) {
        self.pid = pid
        self.pgid = pgid
        self.sid = sid
        self.uid = uid
        self.startTimeEpochUs = startTimeEpochUs
        self.executablePath = executablePath
    }

    public func matchesStableIdentity(_ other: ProcessIdentity) -> Bool {
        matchesProcessInstance(other) && executablePath == other.executablePath
    }

    public func matchesProcessInstance(_ other: ProcessIdentity) -> Bool {
        pid == other.pid
            && uid == other.uid
            && startTimeEpochUs == other.startTimeEpochUs
    }
}

public struct ListeningSocketInfo: Sendable, Codable, Equatable {
    public let family: Int32
    public let address: String
    public let port: Int
    public let isLoopback: Bool
    public let isWildcard: Bool

    public init(family: Int32, address: String, port: Int, isLoopback: Bool, isWildcard: Bool) {
        self.family = family
        self.address = address
        self.port = port
        self.isLoopback = isLoopback
        self.isWildcard = isWildcard
    }
}

public struct EstablishedTCPTuple: Sendable, Equatable {
    public let family: Int32
    public let localAddress: String
    public let localPort: Int
    public let foreignAddress: String
    public let foreignPort: Int

    public init(
        family: Int32,
        localAddress: String,
        localPort: Int,
        foreignAddress: String,
        foreignPort: Int
    ) {
        self.family = family
        self.localAddress = localAddress
        self.localPort = localPort
        self.foreignAddress = foreignAddress
        self.foreignPort = foreignPort
    }
}

public struct UnixPeerCredentials: Sendable, Equatable {
    public let pid: Int32
    public let uid: UInt32

    public init(pid: Int32, uid: UInt32) {
        self.pid = pid
        self.uid = uid
    }
}

public enum ProcessLivenessObservation: Sendable, Equatable {
    case alive(ProcessIdentity)
    case gone
    case unknown
}

public enum InstanceHealthStatus: String, Sendable, Codable, Equatable {
    case healthy
    case degraded
    case dead
    case unknown
}

public struct InstanceHealthState: Sendable, Codable, Equatable {
    public var status: InstanceHealthStatus
    public var latencyMs: Double?
    public var consecutiveFailures: Int
    public var lastCheckAtEpochSec: Double?
    public var lastSuccessAtEpochSec: Double?
    public var lastError: String?
    public var healRestartCount: Int
    public var nextHealAllowedAtEpochSec: Double?

    public init(
        status: InstanceHealthStatus = .unknown,
        latencyMs: Double? = nil,
        consecutiveFailures: Int = 0,
        lastCheckAtEpochSec: Double? = nil,
        lastSuccessAtEpochSec: Double? = nil,
        lastError: String? = nil,
        healRestartCount: Int = 0,
        nextHealAllowedAtEpochSec: Double? = nil
    ) {
        self.status = status
        self.latencyMs = latencyMs
        self.consecutiveFailures = consecutiveFailures
        self.lastCheckAtEpochSec = lastCheckAtEpochSec
        self.lastSuccessAtEpochSec = lastSuccessAtEpochSec
        self.lastError = lastError
        self.healRestartCount = healRestartCount
        self.nextHealAllowedAtEpochSec = nextHealAllowedAtEpochSec
    }
}

public enum PidRecordState: String, Sendable, Codable, Equatable {
    case starting
    case pendingExec
    case running
    case stopping
    case ambiguous
}

public struct RuntimePidState: Sendable, Codable, Equatable {
    public var instanceId: String
    public var state: PidRecordState
    public var operationId: String
    public var generation: Int
    public var owner: String
    public var pid: Int32?
    public var pgid: Int32?
    public var sid: Int32?
    public var uid: UInt32?
    public var executablePath: String?
    public var expectedExecutablePath: String
    public var startTimeEpochUs: Int64?
    public var logPath: String
    public var logStartOffset: UInt64
    public var renderedConfigPath: String?
    public var pluginSource: PluginSourceKind
    public var manifestSHA256: String
    public var startedAtEpochSec: Double
    public var launchId: String?
    public var pinnedConfigMode: String?
    public var pinnedEndpointsResolved: Bool?
    public var pinnedMetricsEndpoint: HostPort?
    public var pinnedControlEndpoint: LocalEndpoint?
    public var executableSHA256: String?
    public var stopOriginState: PidRecordState?
    public var preExecTransitionPending: Bool?

    public var identity: ProcessIdentity? {
        guard let pid, let pgid, let sid, let uid,
              let startTimeEpochUs, let executablePath else {
            return nil
        }
        return ProcessIdentity(
            pid: pid,
            pgid: pgid,
            sid: sid,
            uid: uid,
            startTimeEpochUs: startTimeEpochUs,
            executablePath: executablePath
        )
    }
}

public struct BackoffPolicy: Sendable, Equatable {
    public let baseDelaySec: Double
    public let maxDelaySec: Double
    public let maxRetriesInWindow: Int
    public let windowSec: Double
    public let stableResetSec: Double
    private var attemptTimestamps: [Double] = []

    public init(
        baseDelaySec: Double = 1.0,
        maxDelaySec: Double = 30.0,
        maxRetriesInWindow: Int = 5,
        windowSec: Double = 300.0,
        stableResetSec: Double = 60.0
    ) {
        self.baseDelaySec = baseDelaySec
        self.maxDelaySec = maxDelaySec
        self.maxRetriesInWindow = maxRetriesInWindow
        self.windowSec = windowSec
        self.stableResetSec = stableResetSec
    }

    public mutating func nextDelay(now: Double, isDeterministicFailure: Bool) -> Double? {
        guard !isDeterministicFailure else { return nil }
        attemptTimestamps.removeAll { now - $0 > windowSec }
        guard attemptTimestamps.count < maxRetriesInWindow else { return nil }
        let exp = pow(2.0, Double(attemptTimestamps.count))
        attemptTimestamps.append(now)
        return min(maxDelaySec, baseDelaySec * exp)
    }

    public mutating func recordStableRun(uptimeSec: Double) {
        if uptimeSec >= stableResetSec {
            attemptTimestamps.removeAll()
        }
    }
}

public enum BindAuditor {
    public static func audit(
        sockets: [ListeningSocketInfo],
        policy: BindPolicy,
        socksPort: Int,
        privatePorts: Set<Int>
    ) throws {
        for sock in sockets {
            if privatePorts.contains(sock.port) && (!sock.isLoopback || sock.isWildcard) {
                throw PiplyError(
                    code: .forbiddenBind,
                    message: "Private metrics/control port \(sock.port) bound to non-loopback '\(sock.address)'."
                )
            }
            if sock.port == socksPort && policy == .loopbackOnly && (!sock.isLoopback || sock.isWildcard) {
                throw PiplyError(
                    code: .forbiddenBind,
                    message: "SOCKS port \(socksPort) bound to '\(sock.address)' violates loopbackOnly policy."
                )
            }
        }
    }
}

public protocol ProcessInspecting: ListenerOwnershipChecking, Sendable {
    func liveIdentity(pid: Int32) -> ProcessIdentity?
    func observeProcess(pid: Int32) -> ProcessLivenessObservation
    func listeningSockets(pid: Int32) -> [ListeningSocketInfo]
    func inspectListeningSockets(pid: Int32) -> [ListeningSocketInfo]?
    func hasEstablishedTCPPeer(pid: Int32, expectedTuple: EstablishedTCPTuple) -> Bool
    func reversedPeerTCPTuple(clientFd: Int32) -> EstablishedTCPTuple?
    func unixPeerCredentials(fd: Int32) -> UnixPeerCredentials?
}

public extension ProcessInspecting {
    func observeProcess(pid: Int32) -> ProcessLivenessObservation {
        guard pid > 0 else { return .gone }
        if let ident = liveIdentity(pid: pid) {
            return .alive(ident)
        }
        return (kill(pid, 0) == -1 && errno == ESRCH) ? .gone : .unknown
    }

    func inspectListeningSockets(pid: Int32) -> [ListeningSocketInfo]? {
        listeningSockets(pid: pid)
    }
}
