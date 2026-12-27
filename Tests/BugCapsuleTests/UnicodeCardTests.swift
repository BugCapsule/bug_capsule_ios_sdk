import XCTest
@testable import BugCapsule

final class UnicodeCardTests: XCTestCase {
    func testMixedDigitSpans() {
        for card in ["𝟒" + String(repeating: "𝟏", count: 15), "𝟒𝟏𝟏𝟏 1111 1111 1111", "٤١١١ 𝟏𝟏𝟏𝟏 1111 1111"] {
            XCTAssertEqual(EaPrivacy.cardSpans("🛍 " + card + " ok"), [3..<(3 + card.utf16.count)])
        }
        XCTAssertTrue(EaPrivacy.cardSpans("𝟒" + String(repeating: "𝟏", count: 14) + "𝟐").isEmpty)
    }
}
