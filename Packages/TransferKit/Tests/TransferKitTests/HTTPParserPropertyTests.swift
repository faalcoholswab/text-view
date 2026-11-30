import Foundation
import XCTest
@testable import TransferKit

final class HTTPParserPropertyTests: XCTestCase {
    func testEveryTruncationAndSplitAtRequestAndBodyBoundaries() throws {
        for version in ["HTTP/1.0", "HTTP/1.1"] {
            let headers = [
                TransferHTTPHeader(name: "Host", value: "localhost"),
                TransferHTTPHeader(name: "Content-Length", value: "5"),
            ]
            let head = Data("POST /p?q=v \(version)\r\nHost: localhost\r\nContent-Length: 5\r\n\r\n".utf8)
            let expected = TransferHTTPRequestHead(method: "POST", target: "/p?q=v", path: "/p",
                                                   version: version, headers: headers, contentLength: 5)
            let body = Data([0, 13, 10, 13, 10])
            for index in 0..<head.count {
                var parser = TransferHTTPRequestParser()
                XCTAssertEqual(try parser.append(head.prefix(index)), .needMoreData, "\(version) prefix=\(index)")
                XCTAssertThrowsError(try parser.finishAtEOF(), "\(version) prefix=\(index)") {
                    XCTAssertEqual($0 as? TransferHTTPParseError, .truncatedHead)
                }
            }
            let request = head + body
            for first in 0...request.count {
                for second in first...request.count {
                    let chunks = [request.prefix(first), request[first..<second], request.suffix(from: second)]
                    try assertParse(chunks.map { Data($0) }, headSize: head.count, expected: expected, body: body,
                                    label: "\(version) cuts=\(first),\(second)")
                }
            }
        }
    }

    func testOneDefectIsRejectedAcrossEverySplit() throws {
        let line = "POST /p HTTP/1.1\r\n"
        let host = "Host: localhost\r\n"
        let cases: [(String, TransferHTTPParseError)] = [
            ("", .invalidHeaderSyntax),
            (host + host, .invalidHeaderSyntax),
            (host, .missingContentLength),
            (host + "Content-Length: +1\r\n", .invalidContentLength),
            (host + "Content-Length: 18446744073709551616\r\n", .invalidContentLength),
            (host + "Content-Length: 1\r\ncontent-length: 2\r\n", .invalidContentLength),
            (host + "Content-Length: 1\r\nTransfer-Encoding: chunked\r\n", .unsupportedTransferEncoding),
            (host + "Content-Length: 1\r\nX-Test: a\rb\r\n", .invalidHeaderSyntax),
            (host + "Content-Length: 1\r\nX-Test: a\n", .invalidHeaderSyntax),
        ]
        for (headers, expected) in cases {
            let bytes = Data((line + headers + "\r\n").utf8)
            for cut in 0...bytes.count {
                var parser = TransferHTTPRequestParser()
                let label = "cut=\(cut) headers=\(String(reflecting: headers))"
                XCTAssertThrowsError(try {
                    _ = try parser.append(bytes.prefix(cut))
                    _ = try parser.append(Data(bytes.dropFirst(cut)))
                }(), label) { XCTAssertEqual($0 as? TransferHTTPParseError, expected, label) }
            }
        }
    }

    func testHeaderBudgetIsInclusiveAndIndependentOfBodyBytes() throws {
        let wireHeader = Data("POST / HTTP/1.0\r\nContent-Length: 10\r\n\r\n".utf8)
        let request = wireHeader + Data(count: 10)
        for byteLimit in (wireHeader.count - 1)...(wireHeader.count + 1) {
            for headerLimit in 0...2 {
                for cut in 0...request.count {
                    var parser = TransferHTTPRequestParser(limits: .init(maxHeaderBytes: byteLimit, maxHeaderCount: headerLimit))
                    let label = "maxBytes=\(byteLimit) maxHeaders=\(headerLimit) cut=\(cut)"
                    do {
                        _ = try parser.append(request.prefix(cut))
                        _ = try parser.append(Data(request.dropFirst(cut)))
                        XCTAssertEqual(try parser.finishAtEOF().contentLength, 10, label)
                        XCTAssertTrue(byteLimit >= wireHeader.count && headerLimit >= 1, label)
                    } catch {
                        let expected: TransferHTTPParseError? = headerLimit == 0 ? .tooManyHeaders :
                            byteLimit < wireHeader.count ? .headersTooLarge : nil
                        XCTAssertNotNil(expected, label)
                        XCTAssertEqual(error as? TransferHTTPParseError, expected, label)
                    }
                }
            }
        }
    }

    func testSeededLongHeadsDoLinearWorkAcrossArbitraryChunking() {
        let seed: UInt64 = 0x48745450
        var random = HTTPPropertyRandom(state: seed)
        for trial in 0..<48 {
            let path = "/" + String(repeating: "a", count: 256 + random.below(1_500))
            let value = String(repeating: "b", count: 256 + random.below(1_500))
            let body = Data((0..<random.below(100)).map { _ in UInt8(truncatingIfNeeded: random.next()) })
            let target = path + "?trial=\(trial)"
            let headers = [
                TransferHTTPHeader(name: "Host", value: "localhost"),
                TransferHTTPHeader(name: "X-Note", value: value),
                TransferHTTPHeader(name: "Content-Length", value: "\(body.count)"),
            ]
            let expected = TransferHTTPRequestHead(method: "POST", target: target, path: path, version: "HTTP/1.1",
                                                   headers: headers, contentLength: UInt64(body.count))
            let wireHead = Data(("POST \(target) HTTP/1.1\r\nHost: localhost\r\nX-Note:\t\(value) \r\n" +
                                 "Content-Length: \(body.count)\r\n\r\n").utf8)
            let request = wireHead + body
            var chunks = [Data]()
            var index = 0
            while index < request.count {
                let end = min(request.count, index + 1 + random.below(trial.isMultiple(of: 4) ? 1 : 37))
                chunks.append(request.subdata(in: index..<end))
                index = end
            }
            let label = "seed=\(seed) trial=\(trial)"
            do {
                try assertParse(chunks, headSize: wireHead.count, expected: expected, body: body, label: label)
            } catch { XCTFail("\(label): \(error)") }
        }
    }

    private func assertParse(_ chunks: [Data], headSize: Int, expected: TransferHTTPRequestHead, body: Data,
                             label: String) throws {
        var parser = TransferHTTPRequestParser(limits: .init(maxHeaderBytes: headSize))
        var received = 0
        var output = Data()
        for chunk in chunks {
            received += chunk.count
            switch try parser.append(chunk) {
            case .needMoreData: XCTAssertLessThan(received, headSize, label)
            case .complete(let head, let bodyPrefix):
                XCTAssertGreaterThanOrEqual(received, headSize, label)
                XCTAssertEqual(head, expected, label)
                output.append(bodyPrefix)
            }
        }
        XCTAssertEqual(output, body, label)
        XCTAssertEqual(try parser.finishAtEOF(), expected, label)
        XCTAssertLessThanOrEqual(parser.lineScanByteCount, headSize, label)
    }
}

private struct HTTPPropertyRandom {
    var state: UInt64

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    mutating func below(_ limit: Int) -> Int { Int(next() % UInt64(limit)) }
}
