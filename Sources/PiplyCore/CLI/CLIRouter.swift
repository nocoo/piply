import Darwin
import Foundation

public enum CLIRouter {
    public static func runMain(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int32 {
        let result = execute(arguments: arguments, environment: environment) { line in
            FileHandle.standardOutput.write(Data((line + "\n").utf8))
        }
        if !result.stdout.isEmpty {
            FileHandle.standardOutput.write(Data(result.stdout.utf8))
        }
        if !result.stderr.isEmpty {
            FileHandle.standardError.write(Data(result.stderr.utf8))
        }
        return result.exitCode
    }

    public static func execute(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isOwnerServer: Bool = false,
        ownerContext: CLIContext? = nil,
        onStreamLine: (@Sendable (String) -> Void)? = nil
    ) -> CLIExecutionResult {
        let parsed: ParsedCLIArgs
        do {
            parsed = try CLIArgParser.parse(arguments)
        } catch let err as PiplyError {
            return CLIFormatter.errorResult(command: "cli", error: err, jsonOutput: arguments.contains("--json"))
        } catch {
            let err = PiplyError(code: .runtimeError, message: "\(error)")
            return CLIFormatter.errorResult(command: "cli", error: err, jsonOutput: arguments.contains("--json"))
        }

        if let fast = handleFastLocalFlags(parsed: parsed) {
            return fast
        }
        guard let cmd = parsed.positionals.first else {
            return CLIExecutionResult(exitCode: 0, stdout: usageText)
        }

        do {
            if let ownerContext {
                try verifyOwnerConfigDirMatch(parsed: parsed, ownerPaths: ownerContext.paths)
                return try dispatchCommand(ctx: ownerContext, command: cmd, parsed: parsed)
            }
            let paths = try ConfigPaths.resolve(explicitRoot: parsed.configDir, env: environment)
            if !isOwnerServer, shouldTryOnlineSocket(command: cmd, parsed: parsed) {
                if let remote = try tryForwardToOnlineOwner(
                    paths: paths,
                    arguments: arguments,
                    parsed: parsed,
                    command: cmd
                ) {
                    return remote
                }
            }
            return try executeLocally(
                paths: paths,
                command: cmd,
                parsed: parsed,
                isOwnerServer: isOwnerServer,
                onStreamLine: onStreamLine
            )
        } catch let err as PiplyError {
            return CLIFormatter.errorResult(command: cmd, error: err, jsonOutput: parsed.jsonOutput)
        } catch {
            let err = PiplyError(code: .runtimeError, message: "\(error)")
            return CLIFormatter.errorResult(command: cmd, error: err, jsonOutput: parsed.jsonOutput)
        }
    }
}

private extension CLIRouter {
    static let usageText = """
    piply \(PiplyVersion.current) - Local/LAN SOCKS5 Endpoint Manager

    Usage:
      piply <command> [options] [--json] [--config-dir <path>]

    Commands:
      status | ls | inspect <id> [--raw] | start <id|--all> | stop <id|--all>
      restart <id|--all> [--wait-probe] | check <id|--all> | probe <id|--all>
      add | set <id> | rm <id> --yes | logs <id> [--tail 50 | -n 100] [-f]
      exits <id> | switch <id> <exit> [--yes] | flows <id> | cut-flows <id> --name <pat> --yes
      probe-targets <id> | plugin list|show|validate|trust|doctor | config show|get|set|path
      doctor | request-status <id> | --version | --skill | --help
    """

    static func handleFastLocalFlags(parsed: ParsedCLIArgs) -> CLIExecutionResult? {
        if parsed.showVersion {
            if parsed.jsonOutput {
                return CLIFormatter.successJSON(command: "version", data: ["version": PiplyVersion.current])
            }
            return CLIExecutionResult(exitCode: 0, stdout: "piply \(PiplyVersion.current)\n")
        }
        if parsed.showSkill {
            return CLIExecutionResult(exitCode: 0, stdout: EmbeddedSkill.markdown + "\n")
        }
        if parsed.showHelp {
            return CLIExecutionResult(exitCode: 0, stdout: usageText)
        }
        return nil
    }

    static func verifyOwnerConfigDirMatch(parsed: ParsedCLIArgs, ownerPaths: ConfigPaths) throws {
        guard let requestedDir = parsed.configDir else { return }
        let reqCanonical = URL(fileURLWithPath: (requestedDir as NSString).expandingTildeInPath)
            .standardizedFileURL.resolvingSymlinksInPath().path
        let ownerCanonical = ownerPaths.rootURL.standardizedFileURL.resolvingSymlinksInPath().path
        guard reqCanonical == ownerCanonical else {
            throw PiplyError(
                code: .requestConflict,
                message: "Requested config root '\(reqCanonical)' does not match online owner root '\(ownerCanonical)'."
            )
        }
    }

