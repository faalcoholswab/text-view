import Foundation

// A small tolerant tokenizer shared by every EPUB document reader. It never
// expands DTD-declared or external entities, so XXE and entity-expansion
// bombs cannot occur, and it behaves identically on Linux and Apple platforms.

struct MarkupAttribute: Sendable, Hashable {
    /// Qualified name as written, e.g. `epub:type`.
    let name: String
    /// ASCII-lowercased name without its namespace prefix.
    let localName: String
    /// Entity-decoded value.
    let value: String
}

struct MarkupTag: Sendable, Hashable {
    let name: String
    let localName: String
    let attributes: [MarkupAttribute]
    let selfClosing: Bool

    func attribute(_ localName: String) -> String? {
        attributes.first { $0.localName == localName }?.value
    }
}

enum MarkupToken: Sendable, Hashable {
    case startTag(MarkupTag)
    case endTag(localName: String)
    /// Entity-decoded character data, or raw CDATA / raw-text element content.
    case text(String)
}

enum MarkupDecoding {
    /// UTF-8 bytes of a document: strips a UTF-8 BOM and transcodes UTF-16 (BOM or `<?` sniffed).
    static func utf8Bytes(_ data: Data) -> [UInt8] {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return [UInt8](data.dropFirst(3)) }
        let bytes = [UInt8](data)
        if bytes.starts(with: [0xFE, 0xFF]) { return utf16(bytes.dropFirst(2), bigEndian: true) }
        if bytes.starts(with: [0xFF, 0xFE]) { return utf16(bytes.dropFirst(2), bigEndian: false) }
        if bytes.starts(with: [0x00, 0x3C, 0x00, 0x3F]) { return utf16(bytes[...], bigEndian: true) }
        if bytes.starts(with: [0x3C, 0x00, 0x3F, 0x00]) { return utf16(bytes[...], bigEndian: false) }
        return bytes
    }

    private static func utf16(_ bytes: ArraySlice<UInt8>, bigEndian: Bool) -> [UInt8] {
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count / 2)
        var index = bytes.startIndex
        while index + 1 < bytes.endIndex {
            let first = UInt16(bytes[index]), second = UInt16(bytes[index + 1])
            units.append(bigEndian ? first << 8 | second : second << 8 | first)
            index += 2
        }
        return Array(String(decoding: units, as: UTF16.self).utf8)
    }
}

struct MarkupTokenizer {
    /// Attributes beyond this count in one tag are scanned but dropped, so a single
    /// tag cannot allocate an attribute per byte of the document.
    static let defaultMaxAttributesPerTag = 256

    private let bytes: [UInt8]
    private var index = 0
    private let rawTextElements: Set<String>
    private let maxAttributesPerTag: Int
    /// Qualified name of the open raw-text element; its own close tag ends the raw text.
    private var pendingRawText: String?
    /// Set once a tag, comment, CDATA section, declaration, processing instruction or quoted
    /// attribute value ran into EOF unterminated (tolerated, but not well-formed).
    private(set) var reachedTruncatedMarkup = false
    /// Strict mode: exact source bytes of the latest start / end tag's qualified name, compared
    /// byte-for-byte (XML names are case-sensitive and not canonically equivalent).
    private let recordsNameBytes: Bool
    private(set) var lastStartTagNameBytes: [UInt8] = []
    private(set) var lastEndTagNameBytes: [UInt8] = []
    /// Strict mode: set once an end tag holds anything but XML whitespace between its name and `>`.
    private(set) var sawMalformedEndTag = false
    /// Non-nil when the XML reference/attribute rules are checked (see `XMLConformance`).
    private(set) var conformance: XMLConformance?
    /// Every scanned attribute, kept or dropped, is charged here; over the cap → `BudgetExceeded`.
    private let maxScannedAttributes: Int
    private var scannedAttributes = 0

    /// `budget` caps scanned attributes (`maxAttributes`) and, with `checksXMLConformance`, the
    /// name bytes the conformance checks hold (`maxTextBytes`).
    init(
        bytes: [UInt8], rawTextElements: Set<String> = [], maxAttributesPerTag: Int = defaultMaxAttributesPerTag,
        strict: Bool = false, checksXMLConformance: Bool = false, budget: MarkupElement.Budget? = nil
    ) {
        self.bytes = bytes
        self.rawTextElements = rawTextElements
        self.maxAttributesPerTag = maxAttributesPerTag
        recordsNameBytes = strict
        maxScannedAttributes = budget?.maxAttributes ?? .max
        conformance = checksXMLConformance ? XMLConformance(maxNameBytes: budget?.maxTextBytes ?? .max) : nil
    }

    init(
        data: Data, rawTextElements: Set<String> = [], maxAttributesPerTag: Int = defaultMaxAttributesPerTag,
        strict: Bool = false, checksXMLConformance: Bool = false, budget: MarkupElement.Budget? = nil
    ) {
        self.init(bytes: MarkupDecoding.utf8Bytes(data), rawTextElements: rawTextElements,
                  maxAttributesPerTag: maxAttributesPerTag, strict: strict,
                  checksXMLConformance: checksXMLConformance, budget: budget)
    }

