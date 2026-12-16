import Foundation

extension JSONDecoder {
    public func decodeUTF8<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        // Swift 6.0 FoundationEssentials traps on malformed object keys.
        guard Self.hasValidJSONStrings(data) else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid JSON string encoding"))
        }
        return try decode(type, from: data)
    }

    private static func hasValidJSONStrings(_ data: Data) -> Bool {
        guard String(decoding: data, as: UTF8.self).utf8.elementsEqual(data) else { return false }
        var bytes = data.makeIterator()

        func readHexQuad() -> Int? {
            var value = 0
            for _ in 0..<4 {
                guard let byte = bytes.next() else { return nil }
                value <<= 4
                switch byte {
                case 48...57: value += Int(byte) - 48
                case 65...70: value += Int(byte) - 65 + 10
                case 97...102: value += Int(byte) - 97 + 10
                default: return nil
                }
            }
            return value
        }

        var inString = false
        while let byte = bytes.next() {
            if byte == 0 { return false }
            if byte == UInt8(ascii: "\"") {
                inString.toggle()
                continue
            }
            guard inString else { continue }
            guard byte >= 0x20 else { return false }
            guard byte == UInt8(ascii: "\\") else { continue }
            guard let escape = bytes.next() else { return false }
            switch Unicode.Scalar(escape) {
            case "\"", "\\", "/", "b", "f", "n", "r", "t": continue
            case "u":
                guard let unit = readHexQuad() else { return false }
                if (0xD800...0xDBFF).contains(unit) {
                    guard bytes.next() == UInt8(ascii: "\\"), bytes.next() == UInt8(ascii: "u"),
                          let low = readHexQuad(), (0xDC00...0xDFFF).contains(low) else { return false }
                } else if (0xDC00...0xDFFF).contains(unit) {
                    return false
                }
            default: return false
            }
        }
        return !inString
    }
}
