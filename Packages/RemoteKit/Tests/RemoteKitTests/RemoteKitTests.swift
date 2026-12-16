import Foundation
import ReaderCore
import XCTest
@testable import RemoteKit

final class RemoteKitTests: XCTestCase {
    func testListingAndDownloadsUseServerSpecificFixtures() async throws {
        let endpoint = try XCTUnwrap(URL(string: "https://example.test/library"))
        let first = try RemoteServer(name: "첫 서재", kind: .webDAV, endpoint: endpoint)
        let second = try RemoteServer(name: "둘째 서재", kind: .webDAV, endpoint: endpoint)
        let firstItem = RemoteItem(id: .init(serverID: first.id, key: "/book.txt"), name: "첫 책")
        let secondItem = RemoteItem(id: .init(serverID: second.id, key: "/book.txt"), name: "둘째 책")
        let library: any RemoteLibrary = InMemoryRemoteLibrary(fixturesByServerID: [
            first.id: .init(directories: ["/": [firstItem]], files: [firstItem.id.key: Data([1])]),
            second.id: .init(directories: ["/": [secondItem]], files: [secondItem.id.key: Data([2])]),
        ])

        let firstListing = try await library.list(nil, on: first).items
        let secondListing = try await library.list(nil, on: second).items
        XCTAssertEqual(firstListing, [firstItem])
        XCTAssertEqual(secondListing, [secondItem])

        let directory = try makeTemporaryDirectory()
        let firstFile = directory.appendingPathComponent("first")
        let secondFile = directory.appendingPathComponent("second")
        try await library.download(firstItem.id, from: first, to: firstFile, maxBytes: 1)
        try await library.download(secondItem.id, from: second, to: secondFile, maxBytes: 1)
        XCTAssertEqual(try Data(contentsOf: firstFile), Data([1]))
        XCTAssertEqual(try Data(contentsOf: secondFile), Data([2]))
    }

