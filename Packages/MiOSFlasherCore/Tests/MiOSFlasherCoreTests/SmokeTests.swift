import XCTest
@testable import MiOSFlasherCore

final class SmokeTests: XCTestCase {
    func testHex() {
        XCTAssertEqual(Hex.decode("5aa5003e"), [0x5A, 0xA5, 0x00, 0x3E])
    }
}
