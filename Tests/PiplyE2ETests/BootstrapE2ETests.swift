import PiplyCore
import XCTest

final class BootstrapE2ETests: XCTestCase {
    func testVersionPresent() {
        XCTAssertFalse(PiplyVersion.current.isEmpty)
    }
}
