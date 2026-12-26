import Foundation

public enum QuitPolicy: String, Sendable, Codable, Equatable, CaseIterable {
    case stop
    case detach
    case ask
}

public struct PortPoolConfig: Sendable, Codable, Equatable {
    public var startPort: Int
    public var endPort: Int

    public init(startPort: Int = 10801, endPort: Int = 10899) {
        self.startPort = startPort
        self.endPort = endPort
    }

    public func validate() throws {
        guard startPort >= 1024, endPort <= 65535, startPort <= endPort else {
            throw PiplyError(
                code: .invalidArgs,
                message: "Port pool range \(startPort)..\(endPort) must be within 1024..65535."
            )
        }
    }
}

public struct PiplyConfig: Sendable, Codable, Equatable {
    public static let supportedSchemaVersion = 1

    public var schemaVersion: Int
    public var quitPolicy: QuitPolicy
    public var launchAtLogin: Bool
    public var portPool: PortPoolConfig
    public var logBufferLines: Int
    public var logBufferMaxBytes: Int
    public var probeTimeoutMs: Int

    public init(
        schemaVersion: Int = PiplyConfig.supportedSchemaVersion,
        quitPolicy: QuitPolicy = .stop,
        launchAtLogin: Bool = false,
        portPool: PortPoolConfig = PortPoolConfig(),
        logBufferLines: Int = 1000,
        logBufferMaxBytes: Int = 1_048_576,
        probeTimeoutMs: Int = 3000
    ) {
        self.schemaVersion = schemaVersion
        self.quitPolicy = quitPolicy
        self.launchAtLogin = launchAtLogin
        self.portPool = portPool
        self.logBufferLines = logBufferLines
        self.logBufferMaxBytes = logBufferMaxBytes
        self.probeTimeoutMs = probeTimeoutMs
    }

    public func validate() throws {
        if schemaVersion > Self.supportedSchemaVersion {
            let msg = "Config schemaVersion \(schemaVersion) exceeds supported \(Self.supportedSchemaVersion)."
            throw PiplyError(code: .unsupportedSchemaVersion, message: msg)
        }
        guard schemaVersion >= 1 else {
            throw PiplyError(code: .invalidArgs, message: "Config schemaVersion must be >= 1.")
        }
        try portPool.validate()
        guard (50...20_000).contains(logBufferLines) else {
            throw PiplyError(code: .invalidArgs, message: "logBufferLines must be in 50...20000.")
        }
        guard (16_384...10_485_760).contains(logBufferMaxBytes) else {
            throw PiplyError(code: .invalidArgs, message: "logBufferMaxBytes must be in 16384...10485760.")
        }
        guard (200...30_000).contains(probeTimeoutMs) else {
            throw PiplyError(code: .invalidArgs, message: "probeTimeoutMs must be in 200...30000.")
        }
    }
}
