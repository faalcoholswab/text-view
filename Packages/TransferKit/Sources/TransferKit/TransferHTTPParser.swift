import Foundation

public struct TransferHTTPLimits: Sendable, Hashable {
    public var maxHeaderBytes: Int
    public var maxHeaderCount: Int
    public var maxAuthBodyBytes: Int
    public var receiveChunkSize: Int
    public var multipartOverheadBytes: Int

    public static let standard = TransferHTTPLimits()

    public init(
        maxHeaderBytes: Int = 16 * 1024,
        maxHeaderCount: Int = 64,
        maxAuthBodyBytes: Int = 1024,
        receiveChunkSize: Int = 64 * 1024,
        multipartOverheadBytes: Int = 64 * 1024
    ) {
        self.maxHeaderBytes = maxHeaderBytes
        self.maxHeaderCount = maxHeaderCount
        self.maxAuthBodyBytes = maxAuthBodyBytes
        self.receiveChunkSize = receiveChunkSize
        self.multipartOverheadBytes = multipartOverheadBytes
    }
}

public struct TransferHTTPHeader: Sendable, Equatable, Hashable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public struct TransferHTTPRequestHead: Sendable, Equatable {
    public let method: String
    public let target: String
    public let path: String
    public let version: String
    public let headers: [TransferHTTPHeader]
    public let contentLength: UInt64?

    public init(
        method: String,
        target: String,
        path: String,
        version: String,
        headers: [TransferHTTPHeader],
        contentLength: UInt64?
    ) {
        self.method = method
        self.target = target
        self.path = path
        self.version = version
        self.headers = headers
        self.contentLength = contentLength
    }

    public func headerValues(for name: String) -> [String] {
        let needle = name.lowercased()
        return headers.compactMap { header in
            header.name.lowercased() == needle ? header.value : nil
        }
    }

    public func firstHeaderValue(for name: String) -> String? {
        let needle = name.lowercased()
        return headers.first(where: { $0.name.lowercased() == needle })?.value
    }
}

public enum TransferHTTPParseError: Error, Sendable, Equatable {
    case truncatedHead
    case headersTooLarge
    case tooManyHeaders
    case malformedRequestLine
    case unsupportedHTTPVersion
    case invalidHeaderSyntax
    case missingContentLength
    case invalidContentLength
    case unsupportedTransferEncoding
}

public enum TransferHTTPParseResult: Sendable, Equatable {
    case needMoreData
    case complete(head: TransferHTTPRequestHead, bodyPrefix: Data)
}

public struct TransferHTTPRequestParser: Sendable {
    private struct ParsedRequestLine: Sendable {
        let method: String
        let target: String
        let path: String
        let version: String
    }

    private let limits: TransferHTTPLimits
    private var buffer: [UInt8] = []
    private var scannedLineBytes = 0
    private var trailingCR = false
    private(set) var lineScanByteCount = 0
    private var totalHeadBytes = 0
    private var requestLine: ParsedRequestLine?
    private var headers: [TransferHTTPHeader] = []
    private var completedHead: TransferHTTPRequestHead?

    public init(limits: TransferHTTPLimits = .standard) {
        self.limits = limits
    }

    public mutating func append(_ chunk: Data) throws -> TransferHTTPParseResult {
        if let completedHead {
            return .complete(head: completedHead, bodyPrefix: chunk)
        }
        if !chunk.isEmpty {
            buffer.append(contentsOf: chunk)
        }

        let maxBytes = max(0, limits.maxHeaderBytes)
        var cursor = 0
        var scanIndex = scannedLineBytes
        var endsInCR = trailingCR

        while scanIndex < buffer.count {
            let scanStart = scanIndex
            var foundLF = false
            var hasEmbeddedCR = false
            while scanIndex < buffer.count {
                let byte = buffer[scanIndex]
                scanIndex += 1
                if byte == 0x0A {
                    foundLF = true
                    break
                }
                hasEmbeddedCR = hasEmbeddedCR || endsInCR
                endsInCR = byte == 0x0D
            }
            lineScanByteCount += scanIndex - scanStart

            let lineLength = scanIndex - cursor
            if lineLength > maxBytes - totalHeadBytes {
                throw TransferHTTPParseError.headersTooLarge
            }
            if foundLF && !endsInCR {
                throw TransferHTTPParseError.invalidHeaderSyntax
            }
            if hasEmbeddedCR {
                throw requestLine == nil ? TransferHTTPParseError.malformedRequestLine : .invalidHeaderSyntax
            }
            guard foundLF else { break }

            let lineSlice = buffer[cursor..<(scanIndex - 2)]
            totalHeadBytes += lineLength
            cursor = scanIndex
            endsInCR = false

            if let parsedLine = requestLine {
                if lineSlice.isEmpty {
                    let head = try Self.finalizeHead(requestLine: parsedLine, headers: headers)
                    let bodyPrefix = cursor < buffer.count ? Data(buffer[cursor...]) : Data()
                    buffer.removeAll()
                    completedHead = head
                    return .complete(head: head, bodyPrefix: bodyPrefix)
                }
                if headers.count >= max(0, limits.maxHeaderCount) {
                    throw TransferHTTPParseError.tooManyHeaders
                }
                let header = try Self.parseHeaderLine(lineSlice)
                headers.append(header)
            } else {
                requestLine = try Self.parseRequestLine(lineSlice)
            }
        }

        scannedLineBytes = scanIndex - cursor
        trailingCR = endsInCR
        if cursor > 0 {
            buffer.removeFirst(cursor)
        }
        return .needMoreData
    }