    /// Throws `CancellationError` from inside long scans (text runs, comments, raw text, names).
    mutating func next(discardText: Bool = false) throws -> MarkupToken? {
        if let raw = pendingRawText {
            pendingRawText = nil
            if let text = try scanRawText(until: raw) { return .text(text) }
        }
        while index < bytes.count {
            guard bytes[index] == Byte.lessThan else { return .text(try scanText(discard: discardText)) }
            let next = byte(at: index + 1)
            if next == Byte.exclamation {
                if hasPrefix("<!--", at: index) {
                    try skip(past: Array("-->".utf8), from: index + 4)
                } else if hasPrefix("<![CDATA[", at: index) {
                    let start = index + 9
                    let found = try find(Array("]]>".utf8), from: start)
                    if found == nil { reachedTruncatedMarkup = true }
                    let end = found ?? bytes.count
                    index = min(end + 3, bytes.count)
                    return .text(discardText ? "" : String(decoding: bytes[start..<end], as: UTF8.self))
                } else {
                    try skipDeclaration()
                }
            } else if next == Byte.question {
                try skip(past: Array("?>".utf8), from: index + 2)
            } else if next == Byte.slash {
                if let first = byte(at: index + 2), Self.isNameStart(first) {
                    return .endTag(localName: try scanEndTag())
                }
                conformance?.violated = true
                try skip(past: [Byte.greaterThan], from: index + 2)
            } else if let next, Self.isNameStart(next) {
                return .startTag(try scanStartTag())
            } else {
                conformance?.violated = true
                index += 1
                return .text("<")
            }
        }
        return nil
    }

    // MARK: Scanning

    /// Polled every 64 KiB of a single scan.
    @inline(__always)
    private static func checkpoint(_ position: Int) throws {
        if position & 0xFFFF == 0 { try Task.checkCancellation() }
    }

    private func byte(at position: Int) -> UInt8? {
        position < bytes.count ? bytes[position] : nil
    }

    private func hasPrefix(_ prefix: String, at position: Int) -> Bool {
        var offset = position
        for expected in prefix.utf8 {
            guard offset < bytes.count, Self.asciiLower(bytes[offset]) == Self.asciiLower(expected) else { return false }
            offset += 1
        }
        return true
    }

    private func find(_ needle: [UInt8], from start: Int) throws -> Int? {
        guard !needle.isEmpty, start <= bytes.count - needle.count else { return nil }
        var position = start
        let last = bytes.count - needle.count
        while position <= last {
            try Self.checkpoint(position)
            if bytes[position] == needle[0] {
                var offset = 1
                while offset < needle.count, bytes[position + offset] == needle[offset] { offset += 1 }
                if offset == needle.count { return position }
            }
            position += 1
        }
        return nil
    }

    private mutating func skip(past terminator: [UInt8], from start: Int) throws {
        if let end = try find(terminator, from: start) {
            index = end + terminator.count
        } else {
            index = bytes.count
            reachedTruncatedMarkup = true
        }
    }

    /// `<!DOCTYPE …>` and other declarations, including a bracketed internal subset,
    /// are skipped without interpreting any entity declarations.
    private mutating func skipDeclaration() throws {
        let start = index
        defer {
            if conformance != nil {
                if Array("<!DOCTYPE".utf8).elementsEqual(bytes[start..<min(start + 9, bytes.count)]) {
                    conformance?.readDoctype(bytes[start..<index])
                } else {
                    conformance?.violated = true
                }
            }
        }
        var position = index + 2
        var quote: UInt8?
        var depth = 0
        var terminated = false
        defer { if !terminated { reachedTruncatedMarkup = true } }
        while position < bytes.count {
            try Self.checkpoint(position)
            let current = bytes[position]
            position += 1
            if let open = quote {
                if current == open { quote = nil }
            } else if current == Byte.doubleQuote || current == Byte.singleQuote {
                quote = current
            } else if current == Byte.openBracket {
                depth += 1
            } else if current == Byte.closeBracket {
                depth = max(0, depth - 1)
            } else if current == Byte.greaterThan, depth == 0 {
                terminated = true
                break
            }
        }
        index = position
    }

    private mutating func scanText(discard: Bool = false) throws -> String {
        let start = index
        while index < bytes.count, bytes[index] != Byte.lessThan {
            try Self.checkpoint(index)
            index += 1
        }
        try conformance?.checkReferences(bytes[start..<index], inAttribute: false)
        return discard ? "" : MarkupEntities.decode(bytes[start..<index])
    }

    private mutating func scanRawText(until name: String) throws -> String? {
        let start = index
        var position = index
        while position < bytes.count {
            try Self.checkpoint(position)
            if bytes[position] == Byte.lessThan, byte(at: position + 1) == Byte.slash,
               hasPrefix(name, at: position + 2) {
                let after = byte(at: position + 2 + name.utf8.count)
                if after == nil || after == Byte.greaterThan || after == Byte.slash || Self.isSpace(after!) { break }
            }
            position += 1
        }
        index = position
        return position > start ? String(decoding: bytes[start..<position], as: UTF8.self) : nil
    }

