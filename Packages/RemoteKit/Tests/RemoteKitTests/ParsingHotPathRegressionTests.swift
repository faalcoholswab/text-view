import Foundation
import XCTest
@testable import RemoteKit

final class ParsingHotPathRegressionTests: XCTestCase {
    private struct Generator {
        var state: UInt64

        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    func testCanonicalIMFDatesAgreeWithDateFormatterEvenWithAWrongWeekday() {
        let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        var generator = Generator(state: 3)
        for _ in 0..<4_000 {
            let text = String(
                format: "%@, %02d %@ %04d %02d:%02d:%02d GMT", weekdays[generator.next(7)], 1 + generator.next(28),
                months[generator.next(12)], 1970 + generator.next(300), generator.next(24), generator.next(60),
                generator.next(60)
            )
            XCTAssertEqual(HTTPDateParser.canonicalIMFDate(text), formatter.date(from: text), text)
            XCTAssertEqual(HTTPDateParser().date(from: text), formatter.date(from: text), text)
        }
        XCTAssertEqual(HTTPDateParser.canonicalIMFDate("Thu, 01 Jan 1970 00:00:00 GMT"), Date(timeIntervalSince1970: 0))
        XCTAssertEqual(HTTPDateParser.canonicalIMFDate("Thu, 29 Feb 2024 23:59:59 GMT"),
                       formatter.date(from: "Thu, 29 Feb 2024 23:59:59 GMT"))
    }

    func testNonCanonicalDatesFallBackToDateFormatter() {
        for text in [
            "mon, 01 Jan 2024 00:00:00 GMT", "Mon, 01 Jan 1969 00:00:00 GMT", "Mon, 29 Feb 2023 00:00:00 GMT",
            "Mon, 01 Jan 2024 24:00:00 GMT", "Mon, 01 Jan 2024 00:00:60 GMT", "Mon, 1 Jan 2024 00:00:00 GMT",
            "Mon, 01 jan 2024 00:00:00 GMT", "Mon, 01 Jan 2024 00:00:00 UTC", "Mon, 31 Apr 2024 00:00:00 GMT",
            "Xyz, 01 Jan 2024 00:00:00 GMT", "",
        ] {
            XCTAssertNil(HTTPDateParser.canonicalIMFDate(text), text)
            XCTAssertEqual(HTTPDateParser().date(from: text), formatter.date(from: text), text)
        }
    }

    func testPrintablePercentDecodingAgreesWithFoundation() {
        var generator = Generator(state: 11)
        let pieces = ["책", "소설", "a", "Z", " ", "%", "+", "~", "-", ".", "é", "😀", "\u{FEFF}", "\u{0}", "\n", "/x"]
        for _ in 0..<4_000 {
            let name = (0..<(1 + generator.next(8))).map { _ in pieces[generator.next(pieces.count)] }.joined()
            let encoded = generator.next(4) == 0 ? name : name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!
            for raw in encoded.split(separator: "/", omittingEmptySubsequences: true) {
                if let fast = RemotePath.printableDecoding(raw) {
                    XCTAssertEqual(Array(fast.utf8), raw.removingPercentEncoding.map { Array($0.utf8) }, String(raw))
                }
            }
            XCTAssertEqual(RemotePath.segments(percentEncodedPath: encoded),
                           referenceSegments(encoded), encoded)
        }
        for raw in ["%", "%4", "%zz", "a%2", "%FF", "%EF%BB%BFx", "%00", "%7F"] {
            XCTAssertNil(RemotePath.printableDecoding(raw[...]), raw)
        }
        XCTAssertEqual(RemotePath.printableDecoding("%EC%B1%85%20a"[...]), "책 a")
    }

    private func referenceSegments(_ path: String) -> [String]? {
        var result: [String] = []
        for raw in path.split(separator: "/", omittingEmptySubsequences: true) {
            guard let decoded = raw.removingPercentEncoding, RemotePath.isSafeName(decoded) else { return nil }
            result.append(decoded)
        }
        return result
    }

    func testTrimmingAndWhitespaceFastPathsAgreeWithFoundation() {
        let samples = [
            "", " ", "a", " a ", "\ta\n", "abc", "a b", "\u{00A0}a", "a\u{2028}", "\u{3000}책\u{3000}", "a\u{301}",
            "\r\nx\r\n", "x\u{85}", "\u{FEFF}x", "책", "\u{0B}a\u{0C}",
        ]
        for text in samples {
            XCTAssertEqual(RemoteText.trimmed(text), text.trimmingCharacters(in: .whitespacesAndNewlines), text)
            XCTAssertEqual(RemoteText.trimmed(text[...]), text.trimmingCharacters(in: .whitespacesAndNewlines), text)
        }
        let characters: [Character] = (0..<128).map { Character(Unicode.Scalar(UInt8($0))) }
            + ["\r\n", "\u{85}", "\u{A0}", "\u{2028}", "\u{3000}", " \u{301}", "책", "é"]
        for character in characters {
            XCTAssertEqual(RemoteText.isWhitespace(character), character.isWhitespace, "\(character.unicodeScalars.map(\.value))")
        }
    }
}
