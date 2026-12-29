import ReaderCore
import TextEngine
import UIKit
import XCTest
@testable import TextView

final class TextPageFitterTests: XCTestCase {
    @MainActor
    func testSearchAnchorFollowsTextKitPaginationAndReturnsToTheSamePage() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let paragraph = String(repeating: "파도 소리를 들으며 오래된 지도를 따라 해변으로 걸어갔다.\r\n", count: 240)
        let text = "\u{feff}첫 등대\r\n" + paragraph + "둘째 등대 🌙\r\n" + paragraph + "끝 등대"
        let data = Data(text.utf8)
        try data.write(to: file)
        let session = TextSearchSession()
        let result = try await session.search(fileURL: file, query: "등대", encodingOverride: .utf8)
        XCTAssertEqual(result.matches.count, 3)
        let hit = try XCTUnwrap(result.matches.dropFirst().first)
        let anchor = hit.byteOffset
        let raw = data[Int(anchor)..<Int(hit.byteRange.upperBound)]
        XCTAssertEqual(String(decoding: raw, as: UTF8.self), "등대")

        @MainActor
        func paginate(width: CGFloat, height: CGFloat, scale: CGFloat) async throws -> TextPaginationIndex {
            let style = TextViewportStyle(
                settings: .init(), scale: scale, rightToLeft: false, paged: true,
                text: .black, tint: .blue, highlight: .yellow, paper: .white, landscape: width > height
            )
            let layout = TextPageTypesetting(style: style, vertical: false, pageSize: CGSize(width: width, height: height))
            let fingerprint = TextPaginationFingerprint(
                documentID: file.lastPathComponent, fileSize: UInt64(data.count), contentIdentity: "test",
                encodingID: "utf8", lineBreakMode: "preserve", typesetting: layout.key, osVersionSalt: "test"
            )
            return try await TextStreamingPaginator.paginate(
                fileURL: file, encoding: .utf8, reflow: .preserve, fingerprint: fingerprint,
                fitter: TextKitPageFitter(typesetting: layout), chunkSize: 4093
            )
        }

        let original = try await paginate(width: 350, height: 640, scale: 1)
        let enlarged = try await paginate(width: 280, height: 360, scale: 1.5)
        let restored = try await paginate(width: 350, height: 640, scale: 1)
        XCTAssertGreaterThan(enlarged.pageCount, original.pageCount)
        XCTAssertEqual(restored.pages, original.pages)
        for index in [original, enlarged, restored] {
            XCTAssertTrue(index.isComplete)
            let page = try XCTUnwrap(index.page(forByteOffset: anchor))
            XCTAssertTrue((page.startByteOffset..<page.endByteOffset).contains(anchor))
            let leading = SpreadPaging.leadingPage(showing: page.pageIndex, pagesPerScreen: 2, pairing: 0)
            let spread = ReaderPageReadout(index: leading, count: index.pageCount, isExact: true, pagesPerScreen: 2)
            XCTAssertTrue(spread.shows(page.pageIndex))
            XCTAssertLessThan(spread.lastIndex, index.pageCount)
        }
        let repeatSearch = try await session.search(fileURL: file, query: "등대", encodingOverride: .utf8)
        XCTAssertEqual(repeatSearch, result)
    }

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