    private mutating func scanName() throws -> String {
        let start = index
        while index < bytes.count {
            try Self.checkpoint(index)
            let current = bytes[index]
            if Self.isSpace(current) || current == Byte.slash || current == Byte.greaterThan || current == Byte.equals {
                break
            }
            index += 1
        }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private mutating func skipSpaces() throws {
        while index < bytes.count, Self.isSpace(bytes[index]) {
            try Self.checkpoint(index)
            index += 1
        }
    }

    private mutating func scanEndTag() throws -> String {
        index += 2
        let nameStart = index
        let name = try scanName()
        if recordsNameBytes {
            lastEndTagNameBytes = Array(bytes[nameStart..<index])
            // XML allows only whitespace between an end tag's name and `>`.
            while index < bytes.count, Self.isXMLSpace(bytes[index]) {
                try Self.checkpoint(index)
                index += 1
            }
            if byte(at: index) == Byte.greaterThan {
                index += 1
                return Self.localName(of: name)
            }
            sawMalformedEndTag = true
        }
        try skip(past: [Byte.greaterThan], from: index)
        return Self.localName(of: name)
    }

    private mutating func scanStartTag() throws -> MarkupTag {
        index += 1
        let nameStart = index
        let name = try scanName()
        if recordsNameBytes { lastStartTagNameBytes = Array(bytes[nameStart..<index]) }
        var attributes: [MarkupAttribute] = []
        var selfClosing = false
        var terminated = false
        // Conformance checks: exact bytes of every qualified attribute name, including dropped ones.
        var seenAttributeNames: Set<[UInt8]> = []
        conformance?.sawElement = true
        while index < bytes.count {
            try skipSpaces()
            guard index < bytes.count else { break }
            let current = bytes[index]
            if current == Byte.greaterThan {
                index += 1
                terminated = true
                break
            }
            if current == Byte.slash {
                index += 1
                if byte(at: index) == Byte.greaterThan {
                    selfClosing = true
                    terminated = true
                    index += 1
                    break
                }
                conformance?.violated = true
                continue
            }
            if current == Byte.equals {
                conformance?.violated = true
                index += 1
                continue
            }
            scannedAttributes += 1
            guard scannedAttributes <= maxScannedAttributes else { throw MarkupElement.BudgetExceeded() }
            let keep = attributes.count < maxAttributesPerTag
            let attributeStart = index
            let attributeName = try scanName()
            if conformance != nil {
                let nameBytes = Array(bytes[attributeStart..<index])
                // Charged before insertion, so the set never outgrows the budget.
                guard conformance?.reserveNameBytes(nameBytes.count) == true else { throw MarkupElement.BudgetExceeded() }
                if !seenAttributeNames.insert(nameBytes).inserted { conformance?.violated = true }
            }
            try skipSpaces()
            var value = ""
            if byte(at: index) == Byte.equals {
                index += 1
                try skipSpaces()
                value = try scanAttributeValue(decode: keep)
            } else {
                conformance?.violated = true
            }
            if keep {
                attributes.append(MarkupAttribute(
                    name: attributeName, localName: Self.localName(of: attributeName), value: value
                ))
            }
        }
        if !terminated { reachedTruncatedMarkup = true }
        let tag = MarkupTag(name: name, localName: Self.localName(of: name), attributes: attributes, selfClosing: selfClosing)
        if !selfClosing, rawTextElements.contains(tag.localName) { pendingRawText = tag.name }
        return tag
    }

    private mutating func scanAttributeValue(decode: Bool) throws -> String {
        guard index < bytes.count else { return "" }
        let quote = bytes[index]
        let start: Int
        if quote == Byte.doubleQuote || quote == Byte.singleQuote {
            index += 1
            start = index
            while index < bytes.count, bytes[index] != quote {
                try Self.checkpoint(index)
                index += 1
            }
            try conformance?.checkReferences(bytes[start..<index], inAttribute: true)
            let value = decode ? MarkupEntities.decode(bytes[start..<index]) : ""
            if index < bytes.count { index += 1 } else { reachedTruncatedMarkup = true }
            return value
        }
        conformance?.violated = true
        start = index
        while index < bytes.count, !Self.isSpace(bytes[index]), bytes[index] != Byte.greaterThan {
            try Self.checkpoint(index)
            index += 1
        }
        return decode ? MarkupEntities.decode(bytes[start..<index]) : ""
    }

    // MARK: Character classes

    static func localName(of name: String) -> String {
        let utf8 = name.utf8
        let start = utf8.lastIndex(of: 0x3A).map { utf8.index(after: $0) } ?? utf8.startIndex
        let slice = utf8[start...]
        guard slice.contains(where: { (0x41...0x5A).contains($0) }) else {
            return start == utf8.startIndex ? name : String(name[start...])
        }
        return String(decoding: slice.map(asciiLower), as: UTF8.self)
    }

    static func asciiLower(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
    }

    /// XML `S`: space, tab, CR, LF (no form feed).
    static func isXMLSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C
    }

