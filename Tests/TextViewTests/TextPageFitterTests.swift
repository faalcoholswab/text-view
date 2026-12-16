import ReaderCore
import UIKit
import XCTest
@testable import TextView

final class TextPageFitterTests: XCTestCase {
    @MainActor
    func testShortPageAfterLongPageHasNoLeftoverGlyphs() async throws {
        let style = TextViewportStyle(
            settings: .init(), scale: 1, rightToLeft: false, paged: true,
            text: .black, tint: .blue, highlight: .yellow, paper: .white, landscape: false
        )
        let layout = TextPageTypesetting(style: style, vertical: false, pageSize: CGSize(width: 240, height: 200))
        let fitter = TextKitPageFitter(typesetting: layout)
        let long = String(repeating: "A line of text\n", count: 100)
        let length = try fitter.pageLength(of: long, beginsParagraph: true)
        XCTAssertTrue((1..<long.utf16.count).contains(length))
        let short = "한글 🐾"
        XCTAssertEqual(try fitter.pageLength(of: short, beginsParagraph: false), short.utf16.count)
        XCTAssertEqual(try fitter.pageLength(of: long, beginsParagraph: true), length)
    }
}
