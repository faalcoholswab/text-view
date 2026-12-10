import Foundation
import XCTest
@testable import TransferKit

private final class ChunkedConnection: TransferConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data]
    private var sent = Data()

    init(chunks: [Data]) {
        self.chunks = chunks
    }

    convenience init(_ data: Data, chunkSize: Int) {
        self.init(chunks: stride(from: 0, to: data.count, by: chunkSize).map {
            data.subdata(in: $0..<min(data.count, $0 + chunkSize))
        })
    }

    func receive(maximumLength: Int) async throws -> Data? {
        lock.withLock {
            guard !chunks.isEmpty else { return nil }
            let chunk = chunks.removeFirst()
            guard chunk.count > maximumLength else { return chunk }
            chunks.insert(chunk.subdata(in: maximumLength..<chunk.count), at: 0)
            return chunk.subdata(in: 0..<maximumLength)
        }
    }

    func send(_ data: Data) async throws {
        lock.withLock { sent.append(data) }
    }

    func cancel() {}

    var sentData: Data { lock.withLock { sent } }
}

private final class UploadRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(name: String, bytes: Data, count: UInt64)] = []

    func record(_ file: TransferUploadedFile) -> TransferUploadOutcome {
        let bytes = (try? Data(contentsOf: file.fileURL)) ?? Data()
        lock.withLock { stored.append((file.originalFileName, bytes, file.byteCount)) }
        return .accepted(message: "ok")
    }

    var uploads: [(name: String, bytes: Data, count: UInt64)] { lock.withLock { stored } }
}

private struct MultipartResult {
    let status: Int?
    let message: String?
    let files: [Data]
}

final class MultipartUploadRegressionTests: XCTestCase {
    private let boundary = "test-boundary"
    private let maxFileBytes: UInt64 = 4096

    private func filePart(_ payload: Data, name: String = "a.txt", padding: String = "") -> Data {
        Data("--\(boundary)\(padding)\r\nContent-Disposition: form-data; name=\"f\"; filename=\"\(name)\"\r\n\r\n".utf8)
            + payload + Data("\r\n".utf8)
    }

    private func fieldPart(_ value: String, padding: String = "") -> Data {
        Data("--\(boundary)\(padding)\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\n\(value)\r\n".utf8)
    }

    private var closing: Data { Data("--\(boundary)--\r\n".utf8) }