    public mutating func finishAtEOF() throws -> TransferHTTPRequestHead {
        guard let completedHead else { throw TransferHTTPParseError.truncatedHead }
        return completedHead
    }

    private static func parseRequestLine(_ bytes: ArraySlice<UInt8>) throws -> ParsedRequestLine {
        guard !bytes.isEmpty else {
            throw TransferHTTPParseError.malformedRequestLine
        }

        let parts = bytes.split(separator: 0x20, omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            throw TransferHTTPParseError.malformedRequestLine
        }

        let methodBytes = parts[0]
        let targetBytes = parts[1]
        let versionBytes = parts[2]

        guard !methodBytes.isEmpty, methodBytes.allSatisfy(isTokenChar) else {
            throw TransferHTTPParseError.malformedRequestLine
        }
        guard targetBytes.first == 0x2F, isURIComponent(targetBytes, allowing: {
            isURINameCharacter($0) || $0 == 0x3A || $0 == 0x40 || $0 == 0x2F || $0 == 0x3F
        }) else {
            throw TransferHTTPParseError.malformedRequestLine
        }

        let versionSlice = Array(versionBytes)
        guard versionSlice.count == 8,
              versionSlice[0] == 0x48, // H
              versionSlice[1] == 0x54, // T
              versionSlice[2] == 0x54, // T
              versionSlice[3] == 0x50, // P
              versionSlice[4] == 0x2F, // /
              versionSlice[5] >= 0x30 && versionSlice[5] <= 0x39,
              versionSlice[6] == 0x2E, // .
              versionSlice[7] >= 0x30 && versionSlice[7] <= 0x39 else {
            throw TransferHTTPParseError.malformedRequestLine
        }

        let version = String(decoding: versionSlice, as: UTF8.self)
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
            throw TransferHTTPParseError.unsupportedHTTPVersion
        }

        let method = String(decoding: methodBytes, as: UTF8.self)
        let target = String(decoding: targetBytes, as: UTF8.self)
        let path: String
        if let queryStart = target.firstIndex(of: "?") {
            path = String(target[..<queryStart])
        } else {
            path = target
        }