    private static func isNameStart(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || byte == 0x5F || byte == 0x3A || byte >= 0x80
    }

    private enum Byte {
        static let lessThan: UInt8 = 0x3C
        static let greaterThan: UInt8 = 0x3E
        static let exclamation: UInt8 = 0x21
        static let question: UInt8 = 0x3F
        static let slash: UInt8 = 0x2F
        static let equals: UInt8 = 0x3D
        static let doubleQuote: UInt8 = 0x22
        static let singleQuote: UInt8 = 0x27
        static let openBracket: UInt8 = 0x5B
        static let closeBracket: UInt8 = 0x5D
    }
}

/// XML rules beyond tag balance that a WebKit XML parse enforces: unique attribute names,
/// quoted attribute values without `<`, no stray `<` / `</` / `=` / `/`, no declaration other than
/// one `<!DOCTYPE` before the root, and well-formed references to declared entities. Only the five
/// predefined entities are declared unless the DOCTYPE carries an XHTML public identifier WebKit
/// maps to its built-in XHTML entity set (the 253 XHTML 1.0 lat1/symbol/special names, see
/// `MarkupEntities.xhtml`), or the internal subset declares the name. Names and identifiers are
/// compared byte-for-byte. Nothing is expanded.
struct XMLConformance: Sendable {
    static let predefinedEntities: Set<[UInt8]> = Set(["amp", "lt", "gt", "quot", "apos"].map { Array($0.utf8) })
    static let xhtmlEntities: Set<[UInt8]> = Set(MarkupEntities.xhtml.keys.map { Array($0.utf8) })
    static let xhtmlPublicIdentifiers: Set<[UInt8]> = Set([
        "-//W3C//DTD XHTML 1.0 Transitional//EN",
        "-//W3C//DTD XHTML 1.0 Strict//EN",
        "-//W3C//DTD XHTML 1.0 Frameset//EN",
        "-//W3C//DTD XHTML 1.1//EN",
        "-//W3C//DTD XHTML 1.1 plus MathML 2.0//EN",
        "-//W3C//DTD XHTML 1.1 plus MathML 2.0 plus SVG 1.1//EN",
        "-//W3C//DTD XHTML Basic 1.0//EN",
        "-//WAPFORUM//DTD XHTML Mobile 1.0//EN",
        "-//WAPFORUM//DTD XHTML Mobile 1.1//EN",
        "-//WAPFORUM//DTD XHTML Mobile 1.2//EN",
    ].map { Array($0.utf8) })

    var violated = false
    var sawElement = false
    /// Set when a DTD entity name did not fit `maxNameBytes`; the parse reports `BudgetExceeded`.
    private(set) var budgetExceeded = false
    private var sawDoctype = false
    private var usesXHTMLEntitySet = false
    private var declaredEntities: Set<[UInt8]> = []
    /// Bytes of attribute names and DTD entity names held by the checks, charged before insertion.
    private let maxNameBytes: Int
    private var nameBytes = 0

    init(maxNameBytes: Int) {
        self.maxNameBytes = maxNameBytes
    }

    mutating func reserveNameBytes(_ count: Int) -> Bool {
        guard count <= maxNameBytes - nameBytes else {
            budgetExceeded = true
            return false
        }
        nameBytes += count
        return true
    }

    /// `declaration` spans `<!DOCTYPE` through its closing `>`; one linear pass.
    mutating func readDoctype(_ declaration: ArraySlice<UInt8>) {
        guard !sawDoctype, !sawElement else {
            violated = true
            return
        }
        sawDoctype = true
        let end = declaration.endIndex
        var position = declaration.startIndex + 9
        func skipSpaces() {
            while position < end, MarkupTokenizer.isSpace(declaration[position]) { position += 1 }
        }
        func quotedLiteral() -> ArraySlice<UInt8>? {
            guard position < end, declaration[position] == 0x22 || declaration[position] == 0x27 else { return nil }
            let quote = declaration[position]
            let start = position + 1
            position = start
            while position < end, declaration[position] != quote { position += 1 }
            defer { position = min(position + 1, end) }
            return declaration[start..<position]
        }
        func hasPrefix(_ prefix: StaticString) -> Bool {
            let count = prefix.utf8CodeUnitCount
            guard position + count <= end else { return false }
            return prefix.withUTF8Buffer { declaration[position..<position + count].elementsEqual($0) }
        }
        skipSpaces()
        while position < end, !MarkupTokenizer.isSpace(declaration[position]),
              declaration[position] != 0x5B, declaration[position] != 0x3E { position += 1 }
        skipSpaces()
        if hasPrefix("PUBLIC") {
            position += 6
            skipSpaces()
            if let identifier = quotedLiteral() {
                usesXHTMLEntitySet = Self.xhtmlPublicIdentifiers.contains(Array(identifier))
            }
        }
        // Internal subset: general entity names declared by `<!ENTITY name …>`; quoted
        // literals and comments are skipped so their contents never declare anything.
        while position < end, declaration[position] != 0x5B {
            if quotedLiteral() == nil { position += 1 }
        }
        position += 1
        while position < end, declaration[position] != 0x5D {
            if quotedLiteral() != nil { continue }
            if hasPrefix("<!--") {
                position += 4
                while position < end, !hasPrefix("-->") { position += 1 }
                position += 3
            } else if hasPrefix("<!ENTITY") {
                position += 8
                skipSpaces()
                if position < end, declaration[position] == 0x25 {
                    position += 1  // parameter entity: not referable from content
                    continue
                }
                let start = position
                while position < end, Self.isNameByte(declaration[position]) { position += 1 }
                if position > start {
                    guard reserveNameBytes(position - start) else { return }
                    declaredEntities.insert(Array(declaration[start..<position]))
                }
            } else {
                position += 1
            }
        }
    }

