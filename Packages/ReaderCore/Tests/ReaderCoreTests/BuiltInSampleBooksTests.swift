import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import ReaderCore
import XCTest

final class BuiltInSampleBooksTests: XCTestCase {
    func testSamplesAreSmallDeterministicAndUseOnlyFreeFormats() {
        let files = BuiltInSampleBooks.generate()
        XCTAssertEqual(files, BuiltInSampleBooks.generate())
        XCTAssertEqual(Set(files.map(\.filename)).count, 6)
        XCTAssertEqual(files.filter { $0.filename.hasSuffix(".txt") }.count, 3)
        XCTAssertEqual(files.filter { $0.filename.hasSuffix(".epub") }.count, 3)
        XCTAssertLessThan(files.reduce(0) { $0 + $1.data.count }, 32 * 1024)
    }

    func testUTF8TextHasHeadingsAndProseInEachLanguage() throws {
        let files = BuiltInSampleBooks.generate().filter { $0.filename.hasSuffix(".txt") }
        let texts = try files.map { try XCTUnwrap(String(data: $0.data, encoding: .utf8)) }
        XCTAssertTrue(texts.contains { $0.contains("셋째 장") && $0.contains("우체통") })
        XCTAssertTrue(texts.contains { $0.contains("Chapter Three") && $0.contains("lantern") })
        XCTAssertTrue(texts.contains { $0.contains("第三章") && $0.contains("切符") })
    }

    func testStoredEPUBHasConsistentZIPRecordsAndNavigableXML() throws {
        var languages = Set<String>()
        for sample in BuiltInSampleBooks.generate() where sample.filename.hasSuffix(".epub") {
            let files = try unpack(sample.data)
            let container = try xml("META-INF/container.xml", in: files)
            let opfPath = try XCTUnwrap(container.attributes("rootfile").first?["full-path"])
            let opf = try xml(opfPath, in: files)
            let language = try XCTUnwrap(opf.text["dc:language"])
            languages.insert(language)
            XCTAssertEqual(opf.text["dc:title"], String(sample.filename.dropLast(".epub".count)))
            XCTAssertEqual(opf.attributes("package").first?["version"], "3.0")
            XCTAssertEqual(opf.attributes("spine").first?["page-progression-direction"], language == "ja" ? "rtl" : "ltr")

            let root = String(opfPath.prefix { $0 != "/" }) + "/"
            let items = opf.attributes("item")
            let references = opf.attributes("itemref")
            XCTAssertEqual(references.count, 3)
            let hrefs = try references.map { reference in
                try XCTUnwrap(items.first { $0["id"] == reference["idref"] }?["href"])
            }
            let navPath = try XCTUnwrap(items.first { $0["properties"] == "nav" }?["href"])
            let nav = try xml(root + navPath, in: files)
            XCTAssertEqual(nav.attributes("a").compactMap { $0["href"] }, hrefs)
            let tocID = try XCTUnwrap(opf.attributes("spine").first?["toc"])
            let ncxPath = try XCTUnwrap(items.first { $0["id"] == tocID }?["href"])
            let ncx = try xml(root + ncxPath, in: files)
            XCTAssertEqual(ncx.attributes("content").compactMap { $0["src"] }, hrefs)
            XCTAssertEqual(ncx.attributes("navPoint").count, 3)
            for href in hrefs {
                let chapter = try xml(root + href, in: files)
                XCTAssertEqual(chapter.attributes("html").first?["xml:lang"], language)
                XCTAssertEqual(chapter.attributes("h1").count, 1)
                XCTAssertGreaterThanOrEqual(chapter.attributes("p").count, 2)
                XCTAssertEqual(chapter.text["style"]?.contains("vertical-rl") == true, language == "ja")
            }
        }
        XCTAssertEqual(languages, ["ko", "en", "ja"])
    }

    private enum InvalidZIP: Error { case record }

