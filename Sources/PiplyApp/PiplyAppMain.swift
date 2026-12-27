import AppKit
import Darwin
import Foundation
import PiplyCore

@main
struct PiplyAppMain {
    static func main() {
        let env = ProcessInfo.processInfo.environment
        let args = Array(CommandLine.arguments.dropFirst())
        if env["PIPLY_CLI_DISPATCH"] == "1" {
            unsetenv("PIPLY_CLI_DISPATCH")
            var childEnv = env
            childEnv.removeValue(forKey: "PIPLY_CLI_DISPATCH")
            let code = CLIRouter.runMain(arguments: args, environment: childEnv)
            Darwin.exit(code)
        }
        if env["PIPLY_TEST_MODE"] == "1" && args.contains("--headless-owner") {
            let code = runHeadlessOwner(arguments: args, environment: env)
            Darwin.exit(code)
        }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            app.run()
        }
    }

    private static func runHeadlessOwner(arguments: [String], environment: [String: String]) -> Int32 {
        do {
            let parsed = try CLIArgParser.parse(arguments)
            let paths = try ConfigPaths.resolve(explicitRoot: parsed.configDir, env: environment)
            try paths.ensureDirectories()
            guard let ownerLock = try FileLock.acquire(at: paths.ownerLockURL, nonBlocking: true) else {
                FileHandle.standardError.write(Data("owner.lock already held\n".utf8))
                return 1
            }
            defer { ownerLock.release() }

            let supervisor = InstanceSupervisor(paths: paths, ownerTag: "app")
            try supervisor.reconcileOnStartup()
            let server = try ControlSocketServer(socketURL: paths.socketURL) { req in
                let res = CLIRouter.execute(
                    arguments: [req.command] + req.arguments,
                    environment: environment,
                    isOwnerServer: true
                )
                return ControlRPCResponse(
                    requestId: req.requestId,
                    exitCode: res.exitCode,
                    stdout: res.stdout,
                    stderr: res.stderr,
                    status: .completed
                )
            }
            try server.start()
            defer { server.stop() }

            signal(SIGTERM, SIG_IGN)
            signal(SIGINT, SIG_IGN)
            let stopSem = DispatchSemaphore(value: 0)
            let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            termSrc.setEventHandler { stopSem.signal() }
            termSrc.resume()
            let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            intSrc.setEventHandler { stopSem.signal() }
            intSrc.resume()

            FileHandle.standardOutput.write(Data("READY\n".utf8))
            stopSem.wait()
            termSrc.cancel()
            intSrc.cancel()

            let policy = (try? ConfigStore(paths: paths).load().quitPolicy) ?? .stop
            supervisor.shutdownAll(policy: policy)
            return 0
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            return 1
        }
    }
}
