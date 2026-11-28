import Foundation
import XCTest
@testable import TransferKit

final class TransferHTTPParserTests: XCTestCase {
    func testAcceptsValidRequestSplitByteByByteWithBodyPrefix() throws {
        var parser = TransferHTTPRequestParser()
        let raw = "POST /api/upload?x=1 HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nX-Custom:  hello  \r\n\r\nABCDE"
        let bytes = Array(raw.utf8)

        var completedHead: TransferHTTPRequestHead?
        var bodyPrefix = Data()

        for (idx, byte) in bytes.enumerated() {
            let result = try parser.append(Data([byte]))
            switch result {
            case .needMoreData:
                break
            case .complete(let head, let prefix):
                completedHead = head
                bodyPrefix = prefix
                bodyPrefix.append(contentsOf: bytes[(idx + 1)...])
            }
            if completedHead != nil {
                break
            }
        }

        let head = try XCTUnwrap(completedHead)
        XCTAssertEqual(head.method, "POST")
        XCTAssertEqual(head.target, "/api/upload?x=1")
        XCTAssertEqual(head.path, "/api/upload")
        XCTAssertEqual(head.version, "HTTP/1.1")
        XCTAssertEqual(head.contentLength, 5)
        XCTAssertEqual(head.firstHeaderValue(for: "x-custom"), "hello")
        XCTAssertEqual(bodyPrefix, Data("ABCDE".utf8))
    }

    func testTruncatedHeadAtEOF() throws {
        var parser = TransferHTTPRequestParser()
        let result = try parser.append(Data("GET / HTTP/1.1\r\nHost: localhost\r\n".utf8))
        XCTAssertEqual(result, .needMoreData)

        XCTAssertThrowsError(try parser.finishAtEOF()) { error in
            XCTAssertEqual(error as? TransferHTTPParseError, .truncatedHead)
        }
    }

    func testOversizedHeadRejectedBeforeCRLFCRLFArrives() {
        let limits = TransferHTTPLimits(maxHeaderBytes: 64)
        var parser = TransferHTTPRequestParser(limits: limits)
        let chunk = Data(("GET / HTTP/1.1\r\nX-Pad: " + String(repeating: "a", count: 80)).utf8)

        XCTAssertThrowsError(try parser.append(chunk)) { error in
            XCTAssertEqual(error as? TransferHTTPParseError, .headersTooLarge)
        }
    }

    func testSmallHeadWithLargeBodyInSameChunkSucceeds() throws {
        let limits = TransferHTTPLimits(maxHeaderBytes: 64)
        var parser = TransferHTTPRequestParser(limits: limits)
        let head = "POST /api/auth HTTP/1.1\r\nHost: a\r\nContent-Length: 100\r\n\r\n"
        XCTAssertLessThanOrEqual(head.utf8.count, 64)
        let body = String(repeating: "z", count: 100)
        let result = try parser.append(Data((head + body).utf8))

        guard case .complete(let parsedHead, let prefix) = result else {
            return XCTFail("Expected complete head")
        }
        XCTAssertEqual(parsedHead.contentLength, 100)
        XCTAssertEqual(prefix.count, 100)
    }

    func testTooManyHeadersRejected() {
        let limits = TransferHTTPLimits(maxHeaderBytes: 4096, maxHeaderCount: 3)
        var parser = TransferHTTPRequestParser(limits: limits)
        let raw = "GET / HTTP/1.1\r\nA: 1\r\nB: 2\r\nC: 3\r\nD: 4\r\n\r\n"

        XCTAssertThrowsError(try parser.append(Data(raw.utf8))) { error in
            XCTAssertEqual(error as? TransferHTTPParseError, .tooManyHeaders)
        }
    }

    func testMalformedRequestLinesAndUnsupportedHTTPVersions() {
        let malformedCases = [
            "\r\n",
            "GET /\r\n\r\n",
            "GET  / HTTP/1.1\r\n\r\n",
            "GET / HTTP/1\r\n\r\n",
            "G@T / HTTP/1.1\r\n\r\n",
            "GET / http/1.1\r\n\r\n",
        ]
        for raw in malformedCases {
            var parser = TransferHTTPRequestParser()
            XCTAssertThrowsError(try parser.append(Data(raw.utf8)), "Expected error for: \(raw)") { error in
                XCTAssertEqual(error as? TransferHTTPParseError, .malformedRequestLine)
            }
        }

        for version in ["HTTP/2.0", "HTTP/0.9", "HTTP/1.2"] {
            var parser = TransferHTTPRequestParser()
            let raw = "GET / \(version)\r\n\r\n"
            XCTAssertThrowsError(try parser.append(Data(raw.utf8))) { error in
                XCTAssertEqual(error as? TransferHTTPParseError, .unsupportedHTTPVersion)
            }
        }
    }

