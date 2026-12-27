import CryptoKit
import Foundation

private struct SchemaProbe: Decodable {
    let schemaVersion: Int
}

private enum CorruptBackup {
    /// Content-addressed quarantine prevents creating duplicate backups on repeated reads of unchanged corrupt bytes.
    static func quarantine(fileURL: URL, data: Data) -> String? {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(12)
        let backupName = "\(fileURL.lastPathComponent).corrupt-\(digest)"
        let backupURL = fileURL.deletingLastPathComponent().appendingPathComponent(backupName)
        if FileManager.default.fileExists(atPath: backupURL.path) {
            return backupURL.path
        }
        do {
            try AtomicFileWriter.writePrivate(data, to: backupURL)
            return backupURL.path
        } catch {
            return nil
        }
    }
}

public struct ConfigStore: Sendable {
    public let paths: ConfigPaths
    public let writeLease: OwnerWriteLease?

    public init(paths: ConfigPaths, writeLease: OwnerWriteLease? = nil) {
        self.paths = paths
        self.writeLease = writeLease
    }

    public func load() throws -> PiplyConfig {
        guard FileManager.default.fileExists(atPath: paths.configFileURL.path) else {
            return PiplyConfig()
        }
        let data = try Data(contentsOf: paths.configFileURL)
        if let probe = try? JSONDecoder().decode(SchemaProbe.self, from: data),
           probe.schemaVersion > PiplyConfig.supportedSchemaVersion {
            let msg = "config.json schemaVersion \(probe.schemaVersion) exceeds \(PiplyConfig.supportedSchemaVersion)."
            throw PiplyError(code: .unsupportedSchemaVersion, message: msg)
        }
        do {
            let config = try JSONDecoder().decode(PiplyConfig.self, from: data)
            try config.validate()
            return config
        } catch let error as PiplyError {
            throw error
        } catch {
            let backup = CorruptBackup.quarantine(fileURL: paths.configFileURL, data: data)
            throw PiplyError(
                code: .corruptData,
                message: "Failed to parse config.json: \(error.localizedDescription)",
                details: backup.map { ["backup": $0] }
            )
        }
    }

    public func save(_ config: PiplyConfig) throws {
        try config.validate()
        try FileLock.withLock(at: paths.registryLockURL) {
            try OwnerWriteLease.run(writeLease) {
                try saveLocked(config)
            }
        }
    }

    @discardableResult
    public func modify(_ transform: (inout PiplyConfig) throws -> Void) throws -> PiplyConfig {
        try FileLock.withLock(at: paths.registryLockURL) {
            try writeLease?.requireActive()
            var config = try load()
            try transform(&config)
            try config.validate()
            try OwnerWriteLease.run(writeLease) {
                try saveLocked(config)
            }
            return config
        }
    }

