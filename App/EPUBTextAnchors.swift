import ArchiveKit
import Foundation

/// Text-only paragraphs that keep the source document's link targets.
///
/// `EPUBTextExtractor` (which also builds the search index) reports text only, so before
/// extracting, a private marker is placed in front of every start tag that carries an `id`,
/// `xml:id`, or (on `<a>`) a `name`. The markers come out inside the paragraphs, are removed again,
/// and tell which paragraph each anchor starts. Removing a marker restores the extractor's own
/// spacing (it never emits leading, trailing, or doubled spaces), so the paragraphs equal those of
/// an unmarked extraction and search occurrences still line up with the generated page.
enum EPUBTextAnchors {
    struct Extraction: Sendable {
        let paragraphs: [String]
        /// Anchor names by the paragraph they start; `paragraphs.count` means after the last one.
        let anchors: [Int: [String]]
    }

    /// Call off the main actor; checks cancellation.
    static func extract(fromMarkup source: [UInt8]) throws -> Extraction {
        // Scanned as UTF-8, exactly as the extractor's tokenizer sees it after its own transcoding.
        let bytes = utf8(source)
        var scanner = Scanner(bytes: bytes)
        let marked = try scanner.mark()
        guard !scanner.names.isEmpty else {
            return Extraction(paragraphs: try EPUBTextExtractor.paragraphs(fromMarkup: Data(bytes), maxCharacters: .max),
                              anchors: [:])
        }
        let raw = try EPUBTextExtractor.paragraphs(fromMarkup: Data(marked), maxCharacters: .max)
        return strip(raw, names: scanner.names)
    }

    // MARK: Markers

    // These noncharacters are valid scalar values but Swift rejects them in string literals.
    private static let open = Unicode.Scalar(0xFDD0)!
    private static let close = Unicode.Scalar(0xFDD1)!

    private static func marker(_ number: Int) -> [UInt8] {
        Array((String(open) + String(number) + String(close)).utf8)
    }

    private static func strip(_ raw: [String], names: [[String]]) -> Extraction {
        var paragraphs: [String] = []
        var anchors: [Int: [String]] = [:]
        var seen = Set<String>()
        // Anchors whose marker formed a paragraph of its own belong to the next real paragraph.
        var waiting: [String] = []

        func register(_ found: [String], at paragraph: Int) {
            for name in found where seen.insert(name).inserted {
                anchors[paragraph, default: []].append(name)
            }
        }

        for paragraph in raw {
            let scalars = Array(paragraph.unicodeScalars)
            var output = String.UnicodeScalarView()
            var found: [String] = []
            var index = 0
            while index < scalars.count {
                let scalar = scalars[index]
                if scalar == open, let (number, end) = markerNumber(in: scalars, from: index + 1),
                   names.indices.contains(number) {
                    found += names[number]
                    index = end
                    continue
                }
                if scalar == " ", output.isEmpty || output.last == " " {
                    index += 1
                    continue
                }
                output.append(scalar)
                index += 1
            }
            while output.last == " " { output.removeLast() }
            let ids = waiting + found
            if output.isEmpty {
                waiting = ids
                continue
            }
            waiting = []
            register(ids, at: paragraphs.count)
            paragraphs.append(String(output))
        }
        register(waiting, at: paragraphs.count)
        return Extraction(paragraphs: paragraphs, anchors: anchors)
    }

    /// The marker number and the index just past its closing scalar.
    private static func markerNumber(in scalars: [Unicode.Scalar], from start: Int) -> (Int, Int)? {
        var value = 0
        var index = start
        while index < scalars.count, index - start < 9, (0x30...0x39).contains(scalars[index].value) {
            value = value * 10 + Int(scalars[index].value - 0x30)
            index += 1
        }
        guard index > start, index < scalars.count, scalars[index] == close else { return nil }
        return (value, index + 1)
    }