    func testDownloadRejectsDirectories() async throws {
        let endpoint = try XCTUnwrap(URL(string: "smb://example.test/share"))
        let server = try RemoteServer(name: "공유 폴더", kind: .smb, endpoint: endpoint)
        let item = RemoteItem(id: .init(serverID: server.id, key: "/sub"), name: "하위 폴더", isDirectory: true)
        let library = InMemoryRemoteLibrary(fixturesByServerID: [
            server.id: .init(directories: ["/": [item], item.id.key: []], files: [:]),
        ])
        let target = try makeTemporaryDirectory().appendingPathComponent("download")

        do {
            try await library.download(item.id, from: server, to: target, maxBytes: 1)
            XCTFail("A directory must not download")
        } catch let error as RemoteLibraryError {
            XCTAssertEqual(error, .itemIsDirectory("/sub"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testRejectsForeignIDsEvenWhenTargetServerHasTheSameKey() async throws {
        let endpoint = try XCTUnwrap(URL(string: "https://example.test/library"))
        let source = try RemoteServer(name: "원본", kind: .webDAV, endpoint: endpoint)
        let targetServer = try RemoteServer(name: "대상", kind: .webDAV, endpoint: endpoint)
        let sourceItem = RemoteItem(id: .init(serverID: source.id, key: "/book"), name: "책")
        let sourceDirectory = RemoteItem(id: .init(serverID: source.id, key: "/shelf"), name: "서가", isDirectory: true)
        let library = InMemoryRemoteLibrary(fixturesByServerID: [
            source.id: .init(directories: ["/": [sourceItem, sourceDirectory]], files: ["/book": Data([1])]),
            targetServer.id: .init(directories: ["/shelf": []], files: ["/book": Data([2])]),
        ])
        let sourceItems = try await library.list(nil, on: source).items
        let foreignDirectory = try XCTUnwrap(sourceItems.first(where: \.isDirectory)?.id)
        let foreignFile = try XCTUnwrap(sourceItems.first(where: { !$0.isDirectory })?.id)
        let targetFile = try makeTemporaryDirectory().appendingPathComponent("download")
        do {
            _ = try await library.list(foreignDirectory, on: targetServer)
            XCTFail("The directory ID must stay scoped to its issuing server")
        } catch let error as RemoteLibraryError {
            XCTAssertEqual(error, .serverMismatch)
        }
        do {
            try await library.download(foreignFile, from: targetServer, to: targetFile, maxBytes: 1)
            XCTFail("The download ID must stay scoped to its issuing server")
        } catch let error as RemoteLibraryError {
            XCTAssertEqual(error, .serverMismatch)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetFile.path))
    }

    func testDownloadByteLimitRemovesPartialFile() async throws {
        let target = try makeTemporaryDirectory().appendingPathComponent("download")
        let limit = 64 * 1024
        let (server, item, fixture) = try makeDownloadFixture(Data(repeating: 0x61, count: limit + 1))
        let library = InMemoryRemoteLibrary(fixturesByServerID: [server.id: fixture], didWriteChunk: { bytes in
            XCTAssertLessThanOrEqual(bytes, UInt64(limit))
        })
        do {
            try await library.download(item.id, from: server, to: target, maxBytes: UInt64(limit))
            XCTFail("A download over the caller's cap must fail")
        } catch let error as RemoteLibraryError {
            XCTAssertEqual(error, .byteLimitExceeded(limit: UInt64(limit)))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testCancellationAfterWritingRemovesPartialFile() async throws {
        let target = try makeTemporaryDirectory().appendingPathComponent("download")
        let chunk = 64 * 1024
        let (server, item, fixture) = try makeDownloadFixture(Data(repeating: 0x61, count: chunk + 1))
        let library = InMemoryRemoteLibrary(fixturesByServerID: [server.id: fixture], didWriteChunk: { bytes in
            XCTAssertEqual(bytes, UInt64(chunk))
            XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
            withUnsafeCurrentTask { task in
                if let task { task.cancel() }
            }
        })
        let task = Task {
            try await library.download(item.id, from: server, to: target, maxBytes: UInt64(chunk + 1))
        }
        do {
            try await task.value
            XCTFail("Cancellation after the first write must fail the download")
        } catch is CancellationError {
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
    }

    func testDownloadDoesNotOverwriteExistingFile() async throws {
        let target = try makeTemporaryDirectory().appendingPathComponent("download")
        let original = Data([0x62])
        try original.write(to: target)
        let (server, item, fixture) = try makeDownloadFixture(Data([0x61]))
        let library = InMemoryRemoteLibrary(fixturesByServerID: [server.id: fixture])
        do {
            try await library.download(item.id, from: server, to: target, maxBytes: 1)
            XCTFail("A download must not overwrite an existing file")
        } catch {
            XCTAssertEqual(try Data(contentsOf: target), original)
        }
    }

    func testSMBWithoutTransportReportsUnsupportedBackend() async throws {
        let endpoint = try XCTUnwrap(URL(string: "smb://nas.local/books"))
        let server = try RemoteServer(name: "공유 폴더", kind: .smb, endpoint: endpoint)
        let transport = MockHTTPTransport { _, _ in XCTFail("SMB must not use HTTP"); return .status(500) }
        let library = RemoteLibraryFactory.make(for: server, credential: nil, transport: transport)
        XCTAssertTrue(library is SMBRemoteLibrary)
        let item = RemoteItem.ID(serverID: server.id, key: "/books/a.txt")
        let target = try makeTemporaryDirectory().appendingPathComponent("download")

        await assertThrows(.unsupportedBackend(.smb)) { _ = try await library.list(nil, on: server) }
        await assertThrows(.unsupportedBackend(.smb)) { _ = try await library.search("a", using: item, on: server) }
        await assertThrows(.unsupportedBackend(.smb)) {
            try await library.download(item, from: server, to: target, maxBytes: 10)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(transport.requests.count, 0)
    }

    func testExactLimitDownloadsPreserveBytesAndReportCumulativeChunkTotals() async throws {
        let cases: [(Int, [UInt64])] = [
            (65_535, [65_535]),
            (65_536, [65_536]),
            (65_537, [65_536, 65_537]),
            (131_072, [65_536, 131_072]),
            (131_073, [65_536, 131_072, 131_073]),
        ]
        for (size, totals) in cases {
            let bytes = Data((0..<size).map { UInt8($0 % 251) })
            try await assertDownload(bytes, totals: totals)
        }
    }

    func testOneByteOverTheLimitAfterTwoFullChunksRemovesThePartialDownload() async throws {
        let target = try makeScratchDirectory().appendingPathComponent("download")
        let (server, item, fixture) = try makeDownloadFixture(Data(repeating: 0x61, count: 131_073))
        let totals = LockedBox<[UInt64]>([])
        let library = InMemoryRemoteLibrary(fixturesByServerID: [server.id: fixture], didWriteChunk: {
            totals.value.append($0)
        })
        await assertThrows(.byteLimitExceeded(limit: 131_072)) {
            try await library.download(item.id, from: server, to: target, maxBytes: 131_072)
        }
        XCTAssertEqual(totals.value, [65_536, 131_072])
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testDownloadWritesOnlyTheRequestedDataSliceAcrossAChunkBoundary() async throws {
        let bytes = Data((0..<65_541).map { UInt8(truncatingIfNeeded: $0) })
        let slice = bytes[3..<65_540]
        try await assertDownload(slice, totals: [65_536, 65_537])
    }

    func testDownloadPreservesAKoreanScalarSplitAcrossChunks() async throws {
        var bytes = Data(repeating: 0x61, count: 65_535)
        bytes.append(Data("한글".utf8))
        try await assertDownload(bytes, totals: [65_536, 65_541])
    }

    private func assertDownload(_ bytes: Data, totals expected: [UInt64],
                                file: StaticString = #filePath, line: UInt = #line) async throws {
        let target = try makeScratchDirectory().appendingPathComponent("download")
        let (server, item, fixture) = try makeDownloadFixture(bytes)
        let totals = LockedBox<[UInt64]>([])
        let library = InMemoryRemoteLibrary(fixturesByServerID: [server.id: fixture], didWriteChunk: {
            totals.value.append($0)
        })
        try await library.download(item.id, from: server, to: target, maxBytes: UInt64(bytes.count))
        XCTAssertEqual(try Data(contentsOf: target), bytes, "size=\(bytes.count)", file: file, line: line)
        XCTAssertEqual(totals.value, expected, "size=\(bytes.count)", file: file, line: line)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeDownloadFixture(_ bytes: Data) throws -> (RemoteServer, RemoteItem, InMemoryRemoteLibrary.Fixture) {
        let endpoint = try XCTUnwrap(URL(string: "https://example.test/library"))
        let server = try RemoteServer(name: "서재", kind: .webDAV, endpoint: endpoint)
        let item = RemoteItem(id: .init(serverID: server.id, key: "/book.txt"), name: "책")
        return (server, item, .init(directories: ["/": [item]], files: [item.id.key: bytes]))
    }
}
