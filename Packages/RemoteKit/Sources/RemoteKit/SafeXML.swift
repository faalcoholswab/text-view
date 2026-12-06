import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

struct SafeXMLElement: Sendable, Hashable {
    let namespace: String?
    let name: String
    let attributes: [String: String]
    let children: [SafeXMLElement]
    let text: String

    func children(_ name: String, namespace: String?) -> [SafeXMLElement] {
        children.filter { $0.name == name && $0.namespace == namespace }
    }

    func child(_ name: String, namespace: String?) -> SafeXMLElement? {
        children.first { $0.name == name && $0.namespace == namespace }
    }

    var trimmedText: String { RemoteText.trimmed(text) }
}

enum RemoteText {
    static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (0x09...0x0D).contains(byte)
    }

    static func trimmed<S: StringProtocol>(_ text: S) -> String {
        guard let first = text.unicodeScalars.first, let last = text.unicodeScalars.last else { return "" }
        if first.isASCII, last.isASCII, !isASCIIWhitespace(UInt8(first.value)), !isASCIIWhitespace(UInt8(last.value)) {
            return String(text)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isWhitespace(_ character: Character) -> Bool {
        if let ascii = character.asciiValue { return isASCIIWhitespace(ascii) }
        return character.isWhitespace
    }
}

enum SafeXML {
    struct Limits: Sendable {
        var maxBytes: Int
        var maxElements: Int
        var maxDepth: Int

        static let standard = Limits(maxBytes: 8 * 1024 * 1024, maxElements: 200_000, maxDepth: 64)
    }

    static func parse(_ data: Data, limits: Limits = .standard) throws -> SafeXMLElement {
        guard data.count <= limits.maxBytes, !containsDeclaration(data) else {
            throw RemoteLibraryError.invalidResponse
        }
        let builder = TreeBuilder(limits: limits)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = builder
        guard parser.parse(), !builder.failed, let root = builder.root else {
            throw RemoteLibraryError.invalidResponse
        }
        return root
    }

    // Reject UTF-16 and UTF-32 because the DTD and entity preflight checks only ASCII-compatible bytes.
    private static func containsDeclaration(_ data: Data) -> Bool {
        if data.prefix(4).contains(0) { return true }
        if data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE]) { return true }
        let markers: [[UInt8]] = [Array("<!DOCTYPE".utf8), Array("<!ENTITY".utf8)]
        return data.withUnsafeBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes.count >= 8 else { return false }
            var index = 0
            while index < bytes.count {
                if bytes[index] == 0x3C, index + 1 < bytes.count, bytes[index + 1] == 0x21 {
                    for marker in markers where index + marker.count <= bytes.count {
                        var matches = true
                        for offset in 2..<marker.count where upper(bytes[index + offset]) != marker[offset] {
                            matches = false
                            break
                        }
                        if matches { return true }
                    }
                }
                index += 1
            }
            return false
        }
    }

    private static func upper(_ byte: UInt8) -> UInt8 {
        (0x61...0x7A).contains(byte) ? byte - 0x20 : byte
    }

    private final class TreeBuilder: NSObject, XMLParserDelegate {
        private struct Open {
            let namespace: String?
            let name: String
            let attributes: [String: String]
            var children: [SafeXMLElement] = []
            var text = ""
        }

        private let limits: Limits
        private var stack: [Open] = []
        private var elementCount = 0
        private(set) var root: SafeXMLElement?
        private(set) var failed = false

        init(limits: Limits) {
            self.limits = limits
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            elementCount += 1
            guard elementCount <= limits.maxElements, stack.count < limits.maxDepth, root == nil else {
                fail(parser)
                return
            }
            let namespace = namespaceURI.flatMap { $0.isEmpty ? nil : $0 }
            let local = elementName.split(separator: ":", omittingEmptySubsequences: false).last.map(String.init) ?? elementName
            stack.append(Open(namespace: namespace, name: local, attributes: attributeDict))
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            guard let open = stack.popLast() else {
                fail(parser)
                return
            }
            let element = SafeXMLElement(namespace: open.namespace, name: open.name, attributes: open.attributes,
                                         children: open.children, text: open.text)
            if stack.isEmpty {
                root = element
            } else {
                stack[stack.count - 1].children.append(element)
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard !stack.isEmpty else { return }
            stack[stack.count - 1].text += string
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard !stack.isEmpty else { return }
            guard let string = String(data: CDATABlock, encoding: .utf8) else {
                fail(parser)
                return
            }
            stack[stack.count - 1].text += string
        }

        func parser(_ parser: XMLParser, foundElementDeclarationWithName elementName: String, model: String) {
            fail(parser)
        }

        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            fail(parser)
        }

        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String,
                    publicID: String?, systemID: String?) {
            fail(parser)
        }

        func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
            fail(parser)
            return nil
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failed = true
        }

        private func fail(_ parser: XMLParser) {
            failed = true
            parser.abortParsing()
        }
    }
}