    /// UTF-16 (byte order mark, or `<?` sniffed without one) decoded to UTF-8 with the same rules
    /// as ArchiveKit's markup decoding; a UTF-8 byte order mark is dropped; anything else is kept.
    private static func utf8(_ bytes: [UInt8]) -> [UInt8] {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { return Array(bytes.dropFirst(3)) }
        let bigEndian: Bool
        let body: ArraySlice<UInt8>
        if bytes.starts(with: [0xFE, 0xFF]) {
            bigEndian = true
            body = bytes.dropFirst(2)
        } else if bytes.starts(with: [0xFF, 0xFE]) {
            bigEndian = false
            body = bytes.dropFirst(2)
        } else if bytes.starts(with: [0x00, 0x3C, 0x00, 0x3F]) {
            bigEndian = true
            body = bytes[...]
        } else if bytes.starts(with: [0x3C, 0x00, 0x3F, 0x00]) {
            bigEndian = false
            body = bytes[...]
        } else {
            return bytes
        }
        var units: [UInt16] = []
        units.reserveCapacity(body.count / 2)
        var index = body.startIndex
        while index + 1 < body.endIndex {
            let first = UInt16(body[index]), second = UInt16(body[index + 1])
            units.append(bigEndian ? first << 8 | second : second << 8 | first)
            index += 2
        }
        return Array(String(decoding: units, as: UTF16.self).utf8)
    }

    // MARK: Scanning

    /// Walks the markup with the same tag, comment, declaration, and raw-text rules as ArchiveKit's
    /// tokenizer, so every marker lands in front of a start tag the extractor also sees.
    private struct Scanner {
        let bytes: [UInt8]
        var index = 0
        var names: [[String]] = []

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        mutating func mark() throws -> [UInt8] {
            var output: [UInt8] = []
            output.reserveCapacity(bytes.count + 256)
            var copied = 0
            var steps = 0
            while index < bytes.count {
                steps += 1
                if steps & 0xFFFF == 0 { try Task.checkCancellation() }
                guard bytes[index] == 0x3C else {
                    index += 1
                    continue
                }
                let next = byte(at: index + 1)
                if next == 0x21 {
                    if hasPrefix("<!--", at: index) {
                        index = find(Array("-->".utf8), from: index + 4).map { $0 + 3 } ?? bytes.count
                    } else if hasPrefix("<![CDATA[", at: index) {
                        index = find(Array("]]>".utf8), from: index + 9).map { $0 + 3 } ?? bytes.count
                    } else {
                        skipDeclaration()
                    }
                } else if next == 0x3F {
                    index = find(Array("?>".utf8), from: index + 2).map { $0 + 2 } ?? bytes.count
                } else if next == 0x2F {
                    index = find([0x3E], from: index + 2).map { $0 + 1 } ?? bytes.count
                } else if let next, Self.isNameStart(next) {
                    let tagStart = index
                    let tag = scanStartTag()
                    if !tag.anchors.isEmpty {
                        output.append(contentsOf: bytes[copied..<tagStart])
                        copied = tagStart
                        output.append(contentsOf: EPUBTextAnchors.marker(names.count))
                        names.append(tag.anchors)
                    }
                    if !tag.selfClosing, tag.localName == "script" || tag.localName == "style" {
                        skipRawText(until: tag.name)
                    }
                } else {
                    index += 1
                }
            }
            output.append(contentsOf: bytes[copied...])
            return output
        }

        private func byte(at position: Int) -> UInt8? {
            position < bytes.count ? bytes[position] : nil
        }

        private func hasPrefix(_ prefix: String, at position: Int) -> Bool {
            var offset = position
            for expected in prefix.utf8 {
                guard offset < bytes.count, Self.lower(bytes[offset]) == Self.lower(expected) else { return false }
                offset += 1
            }
            return true
        }

        private func find(_ needle: [UInt8], from start: Int) -> Int? {
            guard !needle.isEmpty, start <= bytes.count - needle.count else { return nil }
            var position = start
            while position <= bytes.count - needle.count {
                if bytes[position] == needle[0] {
                    var offset = 1
                    while offset < needle.count, bytes[position + offset] == needle[offset] { offset += 1 }
                    if offset == needle.count { return position }
                }
                position += 1
            }
            return nil
        }

        private mutating func skipDeclaration() {
            var position = index + 2
            var quote: UInt8?
            var depth = 0
            while position < bytes.count {
                let current = bytes[position]
                position += 1
                if let open = quote {
                    if current == open { quote = nil }
                } else if current == 0x22 || current == 0x27 {
                    quote = current
                } else if current == 0x5B {
                    depth += 1
                } else if current == 0x5D {
                    depth = max(0, depth - 1)
                } else if current == 0x3E, depth == 0 {
                    break
                }
            }
            index = position
        }

