import Foundation

public enum SOCKS5Method: UInt8, Sendable, Codable, Equatable {
    case noAuth = 0x00
    case userPass = 0x02
    case noAcceptable = 0xFF
}

public enum SOCKS5AddressType: UInt8, Sendable, Codable, Equatable {
    case ipv4 = 0x01
    case domain = 0x03
    case ipv6 = 0x04
}

public enum SOCKS5ReplyCode: UInt8, Sendable, Codable, Equatable {
    case succeeded = 0x00
    case generalFailure = 0x01
    case connectionNotAllowed = 0x02
    case networkUnreachable = 0x03
    case hostUnreachable = 0x04
    case connectionRefused = 0x05
    case ttlExpired = 0x06
    case commandNotSupported = 0x07
    case addressTypeNotSupported = 0x08
}

public struct SOCKS5ConnectHeader: Sendable, Equatable {
    public let reply: SOCKS5ReplyCode
    public let addressType: SOCKS5AddressType
}

public enum SOCKS5StageStatus: String, Sendable, Codable, Equatable {
    case ok
    case failed
    case skipped
    case authRequired
}

public struct SOCKS5StageResult: Sendable, Codable, Equatable {
    public let status: SOCKS5StageStatus
    public let latencyMs: Double?
    public let detail: String?

    public init(status: SOCKS5StageStatus, latencyMs: Double? = nil, detail: String? = nil) {
        self.status = status
        self.latencyMs = latencyMs
        self.detail = detail
    }

    public static func skipped(_ reason: String? = nil) -> SOCKS5StageResult {
        SOCKS5StageResult(status: .skipped, latencyMs: nil, detail: reason)
    }
}

public struct SOCKS5Credentials: Sendable, Equatable {
    public let username: String
    public let password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

public struct SOCKS5ProbeOptions: Sendable, Equatable {
    public let timeoutMs: Int
    public let credentials: SOCKS5Credentials?
    public let connectTarget: HostPort?
    public let echoTarget: HostPort?
    public let httpPath: String?

    public init(
        timeoutMs: Int = 3000,
        credentials: SOCKS5Credentials? = nil,
        connectTarget: HostPort? = nil,
        echoTarget: HostPort? = nil,
        httpPath: String? = nil
    ) {
        self.timeoutMs = timeoutMs
        self.credentials = credentials
        self.connectTarget = connectTarget
        self.echoTarget = echoTarget
        self.httpPath = httpPath
    }
}

public struct SOCKS5ProbeReport: Sendable, Codable, Equatable {
    public let endpoint: String
    public let listenerOwnership: SOCKS5StageResult
    public let greeting: SOCKS5StageResult
    public let subnegotiation: SOCKS5StageResult
    public let connect: SOCKS5StageResult
    public let roundTrip: SOCKS5StageResult
    public let selectedMethod: UInt8?
    public let boundAddress: String?

    public var isHealthy: Bool {
        let baseOK = listenerOwnership.status == .ok
            && (greeting.status == .ok || greeting.status == .authRequired)
            && subnegotiation.status != .failed
            && connect.status != .failed
            && roundTrip.status != .failed
        return baseOK
    }

    public var primaryLatencyMs: Double? {
        if roundTrip.status == .ok, let ms = roundTrip.latencyMs { return ms }
        if connect.status == .ok, let ms = connect.latencyMs { return ms }
        if greeting.status == .ok || greeting.status == .authRequired, let ms = greeting.latencyMs { return ms }
        return nil
    }

    public var failureSummary: String? {
        let stages: [(String, SOCKS5StageResult)] = [
            ("ownership", listenerOwnership),
            ("greeting", greeting),
            ("auth", subnegotiation),
            ("connect", connect),
            ("roundTrip", roundTrip)
        ]
        for (name, stage) in stages where stage.status == .failed {
            if let detail = stage.detail, !detail.isEmpty {
                return "\(name): \(detail)"
            }
            return "\(name): failed"
        }
        return nil
    }
}

public protocol ListenerOwnershipChecking: Sendable {
    func isListenerOwned(endpoint: HostPort, expectedPid: Int32) -> Bool
}