        return ParsedRequestLine(method: method, target: target, path: path, version: version)
    }

    private static func parseHeaderLine(_ bytes: ArraySlice<UInt8>) throws -> TransferHTTPHeader {
        guard let first = bytes.first, first != 0x20 && first != 0x09 else {
            throw TransferHTTPParseError.invalidHeaderSyntax
        }
        guard let colonIndex = bytes.firstIndex(of: 0x3A) else {
            throw TransferHTTPParseError.invalidHeaderSyntax
        }

        let nameBytes = bytes[..<colonIndex]
        guard !nameBytes.isEmpty, nameBytes.allSatisfy(isTokenChar) else {
            throw TransferHTTPParseError.invalidHeaderSyntax
        }

        var valueStart = bytes.index(after: colonIndex)
        var valueEnd = bytes.endIndex
        while valueStart < valueEnd && (bytes[valueStart] == 0x20 || bytes[valueStart] == 0x09) {
            valueStart = bytes.index(after: valueStart)
        }
        while valueEnd > valueStart {
            let prev = bytes.index(before: valueEnd)
            if bytes[prev] == 0x20 || bytes[prev] == 0x09 {
                valueEnd = prev
            } else {
                break
            }
        }

        let valueBytes = bytes[valueStart..<valueEnd]
        for byte in valueBytes {
            let valid = (byte == 0x09) || (byte >= 0x20 && byte != 0x7F)
            if !valid {
                throw TransferHTTPParseError.invalidHeaderSyntax
            }
        }

        return TransferHTTPHeader(
            name: String(decoding: nameBytes, as: UTF8.self),
            value: String(decoding: valueBytes, as: UTF8.self)
        )
    }

    private static func finalizeHead(
        requestLine: ParsedRequestLine,
        headers: [TransferHTTPHeader]
    ) throws -> TransferHTTPRequestHead {
        let hosts = headers.filter { $0.name.lowercased() == "host" }
        if requestLine.version == "HTTP/1.1" || !hosts.isEmpty {
            guard hosts.count == 1, isValidHost(hosts[0].value) else {
                throw TransferHTTPParseError.invalidHeaderSyntax
            }
        }

        var contentLength: UInt64?

        for header in headers {
            let lowerName = header.name.lowercased()
            if lowerName == "transfer-encoding" {
                throw TransferHTTPParseError.unsupportedTransferEncoding
            }
            if lowerName == "content-length" {
                let raw = header.value
                let utf8 = Array(raw.utf8)
                guard !utf8.isEmpty, utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                      let parsed = UInt64(raw) else {
                    throw TransferHTTPParseError.invalidContentLength
                }
                if let existing = contentLength, existing != parsed {
                    throw TransferHTTPParseError.invalidContentLength
                }
                contentLength = parsed
            }
        }

        if requestLine.method == "POST" && contentLength == nil {
            throw TransferHTTPParseError.missingContentLength
        }

        return TransferHTTPRequestHead(
            method: requestLine.method,
            target: requestLine.target,
            path: requestLine.path,
            version: requestLine.version,
            headers: headers,
            contentLength: contentLength
        )
    }

    static func isValidHost(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        let port: ArraySlice<UInt8>
        if bytes.first == 0x5B {
            guard let bracket = bytes.firstIndex(of: 0x5D),
                  isIPLiteral(bytes[1..<bracket]) else { return false }
            port = bytes[(bracket + 1)...]
        } else {
            let colon = bytes.firstIndex(of: 0x3A) ?? bytes.count
            guard colon > 0, isURIComponent(bytes[..<colon], allowing: {
                // A comma could combine multiple Host field values.
                $0 != 0x2C && isURINameCharacter($0)
            }) else { return false }
            port = bytes[colon...]
        }
        return port.isEmpty || (port.first == 0x3A && port.count > 1 && port.dropFirst().allSatisfy(isDigit))
    }

    private static func isIPLiteral(_ bytes: ArraySlice<UInt8>) -> Bool {
        if bytes.first == 0x76 || bytes.first == 0x56 {
            guard let dot = bytes.firstIndex(of: 0x2E) else { return false }
            let version = bytes.dropFirst().prefix(upTo: dot)
            let address = bytes.suffix(from: dot + 1)
            return !version.isEmpty && version.allSatisfy(isHex)
                && !address.isEmpty && address.allSatisfy { isURINameCharacter($0) || $0 == 0x3A }
        }

        let address = String(decoding: bytes, as: UTF8.self)
        let sides = address.components(separatedBy: "::")
        guard sides.count <= 2 else { return false }

        func units(in side: String, allowsIPv4: Bool) -> Int? {
            if side.isEmpty { return 0 }
            let groups = side.split(separator: ":", omittingEmptySubsequences: false)
            var count = 0
            for (index, group) in groups.enumerated() {
                if allowsIPv4 && index == groups.count - 1 && group.contains(".") {
                    let octets = group.split(separator: ".", omittingEmptySubsequences: false)
                    guard octets.count == 4, octets.allSatisfy({
                        !$0.isEmpty && ($0.count == 1 || $0.first != "0")
                            && $0.utf8.allSatisfy(isDigit) && UInt8($0) != nil
                    }) else { return nil }
                    count += 2
                } else {
                    guard (1...4).contains(group.utf8.count), group.utf8.allSatisfy(isHex) else { return nil }
                    count += 1
                }
            }
            return count
        }

        guard let left = units(in: sides[0], allowsIPv4: sides.count == 1) else { return false }
        if sides.count == 1 { return left == 8 }
        guard let right = units(in: sides[1], allowsIPv4: true) else { return false }
        return left + right < 8
    }

    private static func isURIComponent(_ bytes: ArraySlice<UInt8>, allowing literal: (UInt8) -> Bool) -> Bool {
        var index = bytes.startIndex
        while index < bytes.endIndex {
            if bytes[index] == 0x25 {
                guard bytes.endIndex - index >= 3, isHex(bytes[index + 1]), isHex(bytes[index + 2]) else {
                    return false
                }
                index += 3
            } else {
                guard literal(bytes[index]) else { return false }
                index += 1
            }
        }
        return true
    }

    // URI unreserved and sub-delimiter characters (RFC 3986).
    private static func isURINameCharacter(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x21, 0x24, 0x26...0x2E, 0x30...0x39, 0x3B, 0x3D, 0x41...0x5A, 0x5F, 0x61...0x7A, 0x7E:
            return true
        default:
            return false
        }
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte)
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        isDigit(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
    }

    private static func isTokenChar(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B, 0x2D, 0x2E,
             0x30...0x39,
             0x41...0x5A,
             0x5E, 0x5F, 0x60,
             0x61...0x7A,
             0x7C, 0x7E:
            return true
        default:
            return false
        }
    }
}
