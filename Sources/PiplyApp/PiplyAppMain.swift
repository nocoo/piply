import Darwin
import Foundation
import PiplyCore

@main
struct PiplyAppMain {
    static func main() {
        let env = ProcessInfo.processInfo.environment
        if env["PIPLY_CLI_DISPATCH"] == "1" {
            unsetenv("PIPLY_CLI_DISPATCH")
            Darwin.exit(0)
        }
        print("piply \(PiplyVersion.current)")
    }
}