    static func shouldTryOnlineSocket(command: String, parsed: ParsedCLIArgs) -> Bool {
        if command == "request-status" || command == "doctor" {
            return false
        }
        if command == "logs" && (parsed.hasFlag("-f") || parsed.hasFlag("--follow")) {
            return false
        }
        if command == "plugin" {
            let sub = parsed.positionals.count > 1 ? parsed.positionals[1] : ""
            return sub == "trust"
        }
        if command == "config" {
            let sub = parsed.positionals.count > 1 ? parsed.positionals[1] : ""
            return sub == "set"
        }
        return true
    }

    /// Strips the parsed command token and routing flags (--config-dir, --request-id) by exact index (P1-06/P2-14).
    static func tryForwardToOnlineOwner(
        paths: ConfigPaths,
        arguments: [String],
        parsed: ParsedCLIArgs,
        command: String
    ) throws -> CLIExecutionResult? {
        guard FileManager.default.fileExists(atPath: paths.socketURL.path) else {
            return nil
        }
        let reqId = parsed.requestId ?? UUID().uuidString.lowercased()
        var forwardedArgs: [String] = []
        for (idx, token) in arguments.enumerated() {
            if idx == parsed.commandTokenIndex || parsed.routingTokenIndices.contains(idx) {
                continue
            }
            forwardedArgs.append(token)
        }
        let req = ControlRPCRequest(
            requestId: reqId,
            command: command,
            arguments: forwardedArgs,
            explicitRequestId: parsed.requestId != nil
        )
        do {
            let longOp = command == "restart" || command == "probe" || command == "check"
            let rpcTimeoutSec: Double = longOp ? 45.0 : 15.0
            let resp = try ControlSocketClient().send(
                request: req,
                socketURL: paths.socketURL,
                timeoutSec: rpcTimeoutSec
            )
            if resp.status == .pending {
                let err = PiplyError(
                    code: .indeterminate,
                    message: "Request '\(reqId)' is still pending on online owner; inspect with request-status."
                )
                return CLIFormatter.errorResult(command: command, error: err, jsonOutput: parsed.jsonOutput)
            }
            return CLIExecutionResult(exitCode: resp.exitCode, stdout: resp.stdout, stderr: resp.stderr)
        } catch let failure as ControlSocketSendFailure {
            switch failure {
            case .unavailable:
                return nil
            case let .indeterminate(msg):
                throw PiplyError(
                    code: .indeterminate,
                    message: "Request '\(reqId)' state is indeterminate (\(msg)); inspect before retrying."
                )
            }
        }
    }

    static func requiresOwnerLock(command: String, parsed: ParsedCLIArgs) -> Bool {
        CLICommandClassifier.isMutating(command: command, parsed: parsed)
    }

    static func executeLocally(
        paths: ConfigPaths,
        command: String,
        parsed: ParsedCLIArgs,
        isOwnerServer: Bool,
        onStreamLine: (@Sendable (String) -> Void)? = nil
    ) throws -> CLIExecutionResult {
        var heldLock: FileLock?
        if !isOwnerServer && requiresOwnerLock(command: command, parsed: parsed) {
            heldLock = try acquireOfflineOwnerLock(paths: paths)
        }
        defer { heldLock?.release() }
        let ctx = CLIContext(paths: paths, ownerTag: isOwnerServer ? "app" : "cli", onStreamLine: onStreamLine)
        return try dispatchCommand(ctx: ctx, command: command, parsed: parsed)
    }

    static func acquireOfflineOwnerLock(paths: ConfigPaths) throws -> FileLock {
        let deadline = Date().addingTimeInterval(0.3)
        while true {
            if let lock = try FileLock.acquire(at: paths.ownerLockURL, nonBlocking: true) {
                return lock
            }
            if Date() >= deadline {
                throw PiplyError(
                    code: .runtimeError,
                    message: "Piply owner lock is currently held by an active app session; retry shortly."
                )
            }
            Thread.sleep(forTimeInterval: 0.03)
        }
    }

    typealias CommandHandler = @Sendable (CLIContext, ParsedCLIArgs) throws -> CLIExecutionResult