    private func saveLocked(_ config: PiplyConfig) throws {
        if FileManager.default.fileExists(atPath: paths.configFileURL.path),
           let existing = try? Data(contentsOf: paths.configFileURL),
           let probe = try? JSONDecoder().decode(SchemaProbe.self, from: existing),
           probe.schemaVersion > PiplyConfig.supportedSchemaVersion {
            throw PiplyError(
                code: .unsupportedSchemaVersion,
                message: "Refusing to overwrite newer config.json schemaVersion \(probe.schemaVersion)."
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try AtomicFileWriter.writePrivate(data, to: paths.configFileURL)
    }
}

public struct InstanceStore: Sendable {
    public let paths: ConfigPaths
    public let writeLease: OwnerWriteLease?

    public init(paths: ConfigPaths, writeLease: OwnerWriteLease? = nil) {
        self.paths = paths
        self.writeLease = writeLease
    }

    public func loadFile() throws -> InstanceRegistryFile {
        guard FileManager.default.fileExists(atPath: paths.instancesFileURL.path) else {
            return InstanceRegistryFile()
        }
        let data = try Data(contentsOf: paths.instancesFileURL)
        if let probe = try? JSONDecoder().decode(SchemaProbe.self, from: data),
           probe.schemaVersion > InstanceRegistryFile.supportedSchemaVersion {
            throw PiplyError(
                code: .unsupportedSchemaVersion,
                message: "instances.json schemaVersion \(probe.schemaVersion) exceeds supported version."
            )
        }
        do {
            let file = try JSONDecoder().decode(InstanceRegistryFile.self, from: data)
            try validateRegistryIntegrity(file.instances)
            return file
        } catch let err as PiplyError {
            throw err
        } catch {
            let backup = CorruptBackup.quarantine(fileURL: paths.instancesFileURL, data: data)
            throw PiplyError(
                code: .corruptData,
                message: "Failed to parse instances.json: \(error.localizedDescription)",
                details: backup.map { ["backup": $0] }
            )
        }
    }

    public func list() throws -> [InstanceDefinition] {
        try loadFile().instances
    }

    public func get(id: String) throws -> InstanceDefinition? {
        try loadFile().instances.first { $0.id == id }
    }

    public func create(_ instance: InstanceDefinition) throws {
        var created = instance
        created.stampRowIdentity(preserving: nil)
        try created.validate()
        try FileLock.withLock(at: paths.registryLockURL) {
            var file = try loadFile()
            if file.instances.contains(where: { $0.id == created.id }) {
                throw PiplyError(code: .invalidArgs, message: "Instance '\(created.id)' already exists.")
            }
            try checkEndpointCollisions(candidate: created, existing: file.instances)
            file.instances.append(created)
            file.instances.sort { $0.id < $1.id }
            file.revision += 1
            try writeFile(file)
        }
    }

    public func upsert(_ instance: InstanceDefinition) throws {
        try instance.validate()
        try FileLock.withLock(at: paths.registryLockURL) {
            var file = try loadFile()
            let others = file.instances.filter { $0.id != instance.id }
            try checkEndpointCollisions(candidate: instance, existing: others)
            var next = instance
            if let idx = file.instances.firstIndex(where: { $0.id == instance.id }) {
                next.stampRowIdentity(preserving: file.instances[idx])
                file.instances[idx] = next
            } else {
                next.stampRowIdentity(preserving: nil)
                file.instances.append(next)
            }
            file.instances.sort { $0.id < $1.id }
            file.revision += 1
            try writeFile(file)
        }
    }

    @discardableResult
    public func modify(
        id: String,
        _ transform: (inout InstanceDefinition) throws -> Void
    ) throws -> InstanceDefinition {
        try FileLock.withLock(at: paths.registryLockURL) {
            var file = try loadFile()
            guard let idx = file.instances.firstIndex(where: { $0.id == id }) else {
                throw PiplyError(code: .notFound, message: "Instance '\(id)' not found.")
            }
            var updated = file.instances[idx]
            try transform(&updated)
            updated.stampRowIdentity(preserving: file.instances[idx])
            try updated.validate()
            let others = file.instances.filter { $0.id != id }
            try checkEndpointCollisions(candidate: updated, existing: others)
            file.instances[idx] = updated
            file.revision += 1
            try writeFile(file)
            return updated
        }
    }

    public func remove(id: String) throws -> InstanceDefinition {
        try FileLock.withLock(at: paths.registryLockURL) {
            var file = try loadFile()
            guard let idx = file.instances.firstIndex(where: { $0.id == id }) else {
                throw PiplyError(code: .notFound, message: "Instance '\(id)' not found.")
            }
            let removed = file.instances.remove(at: idx)
            file.revision += 1
            try writeFile(file)
            return removed
        }
    }

    public func setDesiredState(
        id: String,
        state: DesiredState,
        expectedLaunchMatch: InstanceDefinition? = nil
    ) throws {
        try FileLock.withLock(at: paths.registryLockURL) {
            var file = try loadFile()
            guard let idx = file.instances.firstIndex(where: { $0.id == id }) else {
                throw PiplyError(code: .notFound, message: "Instance '\(id)' not found.")
            }
            if let expected = expectedLaunchMatch {
                var normalizedExpected = expected
                normalizedExpected.desiredState = file.instances[idx].desiredState
                if file.instances[idx] != normalizedExpected {
                    throw PiplyError(
                        code: .requestConflict,
                        message: "Instance '\(id)' was modified concurrently during start."
                    )
                }
            }
            var nextRow = file.instances[idx]
            nextRow.desiredState = state
            nextRow.stampRowIdentity(preserving: file.instances[idx])
            file.instances[idx] = nextRow
            file.revision += 1
            try writeFile(file)
        }
    }

    /// Returns the instance with a guaranteed non-nil `rowUid`, stamping and persisting legacy rows under lock.
    public func ensureRowIdentity(id: String) throws -> InstanceDefinition {
        try FileLock.withLock(at: paths.registryLockURL) {
            var file = try loadFile()
            guard let idx = file.instances.firstIndex(where: { $0.id == id }) else {
                throw PiplyError(code: .notFound, message: "Instance '\(id)' not found.")
            }
            if file.instances[idx].rowUid != nil {
                return file.instances[idx]
            }
            var stamped = file.instances[idx]
            stamped.stampRowIdentity(preserving: file.instances[idx])
            file.instances[idx] = stamped
            file.revision += 1
            try writeFile(file)
            return stamped
        }
    }

    public func removeIf(
        id: String,
        expectedRowUid: String? = nil,
        guard check: () throws -> Void
    ) throws -> InstanceDefinition {
        try FileLock.withLock(at: paths.registryLockURL) {
            var file = try loadFile()
            guard let idx = file.instances.firstIndex(where: { $0.id == id }) else {
                throw PiplyError(code: .notFound, message: "Instance '\(id)' not found.")
            }
            if let expectedRowUid, file.instances[idx].rowUid != expectedRowUid {
                throw PiplyError(
                    code: .requestConflict,
                    message: "Instance '\(id)' was replaced concurrently before removal."
                )
            }
            try check()
            let removed = file.instances.remove(at: idx)
            file.revision += 1
            try writeFile(file)
            return removed
        }
    }

    @discardableResult
    public func updateIfRevision(
        _ instance: InstanceDefinition,
        expectedRevision: Int
    ) throws -> InstanceRegistryFile {
        try instance.validate()
        return try FileLock.withLock(at: paths.registryLockURL) {
            var file = try loadFile()
            guard file.revision == expectedRevision else {
                throw PiplyError(
                    code: .requestConflict,
                    message: "Registry changed concurrently (expected rev \(expectedRevision), got \(file.revision))."
                )
            }
            guard let idx = file.instances.firstIndex(where: { $0.id == instance.id }) else {
                throw PiplyError(code: .notFound, message: "Instance '\(instance.id)' no longer exists.")
            }
            var updated = instance
            updated.stampRowIdentity(preserving: file.instances[idx])
            let others = file.instances.filter { $0.id != instance.id }
            try checkEndpointCollisions(candidate: updated, existing: others)
            file.instances[idx] = updated
            file.instances.sort { $0.id < $1.id }
            file.revision += 1
            try writeFile(file)
            return file
        }
    }

    func withRegistryTransaction<T>(
        _ body: (inout InstanceRegistryFile, (InstanceRegistryFile) throws -> Void) throws -> T
    ) throws -> T {
        try FileLock.withLock(at: paths.registryLockURL) {
            var file = try loadFile()
            return try body(&file) { updated in
                try validateRegistryIntegrity(updated.instances)
                try writeFile(updated)
            }
        }
    }

    /// Single-pass O(N) integrity validation for duplicate IDs and cross-role endpoint collisions.
    private func validateRegistryIntegrity(_ instances: [InstanceDefinition]) throws {
        var seenIds: Set<String> = []
        seenIds.reserveCapacity(instances.count)
        var tcpOwners: [Int: String] = [:]
        var unixOwners: [String: String] = [:]
        for inst in instances {
            try inst.validate()
            if !seenIds.insert(inst.id).inserted {
                throw PiplyError(code: .corruptData, message: "Duplicate instance ID '\(inst.id)' in instances.json.")
            }
            for port in occupiedTCPPorts(for: inst).sorted() {
                if let owner = tcpOwners[port] {
                    throw PiplyError(
                        code: .portConflict,
                        message: "TCP port \(port) is already assigned to instance '\(owner)'."
                    )
                }
                tcpOwners[port] = inst.id
            }
            if let unix = unixControlPath(for: inst) {
                if let owner = unixOwners[unix] {
                    throw PiplyError(
                        code: .portConflict,
                        message: "Control Unix socket '\(unix)' is already assigned to '\(owner)'."
                    )
                }
                unixOwners[unix] = inst.id
            }
        }
    }

    /// Checks cross-role TCP port collisions and Unix socket collisions across all distinct instances.
    private func checkEndpointCollisions(
        candidate: InstanceDefinition,
        existing: [InstanceDefinition]
    ) throws {
        let candidateTCPPorts = occupiedTCPPorts(for: candidate)
        let candidateUnix = unixControlPath(for: candidate)
        for other in existing {
            let otherPorts = occupiedTCPPorts(for: other)
            let overlap = candidateTCPPorts.intersection(otherPorts)
            if let port = overlap.min() {
                throw PiplyError(
                    code: .portConflict,
                    message: "TCP port \(port) is already assigned to instance '\(other.id)'."
                )
            }
            if let candidateUnix, candidateUnix == unixControlPath(for: other) {
                throw PiplyError(
                    code: .portConflict,
                    message: "Control Unix socket '\(candidateUnix)' is already assigned to '\(other.id)'."
                )
            }
        }
    }

    private func occupiedTCPPorts(for inst: InstanceDefinition) -> Set<Int> {
        var ports: Set<Int> = [inst.socksEndpoint.port]
        if let metrics = inst.metricsEndpoint {
            ports.insert(metrics.port)
        }
        if case let .loopbackTCP(ctrl) = inst.controlEndpoint {
            ports.insert(ctrl.port)
        }
        return ports
    }

    private func unixControlPath(for inst: InstanceDefinition) -> String? {
        if case let .unixSocket(path) = inst.controlEndpoint {
            return path
        }
        return nil
    }

    private func writeFile(_ file: InstanceRegistryFile) throws {
        try OwnerWriteLease.run(writeLease) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(file)
            try AtomicFileWriter.writePrivate(data, to: paths.instancesFileURL)
        }
    }
}

public struct TrustStore: Sendable {
    public let paths: ConfigPaths
    public let writeLease: OwnerWriteLease?

