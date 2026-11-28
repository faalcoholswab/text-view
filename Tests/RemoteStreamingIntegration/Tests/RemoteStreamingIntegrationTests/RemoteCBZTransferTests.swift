import ArchiveKit
import Foundation
import ReaderCore
import RemoteKit
import XCTest

final class RemoteCBZTransferTests: XCTestCase {
    func testOpenListAndReadPageZeroOfVirtual500MiBCBZ() async throws {
        let transport = VirtualCBZ()
        let endpoint = try XCTUnwrap(URL(string: "https://dav.example/comics/"))
        let server = try RemoteServer(name: "Test", kind: .webDAV, endpoint: endpoint)
        let reader = try await RemoteRangeReader.openWebDAV(.init(serverID: server.id, key: "/comics/500mb.cbz"),
                                                            on: server, credential: nil, transport: transport)
        XCTAssertEqual(reader.byteCount, 524_288_000)
        let source = RemoteRandomAccessByteSource(byteCount: reader.byteCount) { offset, count in
            try await reader.read(at: offset, count: count)
        }
        let (archive, pages) = try await RemoteRandomAccessByteSource.withBlockingIO {
            let archive = try ZipArchiveReader(source: source, limits: .comicBook)
            return (archive, try archive.imagePages())
        }
        XCTAssertEqual(pages.map(\.path), ["000.jpg", "001.jpg"])
        let openingRanges = await transport.transfers
        XCTAssertEqual(openingRanges, [0..<1, 524_025_856..<524_288_000])
        XCTAssertEqual(openingRanges.reduce(0) { $0 + $1.count }, 262_145)

        let page = try await RemoteRandomAccessByteSource.withBlockingIO {
            try archive.readEntry(id: pages[0].id, maxOutputBytes: 300_000)
        }
        XCTAssertEqual(page, Data(repeating: 0xa5, count: 300_000))
        let allRanges = await transport.transfers
        XCTAssertEqual(allRanges, [
            0..<1, 524_025_856..<524_288_000, 0..<262_144, 262_144..<524_288
        ])
        XCTAssertEqual(allRanges.reduce(0) { $0 + $1.count }, 786_433)
        XCTAssertFalse(allRanges.contains { $0.overlaps(524_288..<524_025_856) })
    }
}

/// A valid stored ZIP with sparse padding and a second page deep in the file. Only requested
/// blocks are materialized, and offsets outside the opened/read regions must never be returned.
private actor VirtualCBZ: RemoteHTTPTransport {
    private let size = 524_288_000
    private let fragments: [(offset: Int, bytes: Data)]
    private(set) var transfers: [Range<Int>] = []

    init() {
        let first = Entry("000.jpg", offset: 0, bytes: Data(repeating: 0xa5, count: 300_000), crc: 0x74ad7421)
        let second = Entry("001.jpg", offset: 262_144_000, bytes: Data([1, 2, 3]), crc: 0x55bc801d)
        let directory = first.central + second.central
        let directoryStart = 524_288_000 - 22 - directory.count
        var end = Data()
        end.le32(0x06054b50)
        [0, 0, 2, 2].forEach { end.le16($0) }
        end.le32(UInt32(directory.count))
        end.le32(UInt32(directoryStart))
        end.le16(0)
        fragments = [(0, first.local), (second.offset, second.local), (directoryStart, directory + end)]
    }

    func send(_ request: RemoteHTTPRequest) async throws -> RemoteHTTPStreamedResponse {
        let bounds = request[header: "range"]?.dropFirst(6).split(separator: "-") ?? []
        guard request.method == "GET", bounds.count == 2, let first = Int(bounds[0]), let end = Int(bounds[1]),
              first >= 0, end >= first, end < size, end - first < 262_144 else {
            XCTFail("Unexpected request for the virtual ZIP")
            throw RemoteLibraryError.invalidResponse
        }
        let range = first..<(end + 1)
        guard !range.overlaps(524_288..<524_025_856) else {
            XCTFail("Fetched the untouched payload region: \(range)")
            throw RemoteLibraryError.invalidResponse
        }
        var bytes = Data(count: range.count)
        for (offset, fragment) in fragments {
            let overlap = range.clamped(to: offset..<(offset + fragment.count))
            if !overlap.isEmpty {
                bytes.replaceSubrange((overlap.lowerBound - first)..<(overlap.upperBound - first),
                                      with: fragment[(overlap.lowerBound - offset)..<(overlap.upperBound - offset)])
            }
        }
        transfers.append(range)
        return RemoteHTTPStreamedResponse(
            response: .init(statusCode: 206, url: request.url, headerFields: [
                "content-range": "bytes \(first)-\(end)/\(size)", "etag": "\"test-cbz\""
            ]), body: AsyncThrowingStream { continuation in
                continuation.yield(bytes)
                continuation.finish()
            }
        )
    }

    private struct Entry {
        let name: Data
        let offset: Int
        let bytes: Data
        let crc: UInt32

        init(_ name: String, offset: Int, bytes: Data, crc: UInt32) {
            self.name = Data(name.utf8)
            self.offset = offset
            self.bytes = bytes
            self.crc = crc
        }

        var local: Data {
            var header = Data()
            header.le32(0x04034b50)
            appendCommon(to: &header)
            return header + name + bytes
        }

        var central: Data {
            var header = Data()
            header.le32(0x02014b50)
            header.le16(20)
            appendCommon(to: &header)
            [0, 0, 0].forEach { header.le16($0) }
            header.le32(0)
            header.le32(UInt32(offset))
            return header + name
        }

        private func appendCommon(to header: inout Data) {
            [20, 0, 0].forEach { header.le16($0) } // Version, flags, method (stored).
            header.le32(0) // DOS timestamp.
            header.le32(crc)
            header.le32(UInt32(bytes.count))
            header.le32(UInt32(bytes.count))
            header.le16(UInt16(name.count))
            header.le16(0)
        }
    }
}

private extension Data {
    mutating func le16(_ value: UInt16) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func le32(_ value: UInt32) {
        le16(UInt16(truncatingIfNeeded: value))
        le16(UInt16(truncatingIfNeeded: value >> 16))
    }
}
