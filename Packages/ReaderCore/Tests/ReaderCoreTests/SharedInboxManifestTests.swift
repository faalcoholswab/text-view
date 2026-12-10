import Foundation
import XCTest
@testable import ReaderCore

final class SharedInboxManifestTests: XCTestCase {
    func testFileManifestRoundTripsOriginalNameAndDate() throws {
        let original = try SharedInboxManifest(kind: .file, originalName: "나의 책.epub", stagedAt: Date(timeIntervalSince1970: 12345))
        XCTAssertEqual(try SharedInboxFormat.decode(SharedInboxFormat.encode(original)), original)
    }

    func testDecodeRejectsTraversingAndOverlongNames() throws {
        let valid = try SharedInboxManifest(kind: .file, originalName: "Public.txt")
        let data = try SharedInboxFormat.encode(valid)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for name in ["../secret.txt", "/absolute.txt", "folder\\secret.txt", "p\0.txt", String(repeating: "한", count: 90) + ".txt"] {
            json["originalName"] = name
            XCTAssertThrowsError(try JSONDecoder().decode(SharedInboxManifest.self, from: JSONSerialization.data(withJSONObject: json)))
        }
        XCTAssertThrowsError(try SharedInboxFormat.decode(Data(repeating: 32, count: SharedInboxFormat.maximumManifestBytes + 1)))
    }

    func testURLHandoffAcceptsOnlyBoundedHTTPURLsWithoutCredentials() throws {
        for value in ["file:///private/test", "javascript:alert(1)", "https://name:password@example.com", "https:///path",
                      "https://example.com/" + String(repeating: "a", count: 4_096)] {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertThrowsError(try SharedInboxManifest(kind: .webURL, originalName: "링크", url: url))
        }
        let url = try XCTUnwrap(URL(string: "https://example.com/page?a=1&b=2"))
        let original = try SharedInboxManifest(kind: .webURL, originalName: "<링크>", url: url)
        let decoded = try SharedInboxFormat.decode(SharedInboxFormat.encode(original))
        let html = String(decoding: try XCTUnwrap(decoded.webBookmarkHTML()), as: UTF8.self)
        XCTAssertTrue(html.contains("<title>&lt;링크&gt;</title>"))
        XCTAssertTrue(html.contains("href=\"https://example.com/page?a=1&amp;b=2\""))
    }

    func testUnsupportedFileCannotEnterInbox() {
        XCTAssertThrowsError(try SharedInboxManifest(kind: .file, originalName: "unknown.exe"))
    }

    func testOnlyAnExactHTTPBookmarkDocumentGetsAnExternalDestination() throws {
        let original = """
        <!doctype html><html lang="ko"><head><meta charset="utf-8"><title>&lt;링크&gt;</title></head>
        <body><h1>공유한 웹 링크</h1><p><a href="https://example.com/?a=1&amp;b=2">https://example.com/?a=1&amp;b=2</a></p></body></html>
        """
        let destination = try XCTUnwrap(URL(string: "https://example.com/?a=1&b=2"))
        XCTAssertEqual(SharedInboxManifest.webBookmarkURL(in: Data(original.utf8)), destination)
        XCTAssertNil(SharedInboxManifest.webBookmarkURL(in: Data((original + "<p>Extra chapter</p>").utf8)))
        let nonWeb = original.replacingOccurrences(of: "https://example.com/?a=1&amp;b=2", with: "file:///private/book")
        XCTAssertNil(SharedInboxManifest.webBookmarkURL(in: Data(nonWeb.utf8)))
        XCTAssertNil(SharedInboxManifest.webBookmarkURL(in: Data("<a href=\"https://example.com\">Ordinary book</a>".utf8)))
    }

    func testWebBookmarkTitleMayStartWithACombiningMark() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/book"))
        let item = try SharedInboxManifest(kind: .webURL, originalName: "\u{0301}제목", url: url)
        let data = try XCTUnwrap(item.webBookmarkHTML())
        XCTAssertEqual(SharedInboxManifest.webBookmarkURL(in: data), url)
    }

    func testSharedSlotIsRemovedOnlyOnSuccessOrPermanentRejection() {
        XCTAssertEqual(SharedInboxDisposition(sharedErrorCode: nil), .remove)
        XCTAssertEqual(SharedInboxDisposition(sharedErrorCode: .importFormatMismatch), .remove)
        for error in [ReaderErrorCode.importCouldNotCopy, .importRecoveryConflict, .importRequiresPro, .cancelled, .unknown] {
            XCTAssertEqual(SharedInboxDisposition(sharedErrorCode: error), .retainForRetry, error.rawValue)
        }
    }

    func testFailedOpenURLDeliveryRetainsSystemInboxCopyUnlessPermanentlyRejected() {
        for error in [ReaderErrorCode.importCouldNotCopy, .importInsufficientStorage, .libraryUnavailable, .importFailed,
                      .importRequiresPro, .cancelled, .unknown] {
            XCTAssertEqual(error.openURLInboxDisposition, .retainForRetry, error.rawValue)
        }
        for error in [ReaderErrorCode.importUnsupported, .importDamagedArchive] {
            XCTAssertEqual(error.openURLInboxDisposition, .remove, error.rawValue)
        }
    }

    func testRetryableFailuresRemainEligibleAcrossRestartsButParkAfterThreeFailures() {
        var budget = SharedInboxRetryBudget()
        for _ in 0..<3 {
            XCTAssertTrue(budget.canRetryAutomatically)
            budget.recordRetryableFailure()
            budget = SharedInboxRetryBudget(failures: budget.failures)
        }
        XCTAssertFalse(budget.canRetryAutomatically)
        budget.recordRetryableFailure()
        XCTAssertEqual(budget.failures, 3)
    }
}