    /// Validates every `&` reference in character data or a quoted attribute value; one linear pass.
    mutating func checkReferences(_ text: ArraySlice<UInt8>, inAttribute: Bool) throws {
        guard !violated else { return }
        let end = text.endIndex
        var position = text.startIndex
        while position < end {
            if position & 0xFFFF == 0 { try Task.checkCancellation() }
            let current = text[position]
            if inAttribute, current == 0x3C {
                violated = true
                return
            }
            guard current == 0x26 else {
                position += 1
                continue
            }
            position += 1
            if position < end, text[position] == 0x23 {
                position += 1
                let hex = position < end && text[position] == 0x78
                if hex { position += 1 }
                var value: UInt32 = 0, digits = 0
                while position < end, let digit = Self.digit(text[position], hex: hex) {
                    value = min(value * (hex ? 16 : 10) + digit, 0x110000)
                    digits += 1
                    position += 1
                }
                guard digits > 0, position < end, text[position] == 0x3B, Self.isXMLCharacter(value) else {
                    violated = true
                    return
                }
            } else {
                guard position < end, Self.isNameStartByte(text[position]) else {
                    violated = true
                    return
                }
                let start = position
                while position < end, Self.isNameByte(text[position]) { position += 1 }
                guard position < end, text[position] == 0x3B else {
                    violated = true
                    return
                }
                let name = Array(text[start..<position])
                guard Self.predefinedEntities.contains(name) || (usesXHTMLEntitySet && Self.xhtmlEntities.contains(name))
                        || declaredEntities.contains(name) else {
                    violated = true
                    return
                }
            }
            position += 1
        }
    }

    private static func digit(_ byte: UInt8, hex: Bool) -> UInt32? {
        switch byte {
        case 0x30...0x39: return UInt32(byte - 0x30)
        case 0x61...0x66 where hex: return UInt32(byte - 0x61 + 10)
        case 0x41...0x46 where hex: return UInt32(byte - 0x41 + 10)
        default: return nil
        }
    }

    private static func isXMLCharacter(_ value: UInt32) -> Bool {
        value == 0x9 || value == 0xA || value == 0xD || (0x20...0xD7FF).contains(value)
            || (0xE000...0xFFFD).contains(value) || (0x10000...0x10FFFF).contains(value)
    }

    /// ASCII name characters per XML; every non-ASCII UTF-8 byte is accepted.
    private static func isNameStartByte(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || byte == 0x5F || byte == 0x3A || byte >= 0x80
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        isNameStartByte(byte) || (0x30...0x39).contains(byte) || byte == 0x2D || byte == 0x2E
    }
}