        private mutating func skipRawText(until name: String) {
            var position = index
            while position < bytes.count {
                if bytes[position] == 0x3C, byte(at: position + 1) == 0x2F, hasPrefix(name, at: position + 2) {
                    let after = byte(at: position + 2 + name.utf8.count)
                    if after == nil || after == 0x3E || after == 0x2F || Self.isSpace(after!) { break }
                }
                position += 1
            }
            index = position
        }

        private mutating func scanName() -> String {
            let start = index
            while index < bytes.count {
                let current = bytes[index]
                if Self.isSpace(current) || current == 0x2F || current == 0x3E || current == 0x3D { break }
                index += 1
            }
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }

        private mutating func skipSpaces() {
            while index < bytes.count, Self.isSpace(bytes[index]) { index += 1 }
        }

        private mutating func scanStartTag() -> (name: String, localName: String, anchors: [String], selfClosing: Bool) {
            index += 1
            let name = scanName()
            let localName = Self.localName(of: name)
            var anchors: [String] = []
            var selfClosing = false
            while index < bytes.count {
                skipSpaces()
                guard index < bytes.count else { break }
                let current = bytes[index]
                if current == 0x3E {
                    index += 1
                    break
                }
                if current == 0x2F {
                    index += 1
                    if byte(at: index) == 0x3E {
                        selfClosing = true
                        index += 1
                        break
                    }
                    continue
                }
                if current == 0x3D {
                    index += 1
                    continue
                }
                let attribute = scanName()
                skipSpaces()
                guard byte(at: index) == 0x3D else { continue }
                index += 1
                skipSpaces()
                let value = scanAttributeValue()
                let attributeLocal = Self.localName(of: attribute)
                let isAnchor = attributeLocal == "id" || (attributeLocal == "name" && localName == "a")
                if isAnchor, !value.isEmpty, anchors.count < 8 { anchors.append(value) }
            }
            return (name, localName, anchors, selfClosing)
        }

        private mutating func scanAttributeValue() -> String {
            guard index < bytes.count else { return "" }
            let quote = bytes[index]
            let start: Int
            let end: Int
            if quote == 0x22 || quote == 0x27 {
                index += 1
                start = index
                while index < bytes.count, bytes[index] != quote { index += 1 }
                end = index
                if index < bytes.count { index += 1 }
            } else {
                start = index
                while index < bytes.count, !Self.isSpace(bytes[index]), bytes[index] != 0x3E { index += 1 }
                end = index
            }
            guard end - start <= 512 else { return "" }
            return Self.decodeEntities(String(decoding: bytes[start..<end], as: UTF8.self))
        }

        /// The predefined XML entities and numeric references; ids rarely hold anything else.
        private static func decodeEntities(_ value: String) -> String {
            guard value.contains("&") else { return value }
            var result = ""
            var rest = Substring(value)
            while let amp = rest.firstIndex(of: "&") {
                result += rest[..<amp]
                let tail = rest[amp...]
                guard let semicolon = tail.prefix(12).firstIndex(of: ";") else {
                    result += "&"
                    rest = rest[rest.index(after: amp)...]
                    continue
                }
                let entity = tail[tail.index(after: amp)..<semicolon]
                var replacement: String?
                switch entity {
                case "amp": replacement = "&"
                case "lt": replacement = "<"
                case "gt": replacement = ">"
                case "quot": replacement = "\""
                case "apos": replacement = "'"
                default:
                    if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                        replacement = UInt32(entity.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String($0) }
                    } else if entity.hasPrefix("#") {
                        replacement = UInt32(entity.dropFirst()).flatMap(Unicode.Scalar.init).map { String($0) }
                    }
                }
                if let replacement {
                    result += replacement
                    rest = rest[rest.index(after: semicolon)...]
                } else {
                    result += "&"
                    rest = rest[rest.index(after: amp)...]
                }
            }
            return result + rest
        }

        private static func localName(of name: String) -> String {
            (name.split(separator: ":", omittingEmptySubsequences: false).last.map(String.init) ?? name).lowercased()
        }

        private static func lower(_ byte: UInt8) -> UInt8 {
            (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
        }

        private static func isSpace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C
        }

        private static func isNameStart(_ byte: UInt8) -> Bool {
            (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || byte == 0x5F || byte == 0x3A || byte >= 0x80
        }
    }
}