    /// Read via the central directory and cross-check each local header independently.
    private func unpack(_ data: Data) throws -> [String: Data] {
        let bytes = Array(data)
        func slice(_ offset: Int, _ length: Int) throws -> ArraySlice<UInt8> {
            guard offset >= 0, length >= 0, offset <= bytes.count, length <= bytes.count - offset else {
                throw InvalidZIP.record
            }
            return bytes[offset..<(offset + length)]
        }
        func value(_ offset: Int, _ length: Int = 2) throws -> Int {
            try slice(offset, length).enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
        }

        let end = bytes.count - 22
        XCTAssertEqual(try value(end, 4), 0x06054B50)
        XCTAssertEqual(try value(end + 20), 0)
        let entryCount = try value(end + 10)
        XCTAssertEqual(try value(end + 8), entryCount)
        let centralSize = try value(end + 12, 4)
        var cursor = try value(end + 16, 4)
        let centralStart = cursor
        XCTAssertEqual(cursor + centralSize, end)
        XCTAssertEqual(entryCount, 8)
        var files: [String: Data] = [:]
        var nextLocal = 0
        for i in 0..<entryCount {
            XCTAssertEqual(try value(cursor, 4), 0x02014B50)
            XCTAssertEqual(try value(cursor + 8), 0)
            XCTAssertEqual(try value(cursor + 10), 0)
            let crc = try value(cursor + 16, 4)
            let size = try value(cursor + 24, 4)
            XCTAssertEqual(try value(cursor + 20, 4), size)
            let nameLength = try value(cursor + 28)
            let extra = try value(cursor + 30)
            let comment = try value(cursor + 32)
            let local = try value(cursor + 42, 4)
            let name = try XCTUnwrap(String(bytes: slice(cursor + 46, nameLength), encoding: .utf8))
            XCTAssertEqual(local, nextLocal)
            XCTAssertEqual(try value(local, 4), 0x04034B50)
            XCTAssertEqual(try slice(local + 4, 26), try slice(cursor + 6, 26))
            XCTAssertEqual(try slice(local + 30, nameLength), try slice(cursor + 46, nameLength))
            let payload = try slice(local + 30 + nameLength, size)
            if i == 0 {
                XCTAssertEqual(name, "mimetype")
                XCTAssertEqual(extra, 0)
                XCTAssertEqual(String(bytes: payload, encoding: .utf8), "application/epub+zip")
                XCTAssertEqual(crc, 0x2CAB616F)
            }
            var checksum: UInt32 = 0xFFFFFFFF
            // MSB-first polynomial with reflected inputs and result, independent of the ZIP writer.
            for byte in payload {
                for bit in 0..<8 {
                    let incoming = UInt32((byte >> bit) & 1)
                    let feedback = (checksum >> 31) ^ incoming
                    checksum <<= 1
                    if feedback != 0 { checksum ^= 0x04C11DB7 }
                }
            }
            let reflected = (0..<32).reduce(UInt32(0)) { ($0 << 1) | ((checksum >> $1) & 1) }
            XCTAssertEqual(crc, Int(~reflected))
            XCTAssertNil(files.updateValue(Data(payload), forKey: name))
            nextLocal = payload.endIndex
            cursor += 46 + nameLength + extra + comment
        }
        XCTAssertEqual(nextLocal, centralStart)
        XCTAssertEqual(cursor, end)
        return files
    }

    private func xml(_ path: String, in files: [String: Data]) throws -> XMLCapture {
        let capture = XMLCapture()
        let parser = XMLParser(data: try XCTUnwrap(files[path], path))
        parser.delegate = capture
        XCTAssertTrue(parser.parse(), "\(path): \(String(describing: parser.parserError))")
        return capture
    }
}

private final class XMLCapture: NSObject, XMLParserDelegate {
    private var elements: [String: [[String: String]]] = [:]
    private var stack = [String]()
    private(set) var text: [String: String] = [:]

    func attributes(_ name: String) -> [[String: String]] { elements[name, default: []] }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        elements[elementName, default: []].append(attributeDict)
        stack.append(elementName)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if let name = stack.last { text[name, default: ""].append(string) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }
}
