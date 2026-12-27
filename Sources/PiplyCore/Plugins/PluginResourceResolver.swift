import Darwin
import Foundation

public enum PluginResourceResolver {
    /// Strict resolution order (never falls back to current working directory):
    /// 1. Explicit test override (`PIPLY_TEST_PLUGINS_DIR` when `PIPLY_TEST_MODE=1`)
    /// 2. `.app` bundle `Contents/Resources/Plugins`
    /// 3. Sibling `Resources/Plugins` next to running executable (B1 staging)
    /// 4. SwiftPM `Bundle.module.resourceURL/Plugins`
    public static func resolveBuiltInPluginsDirectory(
        env: [String: String] = ProcessInfo.processInfo.environment,
        bundleURL: URL? = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL
    ) throws -> URL {
        if env["PIPLY_TEST_MODE"] == "1",
           let overridePath = env["PIPLY_TEST_PLUGINS_DIR"],
           !overridePath.isEmpty {
            let url = URL(fileURLWithPath: overridePath, isDirectory: true).standardizedFileURL
            if isDirectory(url) {
                return url
            }
            throw PiplyError(
                code: .notFound,
                message: "Injected PIPLY_TEST_PLUGINS_DIR does not exist: '\(url.path)'."
            )
        }

        if let bundleURL, bundleURL.pathExtension == "app" {
            let appPlugins = bundleURL
                .appendingPathComponent("Contents/Resources/Plugins", isDirectory: true)
                .standardizedFileURL
            if isDirectory(appPlugins) {
                return appPlugins
            }
        }

        if let executableURL {
            let canonicalExe = executableURL.standardizedFileURL.resolvingSymlinksInPath()
            let sibling = canonicalExe
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/Plugins", isDirectory: true)
                .standardizedFileURL
            if isDirectory(sibling) {
                return sibling
            }
        }

        if let resourceURL = Bundle.module.resourceURL {
            let spmPlugins = resourceURL.appendingPathComponent("Plugins", isDirectory: true).standardizedFileURL
            if isDirectory(spmPlugins) {
                return spmPlugins
            }
        }

        throw PiplyError(
            code: .notFound,
            message: "Unable to locate built-in Plugins directory in App bundle, sibling Resources, or Bundle.module."
        )
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}

/// Strictly allowlisted, read-only extractor for non-secret config preview fields declared in plugin manifests.
public enum ConfigPreviewExtractor {
    private static let maxPreviewBytes = 65_536
    private static let sensitiveKeyTokens = ["pass", "secret", "key", "token", "psk", "auth"]

    public static func extract(instance: InstanceDefinition, plugin: LoadedPlugin) -> [ConfigPreviewItem] {
        switch instance.configSource {
        case let .externalConfig(ext):
            return extractFromExternalFile(path: ext.path, plugin: plugin)
        case let .template(tpl):
            return extractFromKeyValues(tpl.variables)
        case let .none(args):
            return extractFromKeyValues(args)
        }
    }

    private static func extractFromExternalFile(path: String, plugin: LoadedPlugin) -> [ConfigPreviewItem] {
        guard let specs = plugin.manifest.runtime.configPreview, !specs.isEmpty else { return [] }
        guard (try? FileSecurity.validatePrivateRegularFile(at: URL(fileURLWithPath: path))) != nil else { return [] }
        guard let text = readBoundedUTF8(atPath: path) else { return [] }
        let redactor = LogRedactor(patterns: plugin.manifest.runtime.logRedactPatterns ?? [], signals: [])
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var items: [ConfigPreviewItem] = []
        for spec in specs {
            guard !isSensitiveKey(spec.key),
                  let regex = try? NSRegularExpression(pattern: spec.pattern, options: []),
                  let match = regex.firstMatch(in: text, options: [], range: fullRange),
                  match.numberOfRanges >= 2 else {
                continue
            }
            let capRange = match.range(at: 1)
            guard capRange.location != NSNotFound else { continue }
            let raw = nsText.substring(with: capRange).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty, !raw.contains("://"), !raw.contains("@") else { continue }
            let safe = redactor.redactAndSanitize(raw)
            guard !safe.isEmpty, !safe.contains("[REDACTED]") else { continue }
            items.append(ConfigPreviewItem(
                key: spec.key,
                label: spec.label,
                value: safe,
                isEndpoint: spec.isEndpoint == true
            ))
        }
        return items
    }

    private static func extractFromKeyValues(_ map: [String: String]) -> [ConfigPreviewItem] {
        map.keys.sorted().compactMap { key in
            guard !isSensitiveKey(key), let val = map[key], !val.isEmpty else { return nil }
            return ConfigPreviewItem(key: key, label: key, value: val, isEndpoint: key == "ssh_target")
        }
    }

    private static func isSensitiveKey(_ key: String) -> Bool {
        let low = key.lowercased()
        return sensitiveKeyTokens.contains { low.contains($0) }
    }

    private static func readBoundedUTF8(atPath path: String) -> String? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var buf = [UInt8](repeating: 0, count: maxPreviewBytes)
        let got = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard got > 0 else { return nil }
        return String(bytes: buf.prefix(got), encoding: .utf8)
    }
}