    func testInvalidHeaderSyntaxVariants() {
        let badHeaders = [
            "GET / HTTP/1.1\nHost: localhost\n\n",
            "GET / HTTP/1.1\r\nHost: localhost\n\r\n",
            "GET / HTTP/1.1\r\nHost : localhost\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: a\r\n folded\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: a\r\n\tfolded\r\n\r\n",
            "GET / HTTP/1.1\r\nNoColonHere\r\n\r\n",
            "GET / HTTP/1.1\r\nBad(Name): 1\r\n\r\n",
            "GET / HTTP/1.1\r\nX-Ctrl: bad\u{0007}val\r\n\r\n",
        ]
        for raw in badHeaders {
            var parser = TransferHTTPRequestParser()
            XCTAssertThrowsError(try parser.append(Data(raw.utf8)), "Expected syntax error for: \(raw)") { error in
                XCTAssertEqual(error as? TransferHTTPParseError, .invalidHeaderSyntax)
            }
        }
    }

    func testRequestTargetMustBeOriginFormWithoutFragment() throws {
        for target in ["*", "example.test:80", "http://example.test/", "relative", "/#fragment", "/?x=#f", "/bad%2", "/bad\\path"] {
            var parser = TransferHTTPRequestParser()
            let request = "GET \(target) HTTP/1.1\r\nHost: localhost\r\n\r\n"
            XCTAssertThrowsError(try parser.append(Data(request.utf8)), target) { error in
                XCTAssertEqual(error as? TransferHTTPParseError, .malformedRequestLine)
            }
        }

        var parser = TransferHTTPRequestParser()
        let request = "GET /book%23page?q=one/two?three HTTP/1.1\r\nHost: localhost\r\n\r\n"
        guard case .complete(let head, _) = try parser.append(Data(request.utf8)) else {
            return XCTFail("Expected an origin-form request")
        }
        XCTAssertEqual(head.path, "/book%23page")
    }

    func testHTTP11RequiresExactlyOneValidHostButHTTP10DoesNot() throws {
        for headers in [
            "", "Host:\r\n", "Host: a\r\nhOsT: a\r\n", "Host: a,b\r\n", "Host: a, b\r\n",
            "Host: a b\r\n", "Host: user@localhost\r\n", "Host: localhost/path\r\n",
            "Host: localhost:abc\r\n", "Host: localhost:\r\n", "Host: ::1\r\n",
            "Host: [::1\r\n", "Host: [:::1]\r\n", "Host: [1:2:3:4:5:6:7]\r\n",
        ] {
            var parser = TransferHTTPRequestParser()
            let request = "GET / HTTP/1.1\r\n\(headers)\r\n"
            XCTAssertThrowsError(try parser.append(Data(request.utf8)), headers) { error in
                XCTAssertEqual(error as? TransferHTTPParseError, .invalidHeaderSyntax)
            }
        }
        for (version, headers) in [
            ("HTTP/1.0", ""), ("HTTP/1.1", "Host: local.example:8080\r\n"),
            ("HTTP/1.1", "HOST: 192.0.2.1\r\n"), ("HTTP/1.1", "Host: [::1]:8080\r\n"),
            ("HTTP/1.1", "Host: [::ffff:192.0.2.1]\r\n"),
        ] {
            var parser = TransferHTTPRequestParser()
            let request = "GET / \(version)\r\n\(headers)\r\n"
            guard case .complete = try parser.append(Data(request.utf8)) else {
                return XCTFail("Expected a complete request: \(request)")
            }
        }
    }

    func testContentLengthValidationAndTransferEncodingRejection() throws {
        do {
            var parser = TransferHTTPRequestParser()
            XCTAssertThrowsError(try parser.append(Data("POST /api/auth HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))) { error in
                XCTAssertEqual(error as? TransferHTTPParseError, .missingContentLength)
            }
        }

        let badLengths = [
            "Content-Length: -1",
            "Content-Length: +5",
            "Content-Length: 12a",
            "Content-Length: 5, 5",
            "Content-Length: 99999999999999999999999",
            "Content-Length: ",
            "Content-Length: 5\r\nContent-Length: 10",
        ]
        for header in badLengths {
            var parser = TransferHTTPRequestParser()
            let raw = "POST /api/auth HTTP/1.1\r\nHost: localhost\r\n\(header)\r\n\r\n"
            XCTAssertThrowsError(try parser.append(Data(raw.utf8)), "Expected invalid CL for: \(header)") { error in
                XCTAssertEqual(error as? TransferHTTPParseError, .invalidContentLength)
            }
        }

        do {
            var parser = TransferHTTPRequestParser()
            let raw = "POST /api/auth HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}"
            let result = try parser.append(Data(raw.utf8))
            guard case .complete(let head, _) = result else {
                return XCTFail("Expected complete")
            }
            XCTAssertEqual(head.contentLength, 2)
        }

        do {
            var parser = TransferHTTPRequestParser()
            let raw = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n"
            XCTAssertThrowsError(try parser.append(Data(raw.utf8))) { error in
                XCTAssertEqual(error as? TransferHTTPParseError, .unsupportedTransferEncoding)
            }
        }
    }
}
