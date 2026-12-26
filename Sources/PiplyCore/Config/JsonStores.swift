import Foundation

private struct SchemaProbe: Decodable {
    let schemaVersion: Int
}

private enum CorruptBackup {
    static func quarantine(fileURL: URL) -> String? {
        let stamp = Int(Date().timeIntervalSince1970)
        let backupName = "\(fileURL.lastPathComponent).corrupt-\(stamp)-\(UUID().uuidString.prefix(6))"
        let backupURL = fileURL.deletingLastPathComponent().appendingPathComponent(backupName)
        do {
            try FileManager.default.copyItem(at: fileURL, to: backupURL)
            _ = chmod(backupURL.path, 0o600)
            return backupURL.path
        } catch {
            return nil
        }
    }
}

public struct ConfigStore: Sendable {
    public let paths: ConfigPaths

    public init(paths: ConfigPaths) {
        self.paths = paths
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
            let backup = CorruptBackup.quarantine(fileURL: paths.configFileURL)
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
}

public struct InstanceStore: Sendable {
    public let paths: ConfigPaths

    public init(paths: ConfigPaths) {
        self.paths = paths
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
            return try JSONDecoder().decode(InstanceRegistryFile.self, from: data)
        } catch {
            let backup = CorruptBackup.quarantine(fileURL: paths.instancesFileURL)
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

    public func upsert(_ instance: InstanceDefinition) throws {
        try instance.validate()
        try FileLock.withLock(at: paths.registryLockURL) {
            var file = try loadFile()
            let others = file.instances.filter { $0.id != instance.id }
            try checkEndpointCollisions(candidate: instance, existing: others)
            if let idx = file.instances.firstIndex(where: { $0.id == instance.id }) {
                file.instances[idx] = instance
            } else {
                file.instances.append(instance)
            }
            file.instances.sort { $0.id < $1.id }
            file.revision += 1
            try writeFile(file)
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

    public func setDesiredState(id: String, state: DesiredState) throws {
        try FileLock.withLock(at: paths.registryLockURL) {
            var file = try loadFile()
            guard let idx = file.instances.firstIndex(where: { $0.id == id }) else {
                throw PiplyError(code: .notFound, message: "Instance '\(id)' not found.")
            }
            file.instances[idx].desiredState = state
            file.revision += 1
            try writeFile(file)
        }
    }

    private func checkEndpointCollisions(
        candidate: InstanceDefinition,
        existing: [InstanceDefinition]
    ) throws {
        for other in existing {
            if other.socksEndpoint.port == candidate.socksEndpoint.port {
                throw PiplyError(
                    code: .portConflict,
                    message: "SOCKS port \(candidate.socksEndpoint.port) is already assigned to '\(other.id)'."
                )
            }
            if let metrics = candidate.metricsEndpoint, other.metricsEndpoint?.port == metrics.port {
                throw PiplyError(
                    code: .portConflict,
                    message: "Metrics port \(metrics.port) is already assigned to '\(other.id)'."
                )
            }
            if let ctrl = candidate.controlEndpoint, other.controlEndpoint == ctrl {
                throw PiplyError(
                    code: .portConflict,
                    message: "Control endpoint is already assigned to '\(other.id)'."
                )
            }
        }
    }

    private func writeFile(_ file: InstanceRegistryFile) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(file)
        try AtomicFileWriter.writePrivate(data, to: paths.instancesFileURL)
    }
}

public struct TrustStore: Sendable {
    public let paths: ConfigPaths

    public init(paths: ConfigPaths) {
        self.paths = paths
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
            let backup = CorruptBackup.quarantine(fileURL: paths.trustFileURL)
            throw PiplyError(
                code: .corruptData,
                message: "Failed to parse trust.json: \(error.localizedDescription)",
                details: backup.map { ["backup": $0] }
            )
        }
    }

    public func saveEntry(_ entry: PluginTrustEntry) throws {
        try FileLock.withLock(at: paths.registryLockURL) {
            var file = try load()
            file.entries[entry.pluginId] = entry
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(file)
            try AtomicFileWriter.writePrivate(data, to: paths.trustFileURL)
        }
    }
}
