import PiplyCore
import XCTest

final class BootstrapIntegrationTests: XCTestCase {
    func testVersionPresent() {
        XCTAssertFalse(PiplyVersion.current.isEmpty)
    }
}