enum MarkupEntities {
    /// Decodes predefined XML entities, numeric references and common HTML named
    /// entities. Unknown or unterminated references are kept literally.
    static func decode(_ bytes: ArraySlice<UInt8>) -> String {
        guard bytes.contains(0x26) else { return String(decoding: bytes, as: UTF8.self) }
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var position = bytes.startIndex
        while position < bytes.endIndex {
            let current = bytes[position]
            guard current == 0x26, let (replacement, length) = reference(in: bytes, at: position) else {
                output.append(current)
                position += 1
                continue
            }
            output.append(contentsOf: String(replacement).utf8)
            position += length
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func reference(in bytes: ArraySlice<UInt8>, at start: Int) -> (Character, Int)? {
        var position = start + 1
        let limit = min(bytes.endIndex, start + 34)
        guard position < limit else { return nil }
        if bytes[position] == 0x23 {
            position += 1
            var hex = false
            if position < limit, bytes[position] == 0x78 || bytes[position] == 0x58 {
                hex = true
                position += 1
            }
            var value: UInt32 = 0
            var digits = 0
            while position < limit, let digit = digitValue(bytes[position], hex: hex) {
                value = min(value &* (hex ? 16 : 10) &+ digit, 0x110000)
                digits += 1
                position += 1
            }
            guard digits > 0, position < limit, bytes[position] == 0x3B else { return nil }
            let scalar = value == 0 ? nil : Unicode.Scalar(value)
            return (Character(scalar ?? "\u{FFFD}"), position + 1 - start)
        }
        let nameStart = position
        while position < limit, isAlphanumeric(bytes[position]) { position += 1 }
        guard position > nameStart, position < limit, bytes[position] == 0x3B else { return nil }
        let name = String(decoding: bytes[nameStart..<position], as: UTF8.self)
        guard let character = xhtml[name] else { return nil }
        return (character, position + 1 - start)
    }

    private static func digitValue(_ byte: UInt8, hex: Bool) -> UInt32? {
        switch byte {
        case 0x30...0x39: return UInt32(byte - 0x30)
        case 0x61...0x66 where hex: return UInt32(byte - 0x61 + 10)
        case 0x41...0x46 where hex: return UInt32(byte - 0x41 + 10)
        default: return nil
        }
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    /// The XHTML 1.0 entity set: HTML 4 lat1 (96), symbol (124) and special (32) plus `apos` — 253
    /// names. Decoding and `XMLConformance`'s XHTML-doctype check share this one table.
    static let xhtml: [String: Character] = {
        var table: [(String, UInt32)] = []
        func run(_ first: UInt32, _ names: String, skipping skipped: Set<UInt32> = []) {
            var value = first
            for name in names.split(separator: " ") {
                while skipped.contains(value) { value += 1 }
                table.append((String(name), value))
                value += 1
            }
        }
        // HTMLlat1: U+00A0 … U+00FF in order.
        run(0xA0, """
        nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr \
        deg plusmn sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest \
        Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml \
        ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig \
        agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml \
        eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml
        """)
        // HTMLsymbol: Greek runs (U+03A2 is unassigned), then scattered code points.
        run(0x391, """
        Alpha Beta Gamma Delta Epsilon Zeta Eta Theta Iota Kappa Lambda Mu Nu Xi Omicron Pi Rho \
        Sigma Tau Upsilon Phi Chi Psi Omega
        """, skipping: [0x3A2])
        run(0x3B1, """
        alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho \
        sigmaf sigma tau upsilon phi chi psi omega
        """)
        table += [
            ("fnof", 402), ("thetasym", 977), ("upsih", 978), ("piv", 982),
            ("bull", 8226), ("hellip", 8230), ("prime", 8242), ("Prime", 8243), ("oline", 8254), ("frasl", 8260),
            ("weierp", 8472), ("image", 8465), ("real", 8476), ("trade", 8482), ("alefsym", 8501),
            ("larr", 8592), ("uarr", 8593), ("rarr", 8594), ("darr", 8595), ("harr", 8596), ("crarr", 8629),
            ("lArr", 8656), ("uArr", 8657), ("rArr", 8658), ("dArr", 8659), ("hArr", 8660),
            ("forall", 8704), ("part", 8706), ("exist", 8707), ("empty", 8709), ("nabla", 8711), ("isin", 8712),
            ("notin", 8713), ("ni", 8715), ("prod", 8719), ("sum", 8721), ("minus", 8722), ("lowast", 8727),
            ("radic", 8730), ("prop", 8733), ("infin", 8734), ("ang", 8736), ("and", 8743), ("or", 8744),
            ("cap", 8745), ("cup", 8746), ("int", 8747), ("there4", 8756), ("sim", 8764), ("cong", 8773),
            ("asymp", 8776), ("ne", 8800), ("equiv", 8801), ("le", 8804), ("ge", 8805), ("sub", 8834),
            ("sup", 8835), ("nsub", 8836), ("sube", 8838), ("supe", 8839), ("oplus", 8853), ("otimes", 8855),
            ("perp", 8869), ("sdot", 8901), ("lceil", 8968), ("rceil", 8969), ("lfloor", 8970), ("rfloor", 8971),
            ("lang", 9001), ("rang", 9002), ("loz", 9674),
            ("spades", 9824), ("clubs", 9827), ("hearts", 9829), ("diams", 9830),
            // HTMLspecial, plus XHTML's `apos`.
            ("quot", 34), ("amp", 38), ("lt", 60), ("gt", 62), ("apos", 39),
            ("OElig", 338), ("oelig", 339), ("Scaron", 352), ("scaron", 353), ("Yuml", 376),
            ("circ", 710), ("tilde", 732), ("ensp", 8194), ("emsp", 8195), ("thinsp", 8201),
            ("zwnj", 8204), ("zwj", 8205), ("lrm", 8206), ("rlm", 8207), ("ndash", 8211), ("mdash", 8212),
            ("lsquo", 8216), ("rsquo", 8217), ("sbquo", 8218), ("ldquo", 8220), ("rdquo", 8221), ("bdquo", 8222),
            ("dagger", 8224), ("Dagger", 8225), ("permil", 8240), ("lsaquo", 8249), ("rsaquo", 8250), ("euro", 8364),
        ]
        return Dictionary(uniqueKeysWithValues: table.map { ($0.0, Character(Unicode.Scalar($0.1)!)) })
    }()
}

/// A minimal element tree for bounded metadata documents (container, OPF, NCX, nav, encryption).
struct MarkupElement: Sendable {
    enum Node: Sendable {
        case element(MarkupElement)
        case text(String)
    }

    let localName: String
    let attributes: [MarkupAttribute]
    var children: [Node] = []

    /// Deeper start tags are ignored so tree walks stay within a small recursion budget.
    static let maxDepth = 256

    static let htmlVoidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr",
    ]

    init(localName: String, attributes: [MarkupAttribute]) {
        self.localName = localName
        self.attributes = attributes
    }

    /// Caps on the tree built from one document, checked while parsing so memory
    /// stays proportional to the budget rather than to the token count.
    struct Budget: Sendable {
        /// Elements plus text nodes.
        var maxNodes: Int
        var maxAttributes: Int
        /// UTF-8 bytes across all text nodes.
        var maxTextBytes: Int

        static let metadata = Budget(maxNodes: 150_000, maxAttributes: 300_000, maxTextBytes: 4 * 1_024 * 1_024)
    }

    struct BudgetExceeded: Error {}

    /// A `strict` parse met markup that is not well-formed.
    struct NotWellFormed: Error {}

    /// Builds a tolerant tree: an end tag closes the nearest open element of that
    /// name, unmatched end tags are ignored, and unclosed elements end at EOF.
    /// Throws `BudgetExceeded` once the document outgrows `budget`.
    ///
    /// `strict` instead throws `NotWellFormed` for an end tag whose qualified name (case-sensitive)
    /// does not close the innermost open element, an element still open at EOF, nesting deeper
    /// than `maxDepth`, or markup cut off by EOF. DTDs and entities stay unexpanded either way.
    /// `checksXMLConformance` (with `strict`) additionally throws `NotWellFormed` for any
    /// `XMLConformance` violation.
    static func parse(
        _ data: Data, html: Bool = false, strict: Bool = false, checksXMLConformance: Bool = false,
        budget: Budget = .metadata, discardingTextIn: Set<String> = []
    ) throws -> MarkupElement {
        var tokenizer = MarkupTokenizer(
            data: data, rawTextElements: html ? ["script", "style"] : [], strict: strict,
            checksXMLConformance: checksXMLConformance, budget: budget
        )
        var stack = [MarkupElement(localName: "#document", attributes: [])]
        // Open elements per name, so an unmatched end tag is rejected without scanning the stack.
        var open: [String: Int] = [:]
        // Strict mode: qualified names of the open elements, parallel to `stack.dropFirst()`.
        var openNames: [[UInt8]] = []
        var count = 0, nodes = 0, attributes = 0, textBytes = 0
        func closeTop() {
            let element = stack.removeLast()
            open[element.localName, default: 1] -= 1
            stack[stack.count - 1].children.append(.element(element))
        }
        while let token = try tokenizer.next(discardText: discardingTextIn.contains(stack[stack.count - 1].localName)) {
            count += 1
            if count & 0xFFF == 0 { try Task.checkCancellation() }
            switch token {
            case .startTag(let tag):
                nodes += 1
                attributes += tag.attributes.count
                guard nodes <= budget.maxNodes, attributes <= budget.maxAttributes else { throw BudgetExceeded() }
                let element = MarkupElement(localName: tag.localName, attributes: tag.attributes)
                if tag.selfClosing || (html && htmlVoidElements.contains(tag.localName)) {
                    stack[stack.count - 1].children.append(.element(element))
                } else if stack.count <= maxDepth {
                    stack.append(element)
                    open[tag.localName, default: 0] += 1
                    if strict { openNames.append(tokenizer.lastStartTagNameBytes) }
                } else if strict {
                    throw NotWellFormed()
                }
            case .endTag(let name):
                if strict {
                    guard !tokenizer.sawMalformedEndTag, openNames.last == tokenizer.lastEndTagNameBytes else {
                        throw NotWellFormed()
                    }
                    openNames.removeLast()
                    closeTop()
                    continue
                }
                guard open[name, default: 0] > 0 else { continue }
                // Every element popped here is closed for good, so the walk is amortized O(1).
                while let top = stack.last?.localName {
                    closeTop()
                    if top == name { break }
                }
            case .text(let text):
                nodes += 1
                textBytes += text.utf8.count
                guard nodes <= budget.maxNodes, textBytes <= budget.maxTextBytes else { throw BudgetExceeded() }
                if !discardingTextIn.contains(stack[stack.count - 1].localName) {
                    stack[stack.count - 1].children.append(.text(text))
                }
            }
        }
        if strict, stack.count > 1 || tokenizer.reachedTruncatedMarkup { throw NotWellFormed() }
        if tokenizer.conformance?.budgetExceeded == true { throw BudgetExceeded() }
        if tokenizer.conformance?.violated == true { throw NotWellFormed() }
        while stack.count > 1 { closeTop() }
        try Task.checkCancellation()
        return stack[0]
    }

    func attribute(_ localName: String) -> String? {
        attributes.first { $0.localName == localName }?.value
    }

    var childElements: [MarkupElement] {
        children.compactMap {
            if case .element(let element) = $0 { return element }
            return nil
        }
    }

    func firstChild(_ localName: String) -> MarkupElement? {
        for case .element(let element) in children where element.localName == localName {
            return element
        }
        return nil
    }

    func firstDescendant(_ localName: String) -> MarkupElement? {
        for case .element(let element) in children {
            if element.localName == localName { return element }
            if let found = element.firstDescendant(localName) { return found }
        }
        return nil
    }

    func descendants(_ localName: String) -> [MarkupElement] {
        var result: [MarkupElement] = []
        collect(localName, into: &result)
        return result
    }

    private func collect(_ localName: String, into result: inout [MarkupElement]) {
        for case .element(let element) in children {
            if element.localName == localName { result.append(element) }
            element.collect(localName, into: &result)
        }
    }

    /// Descendant text with whitespace runs collapsed to single spaces and trimmed.
    var textContent: String { textContent(limit: .max) }

    /// Descendant text, gathered up to `limit` UTF-8 bytes, with whitespace runs collapsed.
    /// With `alternatives`, an image contributes its `alt` (else `title`) and any other
    /// element that yields no text contributes its `title`; when nothing is collected,
    /// this element's own `title` is the text.
    func textContent(limit: Int = .max, alternatives: Bool = false) -> String {
        func collapsed(_ raw: String) -> String {
            raw.split(whereSeparator: { MarkupText.isCollapsibleSpace($0) }).joined(separator: " ")
        }
        var collector = TextCollector(remaining: max(0, limit))
        collectText(into: &collector, alternatives: alternatives)
        let text = collapsed(collector.raw)
        guard text.isEmpty, alternatives, let title = nonEmptyAttribute("title") else { return text }
        var own = TextCollector(remaining: max(0, limit))
        own.append(title)
        return collapsed(own.raw)
    }

    private static let imageElements: Set<String> = ["img", "area", "input", "image"]

    private func collectText(into collector: inout TextCollector, alternatives: Bool) {
        for child in children {
            guard collector.remaining > 0 else { return }
            switch child {
            case .text(let text):
                collector.append(text)
            case .element(let element):
                if alternatives, Self.imageElements.contains(element.localName) {
                    if let alternative = element.nonEmptyAttribute("alt") ?? element.nonEmptyAttribute("title") {
                        collector.append(" \(alternative) ")
                    }
                    continue
                }
                let before = collector.remaining
                element.collectText(into: &collector, alternatives: alternatives)
                if alternatives, collector.remaining == before, let title = element.nonEmptyAttribute("title") {
                    collector.append(" \(title) ")
                }
            }
        }
    }

    private func nonEmptyAttribute(_ localName: String) -> String? {
        guard let value = attribute(localName),
              value.unicodeScalars.contains(where: { !MarkupText.isCollapsibleSpace($0) }) else { return nil }
        return value
    }

    private struct TextCollector {
        var raw = ""
        var remaining: Int

        mutating func append(_ text: String) {
            let length = text.utf8.count
            if length <= remaining {
                raw += text
                remaining -= length
                return
            }
            for scalar in text.unicodeScalars {
                let width = UTF8.width(scalar)
                guard width <= remaining else { break }
                raw.unicodeScalars.append(scalar)
                remaining -= width
            }
            remaining = 0
        }
    }
}

enum MarkupText {
    static func isCollapsibleSpace(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy(isCollapsibleSpace)
    }

    /// Scalars that never join a neighbouring scalar: between two of them there is always a
    /// `Character` boundary (except inside a CR LF pair), and a string made only of them is
    /// already NFC (each is NFC_QC=Yes with combining class 0, and none composes with another).
    /// Latin up to U+02FF, general punctuation, CJK symbols, kana (without the combining voiced
    /// marks), compatibility jamo, CJK ideographs, Hangul syllables and fullwidth forms.
    /// Whether every scalar of `text` is isolated; `checkpoint` runs every 64Ki scalars, so a
    /// throwing one (a cancellation check) bounds how long a long text holds the scan.
    static func isIsolatedText(_ text: String, checkpoint: () throws -> Void) rethrows -> Bool {
        var scanned = 0
        for scalar in text.unicodeScalars {
            guard isIsolatedScalar(scalar) else { return false }
            scanned += 1
            if scanned & 0xFFFF == 0 { try checkpoint() }
        }
        return true
    }

    static func isIsolatedScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0..<0x300, 0x2010...0x2027, 0x2030...0x205E, 0x3000...0x3029, 0x3041...0x3096, 0x309B...0x30FF,
             0x3130...0x318F, 0x4E00...0x9FFF, 0xAC00...0xD7A3, 0xFF01...0xFF60:
            return true
        default:
            return false
        }
    }

    static func isCollapsibleSpace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x20, 0x09, 0x0A, 0x0D, 0x0C, 0xA0: return true
        default: return false
        }
    }
}