    public init(paths: ConfigPaths, writeLease: OwnerWriteLease? = nil) {
        self.paths = paths
        self.writeLease = writeLease
    }

    public func load() throws -> TrustRegistryFile {
        guard FileManager.default.fileExists(atPath: paths.trustFileURL.path) else {
            return TrustRegistryFile()
        }
        let data = try Data(contentsOf: paths.trustFileURL)
        if let probe = try? JSONDecoder().decode(SchemaProbe.self, from: data),
           probe.schemaVersion > TrustRegistryFile.supportedSchemaVersion {
            throw PiplyError(
                code: .unsupportedSchemaVersion,
                message: "trust.json schemaVersion \(probe.schemaVersion) exceeds supported version."
            )
        }
        do {
            return try JSONDecoder().decode(TrustRegistryFile.self, from: data)
        } catch {
            let backup = CorruptBackup.quarantine(fileURL: paths.trustFileURL, data: data)
            throw PiplyError(
                code: .corruptData,
                message: "Failed to parse trust.json: \(error.localizedDescription)",
                details: backup.map { ["backup": $0] }
            )
        }
    }

    public func saveEntry(_ entry: PluginTrustEntry) throws {
        try FileLock.withLock(at: paths.registryLockURL) {
            try OwnerWriteLease.run(writeLease) {
                var file = try load()
                file.entries[entry.pluginId] = entry
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(file)
                try AtomicFileWriter.writePrivate(data, to: paths.trustFileURL)
            }
        }
    }
}
