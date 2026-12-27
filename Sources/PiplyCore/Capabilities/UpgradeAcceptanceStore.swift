import CryptoKit
import Foundation

public struct UpgradeAcceptanceReceipt: Sendable, Codable, Equatable {
    public let schemaVersion: Int
    public let pluginId: String
    public let candidatePath: String
    public let candidateSHA256: String
    public let manifestSHA256: String
    public let wireVersion: String
    public let versionHeader: String
    public let launchId: String?
    public let generation: Int?
    public let l2WritesVerified: Bool
    public let verifiedAt: String

    public init(
        schemaVersion: Int = 1,
        pluginId: String,
        candidatePath: String,
        candidateSHA256: String,
        manifestSHA256: String,
        wireVersion: String,
        versionHeader: String,
        launchId: String? = nil,
        generation: Int? = nil,
        l2WritesVerified: Bool = true,
        verifiedAt: String = ISO8601DateFormatter().string(from: Date())
    ) {
        self.schemaVersion = schemaVersion
        self.pluginId = pluginId
        self.candidatePath = candidatePath
        self.candidateSHA256 = candidateSHA256
        self.manifestSHA256 = manifestSHA256
        self.wireVersion = wireVersion
        self.versionHeader = versionHeader
        self.launchId = launchId
        self.generation = generation
        self.l2WritesVerified = l2WritesVerified
        self.verifiedAt = verifiedAt
    }
}

public struct UpgradeAcceptanceRegistry: Sendable, Codable, Equatable {
    public static let supportedSchemaVersion = 1
    public var schemaVersion: Int
    public var entries: [String: UpgradeAcceptanceReceipt]
    public var retained: [String: [UpgradeAcceptanceReceipt]]?

    public init(
        schemaVersion: Int = 1,
        entries: [String: UpgradeAcceptanceReceipt] = [:],
        retained: [String: [UpgradeAcceptanceReceipt]]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.entries = entries
        self.retained = retained
    }
}

/// Reads and verifies `accepted-upgrades.json` receipts bound to candidate binary + manifest SHA-256 (R3-P1-08).
public struct UpgradeAcceptanceStore: Sendable {
    public let paths: ConfigPaths

    public init(paths: ConfigPaths) {
        self.paths = paths
    }

    public func loadReceipt(forPlugin pluginId: String) -> UpgradeAcceptanceReceipt? {
        loadReceipts(forPlugin: pluginId).first
    }

    /// Returns the active receipt plus retained prior verified receipts for rolling-upgrade overlap (R5-P2-04).
    public func loadReceipts(forPlugin pluginId: String) -> [UpgradeAcceptanceReceipt] {
        let url = paths.acceptedUpgradesURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return []
        }
        if let registry = try? JSONDecoder().decode(UpgradeAcceptanceRegistry.self, from: data),
           registry.schemaVersion == UpgradeAcceptanceRegistry.supportedSchemaVersion {
            var list: [UpgradeAcceptanceReceipt] = []
            if let active = registry.entries[pluginId] { list.append(active) }
            if let prior = registry.retained?[pluginId] { list.append(contentsOf: prior) }
            return list
        }
        if let single = try? JSONDecoder().decode(UpgradeAcceptanceReceipt.self, from: data),
           single.schemaVersion == UpgradeAcceptanceRegistry.supportedSchemaVersion,
           single.pluginId == pluginId {
            return [single]
        }
        return []
    }

    public func saveReceipt(_ receipt: UpgradeAcceptanceReceipt) throws {
        var entries: [String: UpgradeAcceptanceReceipt] = [:]
        var retained: [String: [UpgradeAcceptanceReceipt]] = [:]
        let url = paths.acceptedUpgradesURL
        if FileManager.default.fileExists(atPath: url.path),
           let data = try? Data(contentsOf: url) {
            if let existing = try? JSONDecoder().decode(UpgradeAcceptanceRegistry.self, from: data) {
                entries = existing.entries
                retained = existing.retained ?? [:]
            } else if let single = try? JSONDecoder().decode(UpgradeAcceptanceReceipt.self, from: data) {
                entries[single.pluginId] = single
            }
        }
        if let previous = entries[receipt.pluginId] {
            let incomingKey = (receipt.candidateSHA256.lowercased(), receipt.manifestSHA256)
            let previousKey = (previous.candidateSHA256.lowercased(), previous.manifestSHA256)
            var priorList = (retained[receipt.pluginId] ?? []).filter { item in
                let key = (item.candidateSHA256.lowercased(), item.manifestSHA256)
                return key != incomingKey && key != previousKey
            }
            if previousKey != incomingKey {
                priorList.insert(previous, at: 0)
            }
            if priorList.isEmpty {
                retained.removeValue(forKey: receipt.pluginId)
            } else {
                retained[receipt.pluginId] = Array(priorList.prefix(2))
            }
        }
        entries[receipt.pluginId] = receipt
        let registry = UpgradeAcceptanceRegistry(entries: entries, retained: retained.isEmpty ? nil : retained)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try AtomicFileWriter.writePrivate(try encoder.encode(registry), to: url)
    }

    public func isVerifiedForMutations(
        plugin: LoadedPlugin,
        executablePath: String,
        pinnedExecutableSHA256: String?,
        verifyLiveDiskHash: Bool = true
    ) -> Bool {
        guard let pinnedSHA = pinnedExecutableSHA256, !pinnedSHA.isEmpty else {
            return false
        }
        let targetSHA = pinnedSHA.lowercased()
        let matched = loadReceipts(forPlugin: plugin.manifest.id).contains { receipt in
            receipt.l2WritesVerified
                && receipt.manifestSHA256 == plugin.manifestSHA256
                && receipt.candidateSHA256.lowercased() == targetSHA
        }
        guard matched else { return false }
        if !verifyLiveDiskHash { return true }
        guard let liveSHA = Self.fileSHA256Hex(atPath: executablePath) else { return false }
        return liveSHA.lowercased() == targetSHA
    }

    /// Streams the file in 64 KiB chunks so large binaries never allocate whole-file buffers in RAM.
    public static func fileSHA256Hex(atPath path: String) -> String? {
        let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard let handle = try? FileHandle(forReadingFrom: resolved) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 65_536)
            } catch {
                return nil
            }
            guard let data = chunk, !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
