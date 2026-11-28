import DesignSystem
import XCTest

final class ThemeContrastTests: XCTestCase {
    func testBadgeUsesUnroundedWCAGBodyTextContrast() {
        let pass = ReaderPaletteMath.evaluateTextContrast(background: 0xFFFFFF, text: 0x767676)
        let fail = ReaderPaletteMath.evaluateTextContrast(background: 0xFFFFFF, text: 0x777777)
        XCTAssertEqual(pass.ratio, 4.54, accuracy: 0.01)
        XCTAssertEqual(fail.ratio, 4.48, accuracy: 0.01)
        XCTAssertTrue(pass.meetsAA)
        XCTAssertFalse(fail.meetsAA)

        // This pair rounds to 4.50 at two decimals but does not meet AA.
        let justBelow = ReaderPaletteMath.evaluateTextContrast(background: 0xFFFFFF, text: 0x647C72)
        XCTAssertEqual(justBelow.ratio, 4.5, accuracy: 0.005)
        XCTAssertFalse(justBelow.meetsAA)
    }
}
