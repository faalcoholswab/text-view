import ArchiveKit
import Foundation
import XCTest

final class ArchiveDetectionPropertyTests: XCTestCase {
    func testMagicRecognitionAcrossEveryTruncationAndZIPMinimumSize() throws {
        let signatures: [([UInt8], ArchiveFormat)] = [
            ([0x50, 0x4B, 3, 4], .zip), ([0x50, 0x4B, 5, 6], .zip), ([0x50, 0x4B, 6, 6], .zip),
            ([0x50, 0x4B, 7, 8], .zip), ([0x50, 0x4B, 0x30, 0x30], .zip),
            ([0x52, 0x61, 0x72, 0x21, 0x1A, 7, 0], .rar4),
            ([0x52, 0x61, 0x72, 0x21, 0x1A, 7, 1, 0], .rar5),
            ([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C], .sevenZip),
        ]
        for (magic, format) in signatures {
            for length in 0...23 {
                let bytes = Data((magic + Array(repeating: 0xA5, count: 23)).prefix(length))
                let prefixFormat = length < magic.count ? nil : format
                let clue = "signature=\(magic) source length=\(length)"
                XCTAssertEqual(ArchiveFormatDetector.detect(prefix: bytes), prefixFormat, clue)
                XCTAssertEqual(try ArchiveFormatDetector.detect(source: ArchivePropertySource(bytes)),
                               format == .zip && length < 22 ? nil : prefixFormat, clue)
            }
            for position in magic.indices {
                var bytes = magic
                bytes[position] = 0xFF
                XCTAssertNil(ArchiveFormatDetector.detect(prefix: Data(bytes)), "changed byte \(position) of \(magic)")
            }
        }
    }

    func testEPUBMimetypeEvidenceMatrix() throws {
        let url = try epubURL(data: Data())
        let markerTypes: [(String, bareEPUB: Bool, contradicts: Bool)] = [
            ("application/epub+zip", true, false), (" APPLICATION/EPUB+ZIP; a=b ", false, false),
            ("application/zip", false, true), ("text/plain; a=b", false, true),
            ("application/octet-stream", false, true), ("not a media type", false, false), ("", false, false),
        ]
        for container in [false, true] {
            for location in [nil, "mimetype", "OEBPS/mimetype"] as [String?] {
                for method in [UInt16(0), 8] {
                    for stale in [false, true] {
                        for type in markerTypes {
                            var entries: [ZipFixture.Entry] = [.init("page.jpg", Data([1]))]
                            if container { entries.append(.init("META-INF/container.xml", Data("<container/>".utf8))) }
                            if let location {
                                var marker = ZipFixture.Entry(location, Data(type.0.utf8), method: method)
                                if stale { marker.declaredCRC = propertyCRC(marker.plain) ^ 1 }
                                entries.append(marker)
                            }
                            try ZipFixture.make(entries).write(to: url)
                            let trusted = location == "mimetype" && method == 0 && !stale
                            let expected = container ? !(trusted && type.contradicts) : trusted && type.bareEPUB
                            XCTAssertEqual(try ArchiveFormatDetector.isEPUB(fileURL: url), expected,
                                           "container=\(container) location=\(location ?? "nil") method=\(method) stale=\(stale) type=\(type.0)")
                        }
                    }
                }
            }
        }
    }

    func testEncodedSevenZipChecksEverySingleBitOfTheSubstreamDigest() throws {
        let decoded = Data([1, 0])
        let digest = propertyCRC(decoded)
        for position in -1..<32 {
            let claimed = position < 0 ? digest : digest ^ (1 << position)
            let streams = Data([0x17, 6, 0, 1, 9, 2, 0, 7, 0x0B, 1, 0, 1, 1, 0, 0x0C, 2, 0, 8, 0x0A, 1])
            let next = streams + propertyLE(claimed) + Data([0, 0])
            let fields = propertyLE(UInt64(decoded.count)) + propertyLE(UInt64(next.count)) + propertyLE(propertyCRC(next))
            let magic = Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0, 4])
            let source = ArchivePropertySource(magic + propertyLE(propertyCRC(fields)) + fields + decoded + next)
            if position < 0 {
                XCTAssertNoThrow(try SevenZipHeaderPreflight.validate(source: source, limits: .comicBook))
            } else {
                XCTAssertThrowsError(try SevenZipHeaderPreflight.validate(source: source, limits: .comicBook), "digest bit \(position)") {
                    XCTAssertEqual($0 as? ArchiveOpenError, .corruptedArchive)
                }
            }
        }
    }
}