    private func upload(
        _ body: Data,
        chunkSize: Int = 4096,
        receiveChunkSize: Int = 64 * 1024,
        overhead: Int = 1024,
        splitAt: Int? = nil,
        missingBytes: Int = 0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> MultipartResult {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("transferkit-multipart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let auth = TransferSessionAuth()
        guard case .granted(let token) = auth.authenticate(pin: auth.startSession()) else {
            XCTFail("No upload token was issued", file: file, line: line)
            return MultipartResult(status: nil, message: nil, files: [])
        }
        let recorder = UploadRecorder()
        let router = TransferHTTPRouter(
            auth: auth,
            policy: UploadPolicy(allowedExtensions: ["txt"], maxBytes: maxFileBytes),
            limits: TransferHTTPLimits(receiveChunkSize: receiveChunkSize, multipartOverheadBytes: overhead),
            temporaryDirectory: tempRoot
        ) { recorder.record($0) }
        let head = "POST /api/upload HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: \(token)\r\n"
            + "Content-Type: multipart/form-data; boundary=\(boundary)\r\nContent-Length: \(body.count + missingBytes)\r\n\r\n"
        let headBytes = Data(head.utf8)
        let connection: ChunkedConnection
        if let splitAt {
            let chunks = [headBytes, Data(body.prefix(splitAt)), Data(body.dropFirst(splitAt))]
            connection = ChunkedConnection(chunks: chunks.filter { !$0.isEmpty })
        } else {
            connection = ChunkedConnection(headBytes + body, chunkSize: chunkSize)
        }
        await router.serve(connection)

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: tempRoot.path)
        XCTAssertEqual(leftovers, [], "Temporary upload files were left behind", file: file, line: line)
        for upload in recorder.uploads {
            XCTAssertEqual(upload.count, UInt64(upload.bytes.count), file: file, line: line)
        }

        let response = connection.sentData
        guard let separator = response.range(of: Data("\r\n\r\n".utf8)) else {
            return MultipartResult(status: nil, message: nil, files: recorder.uploads.map(\.bytes))
        }
        let statusLine = String(decoding: response[..<separator.lowerBound], as: UTF8.self)
        let status = statusLine.split(separator: " ").dropFirst().first.flatMap { Int($0) }
        let json = try JSONSerialization.jsonObject(with: response[separator.upperBound...]) as? [String: Any]
        return MultipartResult(status: status, message: json?["message"] as? String, files: recorder.uploads.map(\.bytes))
    }

    private func patternedPayload(count: Int) -> Data {
        var state: UInt32 = 0x9E37_79B9
        var bytes = (0..<count).map { _ -> UInt8 in
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return UInt8(truncatingIfNeeded: state)
        }
        let lookalike = Array("\r\n--\(boundary)".utf8)
        for offset in stride(from: 0, to: count, by: 97) { bytes[offset] = 0x0D }
        for offset in stride(from: 50, to: count - lookalike.count - 1, by: 401) {
            bytes.replaceSubrange(offset..<(offset + lookalike.count), with: lookalike)
            bytes[offset + lookalike.count] = 0x58
        }
        return Data(bytes)
    }

    func testDelimiterSplitAtEveryReceiveChunkOffsetKeepsPayloadExact() async throws {
        let payload = Data("payload-before-delimiter".utf8)
        let body = filePart(payload) + closing
        for chunkSize in 1...(body.count + 1) {
            let result = try await upload(body, chunkSize: chunkSize, receiveChunkSize: chunkSize)
            XCTAssertEqual(result.status, 200, "Chunk size: \(chunkSize)")
            XCTAssertEqual(result.files, [payload], "Chunk size: \(chunkSize)")
        }
    }

    func testPaddedDelimitersAtEveryByteSplitKeepPayloadExact() async throws {
        let text = "start\r\n--\(boundary) \tX\r\n--\(boundary)\t \n"
            + "\r\n--\(boundary)-- \tX\r\n--\(boundary) \t\r"
        let payload = Data(text.utf8)
        let multipart = fieldPart("before", padding: " \t")
            + filePart(payload, padding: "\t ")
            + fieldPart("after", padding: " \t ")
            + Data("--\(boundary)--\t \r\nepilogue".utf8)

        for preamble in ["", "preamble\r\n--\(boundary) \tX\r\n"] {
            let body = Data(preamble.utf8) + multipart
            for offset in 0...body.count {
                let result = try await upload(body, splitAt: offset)
                let context = "Split at \(offset), preamble bytes \(preamble.utf8.count)"
                XCTAssertEqual(result.status, 200, context)
                XCTAssertEqual(result.files, [payload], context)
            }
        }
    }

    func testDelimiterPaddingLimitIsInclusiveAcrossChunkSizes() async throws {
        let payload = Data("hello".utf8)
        let maxPadding = String(repeating: " \t", count: 2048)
        for (padding, expectedStatus) in [(maxPadding, 200), (maxPadding + " ", 400)] {
            let bodies = [
                filePart(payload, padding: padding) + closing,
                filePart(payload) + fieldPart("after", padding: padding) + closing,
                filePart(payload) + Data("--\(boundary)--\(padding)\r\n".utf8),
            ]
            for (index, body) in bodies.enumerated() {
                for chunkSize in [1, 64 * 1024] {
                    let result = try await upload(body, chunkSize: chunkSize, overhead: 8192)
                    let context = "Delimiter \(index), padding bytes \(padding.utf8.count), chunk size \(chunkSize)"
                    XCTAssertEqual(result.status, expectedStatus, context)
                    XCTAssertEqual(result.files, expectedStatus == 200 ? [payload] : [], context)
                }
            }
        }
    }

    func testPrematureEOFDuringDelimiterPaddingNeverInvokesUpload() async throws {
        let part = filePart(Data("hello".utf8))
        let bodies = [
            Data("--\(boundary) \t".utf8),
            part + Data("--\(boundary)\t \r".utf8),
            part + Data("--\(boundary)-- \t".utf8),
        ]
        for (index, body) in bodies.enumerated() {
            for offset in 0...body.count {
                let result = try await upload(body, splitAt: offset, missingBytes: 2)
                let context = "Delimiter \(index), split at \(offset)"
                XCTAssertNil(result.status, context)
                XCTAssertEqual(result.files, [], context)
            }
        }
    }

    func testLargePayloadWithLookalikesSurvivesAwkwardChunking() async throws {
        let payload = patternedPayload(count: Int(maxFileBytes))
        let body = fieldPart("before") + filePart(payload) + fieldPart("after") + closing
        for chunkSize in [1, 7, 16, 17, 18, 64, 1000, 4096, 1 << 16] {
            let result = try await upload(body, chunkSize: chunkSize, receiveChunkSize: max(1, chunkSize / 2))
            XCTAssertEqual(result.status, 200, "Chunk size: \(chunkSize)")
            XCTAssertEqual(result.files, [payload], "Chunk size: \(chunkSize)")
        }
    }

    func testCarriageReturnAndDelimiterLookalikesStayInFilePayload() async throws {
        let lookalikes = [
            "\r", "\r\r", "\r\n", "\r\n-", "\r\n--", "\r\n--test-boundar", "\r\n--test-boundaryX",
            "\r\n--test-boundary-x", "\r\n--test-boundary\r", "\r\n--test-boundary\r-",
            "--test-boundary\r\n", "x\r\n--test-boundary \rX",
        ]
        for lookalike in lookalikes {
            let payload = Data("head\(lookalike)tail\r".utf8)
            for chunkSize in [1, 3, 4096] {
                let result = try await upload(filePart(payload) + closing, chunkSize: chunkSize)
                XCTAssertEqual(result.status, 200, "Lookalike: \(lookalike.debugDescription), chunk: \(chunkSize)")
                XCTAssertEqual(result.files, [payload], "Lookalike: \(lookalike.debugDescription), chunk: \(chunkSize)")
            }
        }
    }

    func testPreambleBudgetAppliesAcrossSplitsAndLookalikes() async throws {
        let part = filePart(Data("hello".utf8)) + closing
        for chunkSize in [1, 5, 18, 4096] {
            let partialDelimiterPreamble = Data(String(repeating: "p", count: 1000).utf8) + Data("\r\n--test-bound".utf8)
            let accepted = try await upload(partialDelimiterPreamble + Data("\r\n".utf8) + part, chunkSize: chunkSize)
            XCTAssertEqual(accepted.status, 200, "Chunk size: \(chunkSize)")
            XCTAssertEqual(accepted.files, [Data("hello".utf8)], "Chunk size: \(chunkSize)")

            let unbounded = Data(String(repeating: "p", count: 1025).utf8) + Data("\r\n".utf8) + part
            let rejected = try await upload(unbounded, chunkSize: chunkSize)
            XCTAssertEqual(rejected.status, 400, "Chunk size: \(chunkSize)")
            XCTAssertEqual(rejected.files, [])
        }
    }

    func testPreambleWithoutAnyBoundaryOrWithOnlyClosingDelimiterIsRejected() async throws {
        let noBoundary = try await upload(Data("just a preamble".utf8))
        XCTAssertEqual(noBoundary.status, 400)
        XCTAssertEqual(noBoundary.message, "멀티파트 경계를 찾지 못했습니다.")

        let leadingClose = try await upload(closing, chunkSize: 1)
        XCTAssertEqual(leadingClose.status, 400)
        XCTAssertEqual(leadingClose.message, "업로드할 파일이 없습니다.")

        let preambleClose = try await upload(Data("preamble\r\n".utf8) + closing)
        XCTAssertEqual(preambleClose.status, 400)
        XCTAssertEqual(preambleClose.message, "업로드할 파일이 없습니다.")
    }

    func testClosingDelimiterPaddingIsDrainedAcrossChunks() async throws {
        let payload = Data("hello".utf8)
        let base = filePart(payload) + Data("--\(boundary)--".utf8)
        let padding = Data(String(repeating: " \t", count: 1000).utf8)
        for chunkSize in [1, 2, 3, 512, 1 << 16] {
            let accepted = try await upload(base + padding + Data("\r\nepilogue".utf8), chunkSize: chunkSize)
            XCTAssertEqual(accepted.status, 200, "Chunk size: \(chunkSize)")
            XCTAssertEqual(accepted.files, [payload], "Chunk size: \(chunkSize)")

            let unterminated = try await upload(base + padding, chunkSize: chunkSize)
            XCTAssertEqual(unterminated.status, 200, "Chunk size: \(chunkSize)")

            let loneCarriageReturn = try await upload(base + padding + Data("\r".utf8), chunkSize: chunkSize)
            XCTAssertEqual(loneCarriageReturn.status, 400, "Chunk size: \(chunkSize)")
            XCTAssertEqual(loneCarriageReturn.message, "멀티파트 종료 경계 형식이 올바르지 않습니다.")
            XCTAssertEqual(loneCarriageReturn.files, [])
        }
    }

    func testEmptyFilePartIsRejected() async throws {
        for chunkSize in [1, 4096] {
            let result = try await upload(filePart(Data()) + closing, chunkSize: chunkSize)
            XCTAssertEqual(result.status, 400)
            XCTAssertEqual(result.message, "빈 파일은 업로드할 수 없습니다.")
            XCTAssertEqual(result.files, [])
        }
    }

    func testFileSizeLimitIsInclusive() async throws {
        for chunkSize in [1, 33, 4096] {
            let exact = patternedPayload(count: Int(maxFileBytes))
            let accepted = try await upload(filePart(exact) + closing, chunkSize: chunkSize)
            XCTAssertEqual(accepted.status, 200, "Chunk size: \(chunkSize)")
            XCTAssertEqual(accepted.files, [exact])

            let oversize = try await upload(filePart(exact + Data("x".utf8)) + closing, chunkSize: chunkSize)
            XCTAssertEqual(oversize.status, 413, "Chunk size: \(chunkSize)")
            XCTAssertEqual(oversize.message, "파일 크기가 허용 한도를 초과했습니다.")
            XCTAssertEqual(oversize.files, [])
        }
    }

    func testOversizeFormFieldIsRejected() async throws {
        let result = try await upload(fieldPart(String(repeating: "v", count: 1025)) + filePart(Data("a".utf8)) + closing)
        XCTAssertEqual(result.status, 413)
        XCTAssertEqual(result.message, "폼 필드가 너무 큽니다.")
    }

    func testSecondFilePartIsRejectedAndFirstIsDiscarded() async throws {
        let body = filePart(Data("one".utf8)) + filePart(Data("two".utf8), name: "b.txt") + closing
        for chunkSize in [1, 4096] {
            let result = try await upload(body, chunkSize: chunkSize)
            XCTAssertEqual(result.status, 400)
            XCTAssertEqual(result.message, "한 번에 하나의 파일만 업로드할 수 있습니다.")
            XCTAssertEqual(result.files, [])
        }
    }
}
