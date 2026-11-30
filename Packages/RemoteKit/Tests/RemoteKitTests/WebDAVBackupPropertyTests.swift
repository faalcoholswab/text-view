import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class WebDAVBackupPropertyTests: XCTestCase {
    func testStagingCleanupIsConditionalOnTheConfirmedWriteValidator() async throws {
        let server = try makeServer(.webDAV, "https://dav.example.test/library/")
        let source = try makeScratchDirectory().appendingPathComponent("backup")
        try Data([1, 2, 3]).write(to: source)
        let validators: [(String?, Bool)] = [(nil, false), ("*", false), ("invalid", false), ("\"staged\"", true), ("W/\"staged\"", true)]
        for (tag, usable) in validators {
            for stage in 0...3 {
                let headers = tag.map { ["etag": $0] } ?? [:]
                let mock = MockHTTPTransport { _, index in
                    switch index {
                    case 0:
                        if stage == 0 { throw RemoteLibraryError.connectionFailed(.interrupted) }
                        if stage == 1 { return .status(307, headers: ["location": "/library/other"]) }
                        return .status(201, headers: headers)
                    case 1:
                        return stage == 2 ? .status(307, headers: ["location": "/library/other"]) : .status(409)
                    default:
                        return .status(204)
                    }
                }
                let error: RemoteLibraryError = stage == 0 ? .connectionFailed(.interrupted) :
                    stage <= 2 ? .redirectRejected : .unexpectedStatus(409)
                await assertThrows(error) {
                    try await WebDAVClient(transport: mock, credential: nil).uploadArchive(from: source, on: server)
                }
                let label = "stage=\(stage) tag=\(tag ?? "none")"
                let expected = stage < 2 ? ["PUT"] : usable ? ["PUT", "MOVE", "DELETE"] : ["PUT", "MOVE"]
                let requests = mock.requests
                XCTAssertEqual(requests.map(\.method), expected, label)
                XCTAssertEqual(Set(requests.map(\.url)).count, 1, label)
                XCTAssertEqual(requests.first?[header: "if-none-match"], "*", label)
                XCTAssertEqual(requests.first { $0.method == "DELETE" }?[header: "if-match"],
                               stage >= 2 && usable && tag?.hasPrefix("W/") == false ? tag : nil, label)
            }
        }
    }

    func testSeededSourceReplacementDoesNotChangeBytesReplayedForAuthentication() async throws {
        let seed: UInt64 = 0x5A9C
        let server = try makeServer(.webDAV, "https://dav.example.test/library/")
        let source = try makeScratchDirectory().appendingPathComponent("backup")
        var random = BackupPropertyRandom(state: seed)
        for trial in 0..<24 {
            let original = random.bytes(1 + Int(random.next() % 96))
            let replacement = random.bytes(97 + Int(random.next() % 96))
            let label = "seed=\(seed) trial=\(trial)"
            do {
                try original.write(to: source)
                let transport = MockHTTPTransport { _, index in
                    if index == 0 {
                        try replacement.write(to: source, options: .atomic)
                        return .status(401, headers: ["www-authenticate": "Basic realm=\"backup\""])
                    }
                    return .status(201)
                }
                try await WebDAVClient(transport: transport, credential: mufasa).uploadArchive(from: source, on: server)
                XCTAssertEqual(transport.requests.map(\.method), ["PUT", "PUT", "MOVE"], label)
                XCTAssertEqual(transport.requestFileBodies, [original, original, nil], label)
                let snapshot = try XCTUnwrap(transport.requests.first?.bodyFileURL, label)
                XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.path), label)
                XCTAssertEqual(try Data(contentsOf: source), replacement, label)
            } catch { XCTFail("\(label): \(error)") }
        }
    }

    func testRestoreSelectionPrefersCompleteThenNewestRegardlessOfInputOrder() {
        let values = (0...2).flatMap { time in [false, true].map { (time, $0) } }
        XCTAssertNil(WebDAVClient.preferredArchive([]))
        for (leftTime, leftComplete) in values {
            for (rightTime, rightComplete) in values where (leftTime, leftComplete) != (rightTime, rightComplete) {
                let left = WebDAVClient.ArchiveSummary(isComplete: leftComplete, exportedAt: Date(timeIntervalSince1970: Double(leftTime)))
                let right = WebDAVClient.ArchiveSummary(isComplete: rightComplete, exportedAt: Date(timeIntervalSince1970: Double(rightTime)))
                let winner = (leftComplete == rightComplete ? leftTime > rightTime : leftComplete) ? "left" : "right"
                for order in [[("left", left), ("right", right)], [("right", right), ("left", left)]] {
                    XCTAssertEqual(WebDAVClient.preferredArchive(order), winner, "left=\(left) right=\(right)")
                }
            }
        }
    }
}

private struct BackupPropertyRandom {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        return value ^ (value >> 31)
    }

    mutating func bytes(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8(truncatingIfNeeded: next()) })
    }
}
