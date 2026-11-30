import ArchiveKit
import Foundation
import XCTest

final class ZipPathPropertyTests: XCTestCase {
    func testBoundedComponentGrammarAtTheDirectoryBoundary() throws {
        let atoms: [(String, Bool)] = [
            ("page", true), ("é", true), ("...", true), ("", false), (".", false), ("..", false),
            ("a\\b", false), ("a:b", false), ("a\u{0}b", false),
        ]
        let lists = atoms.map { [$0] } + atoms.flatMap { a in atoms.map { [a, $0] } }
        for components in lists {
            for trailingSlash in [false, true] {
                let path = components.map(\.0).joined(separator: "/") + (trailingSlash ? "/" : "")
                let source = ArchivePropertySource(try ZipFixture.make([.init(path)]))
                let prefix = !trailingSlash && components.count == 2 && components.last?.0 == ""
                    ? Array(components.dropLast()) : components
                let safe = prefix.allSatisfy(\.1)
                if safe {
                    let entries = try ZipArchiveReader(source: source, limits: .comicBook).listEntries()
                    XCTAssertEqual(entries.map(\.path), [path], String(reflecting: path))
                } else {
                    XCTAssertThrowsError(try ZipArchiveReader(source: source, limits: .comicBook), String(reflecting: path)) {
                        XCTAssertEqual($0 as? ArchiveOpenError, .unsafePath(path))
                    }
                }
            }
        }
    }

    func testLocalUnicodeOverridesRequireTrustedEncodingAndSafeConsistentPath() throws {
        let limits = ArchiveOpenLimits(maxEntryCount: 1, maxTotalUncompressedBytes: 1,
                                       maxPathBytes: 12, maxPathComponents: 2)
        let cases: [(path: String, fits: Bool)] = [
            ("café", true), ("cafe\u{301}", true), ("diff", true), ("a/b", true),
            ("../p", false), ("a/b/c", false), ("ééééééé", false),
        ]
        for authoritative in [false, true] {
            for central in [nil, "café"] as [String?] {
                for local in cases {
                    for trust in 0...2 {
                        var member = ZipFixture.Entry("raw", Data([42]))
                        if authoritative { member.flags = 0x0800 }
                        if let central { member.centralExtra = ZipFixture.unicodePath(central, original: member.name) }
                        member.localExtra = ZipFixture.unicodePath(local.path, original: member.name, validCRC: trust != 1)
                        if trust == 2 { member.localExtra[member.localExtra.count - 1] = 0xFF }
                        let reader = try ZipArchiveReader(source: ArchivePropertySource(ZipFixture.make([member])), limits: limits)
                        let entry = try XCTUnwrap(reader.listEntries().first)
                        let clue = "flag=\(authoritative) central=\(central ?? "nil") local=\(local.path) trust=\(trust)"
                        XCTAssertEqual(entry.path, authoritative ? "raw" : central ?? "raw", clue)
                        if authoritative || trust != 0 || (local.fits && (central == nil || central == local.path)) {
                            XCTAssertEqual(try reader.readEntry(id: entry.id, maxOutputBytes: 1), member.plain, clue)
                        } else {
                            XCTAssertThrowsError(try reader.readEntry(id: entry.id, maxOutputBytes: 1), clue) {
                                XCTAssertEqual($0 as? ArchiveReadError, .corruptedEntry, clue)
                            }
                        }
                    }
                }
            }
        }
    }

    @MainActor
    func testCanonicalAliasesNeverBecomeSeparateFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let aliases = [("ά\u{345}", "α\u{345}\u{301}"), ("café", "cafe\u{301}"), ("각", "각")]
        for (left, right) in aliases {
            for (first, second) in [(left, right), (right, left)] {
                for nested in [false, true] {
                    let a = nested ? "\(first)/p10.jpg" : "\(first).jpg"
                    let b = nested ? "\(second)/p10.jpg" : "\(second).jpg"
                    var x = ZipFixture.Entry(a), y = ZipFixture.Entry(b)
                    x.flags = 0x0800
                    y.flags = 0x0800
                    let bytes = try ZipFixture.make([x, y])
                    XCTAssertThrowsError(try ZipArchiveReader(source: ArchivePropertySource(bytes), limits: .comicBook)) {
                        XCTAssertEqual($0 as? ArchiveOpenError, .duplicatePath(b))
                    }

                    let url = directory.appendingPathComponent(UUID().uuidString)
                    let writer = try ZipArchiveWriter(destinationURL: url)
                    do {
                        try await writer.addData(Data(), path: a, compression: .stored)
                        try await writer.addData(Data(), path: b, compression: .stored)
                        XCTFail("Writer accepted both aliases: \(a), \(b)")
                    } catch {
                        XCTAssertEqual(error as? ArchiveOpenError, .duplicatePath(b))
                    }
                    await writer.cancel()
                    if nested {
                        XCTAssertTrue(ArchivePathOrder.areInIncreasingOrder("\(second)/p2.jpg", a))
                        XCTAssertFalse(ArchivePathOrder.areInIncreasingOrder(a, "\(second)/p2.jpg"))
                    }
                }
            }
        }
    }
}
