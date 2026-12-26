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
