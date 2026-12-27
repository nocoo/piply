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
            let ownerCtx = CLIContext(paths: paths, ownerTag: "app", supervisor: supervisor)
            let server = try makeHeadlessServer(paths: paths, ownerCtx: ownerCtx, environment: environment)
            try server.start()

            signal(SIGTERM, SIG_IGN)
            signal(SIGINT, SIG_IGN)
            let stopSem = DispatchSemaphore(value: 0)
            let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            termSrc.setEventHandler { stopSem.signal() }
            termSrc.resume()
            let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            intSrc.setEventHandler { stopSem.signal() }
            intSrc.resume()

            supervisor.startAutoStartInstances()
            FileHandle.standardOutput.write(Data("READY\n".utf8))
            stopSem.wait()
            termSrc.cancel()
            intSrc.cancel()

            shutdownHeadlessOwner(paths: paths, ownerCtx: ownerCtx, server: server, supervisor: supervisor)
            return 0
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            return 1
        }
    }

    private static func makeHeadlessServer(
        paths: ConfigPaths,
        ownerCtx: CLIContext,
        environment: [String: String]
    ) throws -> ControlSocketServer {
        try ControlSocketServer(socketURL: paths.socketURL) { req in
            let res = CLIRouter.execute(
                arguments: [req.command] + req.arguments,
                environment: environment,
                isOwnerServer: true,
                ownerContext: ownerCtx
            )
            return ControlRPCResponse(
                requestId: req.requestId,
                exitCode: res.exitCode,
                stdout: res.stdout,
                stderr: res.stderr,
                status: .completed
            )
        }
    }

    private static func shutdownHeadlessOwner(
        paths: ConfigPaths,
        ownerCtx: CLIContext,
        server: ControlSocketServer,
        supervisor: InstanceSupervisor
    ) {
        // Stop admission & drain in-flight RPCs BEFORE sweeping managed children (P1-08).
        _ = server.beginShutdownAndDrain(timeoutSec: 4.0)
        let policy = (try? ConfigStore(paths: paths).load().quitPolicy) ?? .stop
        supervisor.shutdownAll(policy: policy) { inst, state in
            guard let plugin = try? ownerCtx.registry.loadPlugin(id: inst.pluginId),
                  let opId = plugin.manifest.runtime.gracefulShutdown?.preferOperation,
                  let ident = state.identity else {
                return false
            }
            let res = try? ownerCtx.capabilityEngine.invoke(
                plugin: plugin,
                instance: inst,
                operationId: opId,
                policy: .explicitMutation,
                expectedIdentity: ident,
                pinnedState: state
            )
            return res?.outcome == .applied
        }
    }
}
