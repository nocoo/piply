import Darwin
import Foundation
import PiplyCore

let code = CLIRouter.runMain(arguments: Array(CommandLine.arguments.dropFirst()))
Darwin.exit(code)
