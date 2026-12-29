import Foundation
import XCTest
@testable import TextView

final class ShelfGridTests: XCTestCase {
    func testVisibleWindowDrivesColumnCount() {
        // Subtract the two 20-point margins used in LibraryRows.
        for (window, normal, enlarged) in [(320, 2, 1), (390, 3, 1), (430, 3, 2), (768, 5, 4), (1024, 6, 5)] {
            let width = CGFloat(window - 40)
            XCTAssertEqual(ShelfGrid(in: width, accessibility: false).columns.count, normal)
            XCTAssertEqual(ShelfGrid(in: width, accessibility: true).columns.count, enlarged)
        }
    }

    func testSplitViewResizingKeepsCoversWithinTheAvailableWidth() {
        for width in stride(from: CGFloat.zero, through: 1440, by: 0.5) {
            for enlarged in [false, true] {
                let grid = ShelfGrid(in: width, accessibility: enlarged)
                let count = CGFloat(grid.columns.count)
                let used = grid.coverWidth * count + (count - 1) * 14
                XCTAssertFalse(grid.columns.isEmpty)
                XCTAssertTrue((0...220).contains(grid.coverWidth))
                XCTAssertLessThanOrEqual(used, width + 0.0001)
                if count > 1 { XCTAssertGreaterThanOrEqual(grid.coverWidth, enlarged ? 170 : 102) }
            }
        }
        for width in [CGFloat.nan, -.infinity, .infinity, -1] {
            let grid = ShelfGrid(in: width, accessibility: false)
            XCTAssertEqual(grid.coverWidth, 0)
            XCTAssertEqual(grid.columns.count, 1)
        }
    }
}