    static let commandTable: [String: CommandHandler] = [
        "ls": CLICommands.listInstances,
        "status": CLICommands.listInstances,
        "inspect": CLICommands.inspectInstance,
        "start": CLICommands.startInstances,
        "stop": CLICommands.stopInstances,
        "restart": CLICommands.restartInstance,
        "add": CLICommands.addInstance,
        "set": CLICommands.setInstance,
        "rm": CLICommands.removeInstance,
        "probe": CLICommands.probeInstances,
        "check": CLICommands.probeInstances,
        "logs": CLICommands.readLogs,
        "exits": CLICapabilityCommands.listExits,
        "switch": CLICapabilityCommands.switchExit,
        "flows": CLICapabilityCommands.listFlows,
        "cut-flows": CLICapabilityCommands.cutFlows,
        "probe-targets": CLICapabilityCommands.probeTargets,
        "plugin": CLICapabilityCommands.handlePlugin,
        "config": CLICapabilityCommands.handleConfig,
        "doctor": CLICapabilityCommands.runDoctor,
        "request-status": CLICapabilityCommands.queryRequestStatus
    ]

    struct CommandGrammar {
        let valueFlags: Set<String>
        let boolFlags: Set<String>
        let minPos: Int
        let maxPos: Int?
    }

    static let commandGrammars: [String: CommandGrammar] = [
        "ls": CommandGrammar(valueFlags: [], boolFlags: [], minPos: 1, maxPos: 1),
        "status": CommandGrammar(valueFlags: [], boolFlags: [], minPos: 1, maxPos: 1),
        "inspect": CommandGrammar(valueFlags: [], boolFlags: ["--raw"], minPos: 2, maxPos: 2),
        "start": CommandGrammar(valueFlags: [], boolFlags: ["--all"], minPos: 1, maxPos: 2),
        "stop": CommandGrammar(valueFlags: ["--timeout"], boolFlags: ["--all"], minPos: 1, maxPos: 2),
        "restart": CommandGrammar(
            valueFlags: ["--timeout"],
            boolFlags: ["--all", "--wait-probe"],
            minPos: 1,
            maxPos: 2
        ),
        "add": CommandGrammar(
            valueFlags: [
                "--id", "--plugin", "--config-mode", "--name", "--config-file",
                "--var", "--arg", "--socks", "--metrics", "--control", "--bind-policy", "--executable",
                "--health-target", "--health-http-path", "--health-interval", "--health-timeout", "--health-failures"
            ],
            boolFlags: ["--auto-start"],
            minPos: 1,
            maxPos: 1
        ),
        "set": CommandGrammar(
            valueFlags: [
                "--name", "--socks", "--metrics", "--control", "--bind-policy", "--executable",
                "--health-target", "--health-http-path", "--health-interval", "--health-timeout", "--health-failures"
            ],
            boolFlags: ["--auto-start", "--disable-health-check"],
            minPos: 2,
            maxPos: 2
        ),
        "rm": CommandGrammar(valueFlags: [], boolFlags: ["--yes"], minPos: 2, maxPos: 2),
        "probe": CommandGrammar(
            valueFlags: ["--timeout", "--connect-target", "--http-path", "--echo-target"],
            boolFlags: ["--all"],
            minPos: 1,
            maxPos: 2
        ),
        "check": CommandGrammar(
            valueFlags: ["--timeout", "--connect-target", "--http-path", "--echo-target"],
            boolFlags: ["--all"],
            minPos: 1,
            maxPos: 2
        ),
        "logs": CommandGrammar(
            valueFlags: ["-n", "--lines", "--tail", "--max-events", "--timeout"],
            boolFlags: ["-f", "--follow"],
            minPos: 2,
            maxPos: 2
        ),
        "exits": CommandGrammar(valueFlags: [], boolFlags: [], minPos: 2, maxPos: 2),
        "switch": CommandGrammar(valueFlags: [], boolFlags: ["--yes"], minPos: 3, maxPos: 3),
        "flows": CommandGrammar(valueFlags: [], boolFlags: [], minPos: 2, maxPos: 2),
        "cut-flows": CommandGrammar(valueFlags: ["--name"], boolFlags: ["--yes"], minPos: 2, maxPos: 2),
        "probe-targets": CommandGrammar(valueFlags: [], boolFlags: [], minPos: 2, maxPos: 2),
        "doctor": CommandGrammar(valueFlags: [], boolFlags: [], minPos: 1, maxPos: 1),
        "request-status": CommandGrammar(valueFlags: [], boolFlags: [], minPos: 2, maxPos: 2)
    ]

    static func dispatchCommand(
        ctx: CLIContext,
        command: String,
        parsed: ParsedCLIArgs
    ) throws -> CLIExecutionResult {
        guard let handler = commandTable[command] else {
            throw PiplyError(code: .invalidArgs, message: "Unknown command '\(command)'.")
        }
        if let grammar = commandGrammars[command] {
            try parsed.validateGrammar(
                allowedValueFlags: grammar.valueFlags,
                allowedBoolFlags: grammar.boolFlags,
                minPositionals: grammar.minPos,
                maxPositionals: grammar.maxPos
            )
        }
        return try handler(ctx, parsed)
    }
}
