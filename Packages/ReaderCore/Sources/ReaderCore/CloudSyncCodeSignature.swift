import Foundation

/// Reads the entitlements a Mach-O executable was signed with, for the iCloud entitlement probe.
/// Every read is bounded by the running slice, its load-command table, the `LC_CODE_SIGNATURE`
/// extent and the SuperBlob; any unexpected layout is a failure, never a guess.
///
/// Accepted only: a CodeDirectory that is neither ad-hoc nor linker-signed, and a DER
/// entitlements blob (slot 7); an XML entitlements blob (slot 5), when present, must agree.
public enum CloudSyncCodeSignature {
    /// The entitlements iCloud sync depends on.
    public struct Entitlements: Sendable, Hashable {
        public var applicationIdentifier: String?
        public var iCloudServices: [String]
        public var iCloudContainers: [String]
        public var ubiquityContainers: [String]
        public var apsEnvironment: String?
        /// `com.apple.developer.team-identifier`.
        public var teamIdentifier: String?
        /// `get-task-allow`: debuggable (development signing); never set on App Store / TestFlight builds.
        public var getTaskAllow: Bool?
        /// `beta-reports-active`: set by App Store distribution signing.
        public var betaReportsActive: Bool?

        public init(
            applicationIdentifier: String? = nil, iCloudServices: [String] = [], iCloudContainers: [String] = [],
            ubiquityContainers: [String] = [], apsEnvironment: String? = nil, teamIdentifier: String? = nil,
            getTaskAllow: Bool? = nil, betaReportsActive: Bool? = nil
        ) {
            self.applicationIdentifier = applicationIdentifier
            self.iCloudServices = iCloudServices
            self.iCloudContainers = iCloudContainers
            self.ubiquityContainers = ubiquityContainers
            self.apsEnvironment = apsEnvironment
            self.teamIdentifier = teamIdentifier
            self.getTaskAllow = getTaskAllow
            self.betaReportsActive = betaReportsActive
        }

        public static let applicationIdentifierKey = "application-identifier"
        public static let servicesKey = "com.apple.developer.icloud-services"
        public static let containersKey = "com.apple.developer.icloud-container-identifiers"
        public static let ubiquityKey = "com.apple.developer.ubiquity-container-identifiers"
        public static let apsKey = "aps-environment"
        public static let teamIdentifierKey = "com.apple.developer.team-identifier"
        public static let getTaskAllowKey = "get-task-allow"
        public static let betaReportsActiveKey = "beta-reports-active"

        /// From a property-list dictionary (XML entitlements or a provisioning profile).
        public init(plist: [String: Any]) {
            self.init(
                applicationIdentifier: plist[Self.applicationIdentifierKey] as? String,
                iCloudServices: Self.strings(plist[Self.servicesKey]),
                iCloudContainers: Self.strings(plist[Self.containersKey]),
                ubiquityContainers: Self.strings(plist[Self.ubiquityKey]),
                apsEnvironment: plist[Self.apsKey] as? String,
                teamIdentifier: plist[Self.teamIdentifierKey] as? String,
                getTaskAllow: plist[Self.getTaskAllowKey] as? Bool,
                betaReportsActive: plist[Self.betaReportsActiveKey] as? Bool
            )
        }

        fileprivate init(der: [String: DERValue]) {
            self.init(
                applicationIdentifier: der[Self.applicationIdentifierKey]?.string,
                iCloudServices: der[Self.servicesKey]?.strings ?? [],
                iCloudContainers: der[Self.containersKey]?.strings ?? [],
                ubiquityContainers: der[Self.ubiquityKey]?.strings ?? [],
                apsEnvironment: der[Self.apsKey]?.string,
                teamIdentifier: der[Self.teamIdentifierKey]?.string,
                getTaskAllow: der[Self.getTaskAllowKey]?.bool,
                betaReportsActive: der[Self.betaReportsActiveKey]?.bool
            )
        }

        private static func strings(_ value: Any?) -> [String] {
            if let list = value as? [String] { return list }
            if let single = value as? String { return [single] }
            return []
        }
    }

    public enum Failure: Error, Sendable, Hashable {
        case notMachO
        case noMatchingSlice
        case malformed
        case unsigned
        case missingCodeDirectory
        case adHocSignature
        case missingDEREntitlements
        case malformedEntitlements
        case entitlementsMismatch
    }

    static let fatMagic: UInt32 = 0xcafe_babe
    static let fatMagic64: UInt32 = 0xcafe_babf
    static let machMagic64: UInt32 = 0xfeed_facf
    static let codeSignatureCommand: UInt32 = 0x1d
    static let superBlobMagic: UInt32 = 0xfade_0cc0
    static let codeDirectoryMagic: UInt32 = 0xfade_0c02
    static let xmlEntitlementsMagic: UInt32 = 0xfade_7171
    static let derEntitlementsMagic: UInt32 = 0xfade_7172
    static let adHocFlag: UInt32 = 0x0000_0002
    static let linkerSignedFlag: UInt32 = 0x0002_0000
    /// Capability bits (e.g. pointer authentication ABI) are not part of the subtype identity.
    static let subtypeMask: UInt32 = 0x00ff_ffff

    /// - Parameters:
    ///   - executable: The executable file's contents.
    ///   - cpuType, cpuSubtype: From the running main image's header, to pick its slice.
    public static func entitlements(
        executable: Data, cpuType: Int32, cpuSubtype: Int32
    ) -> Result<Entitlements, Failure> {
        let bytes = Bytes(data: executable)
        guard let magic = bytes.u32(0, bigEndian: true) else { return .failure(.notMachO) }
        let slice: Range<Int>
        if magic == fatMagic || magic == fatMagic64 {
            switch fatSlice(bytes, wide: magic == fatMagic64, cpuType: cpuType, cpuSubtype: cpuSubtype) {
            case let .success(range): slice = range
            case let .failure(failure): return .failure(failure)
            }
        } else {
            slice = 0..<bytes.count
        }
        return thinEntitlements(bytes, slice: slice, cpuType: cpuType, cpuSubtype: cpuSubtype)
    }

    private static func fatSlice(_ bytes: Bytes, wide: Bool, cpuType: Int32, cpuSubtype: Int32) -> Result<Range<Int>, Failure> {
        guard let count = bytes.u32(4, bigEndian: true), count > 0, count <= 64 else { return .failure(.malformed) }
        let stride = wide ? 32 : 20
        for index in 0..<Int(count) {
            let entry = 8 + index * stride
            guard let type = bytes.u32(entry, bigEndian: true), let subtype = bytes.u32(entry + 4, bigEndian: true) else {
                return .failure(.malformed)
            }
            guard Int32(bitPattern: type) == cpuType,
                  subtype & subtypeMask == UInt32(bitPattern: cpuSubtype) & subtypeMask else { continue }
            let offset: UInt64?
            let size: UInt64?
            if wide {
                offset = bytes.u64(entry + 8, bigEndian: true)
                size = bytes.u64(entry + 16, bigEndian: true)
            } else {
                offset = bytes.u32(entry + 8, bigEndian: true).map(UInt64.init)
                size = bytes.u32(entry + 12, bigEndian: true).map(UInt64.init)
            }
            guard let offset, let size, offset < UInt64(bytes.count), size <= UInt64(bytes.count) - offset else {
                return .failure(.malformed)
            }
            return .success(Int(offset)..<Int(offset + size))
        }
        return .failure(.noMatchingSlice)
    }

    private static func thinEntitlements(
        _ bytes: Bytes, slice: Range<Int>, cpuType: Int32, cpuSubtype: Int32
    ) -> Result<Entitlements, Failure> {
        let image = bytes.restricted(to: slice)
        guard image.u32(0, bigEndian: false) == machMagic64 else { return .failure(.notMachO) }
        guard let type = image.u32(4, bigEndian: false), let subtype = image.u32(8, bigEndian: false),
              Int32(bitPattern: type) == cpuType,
              subtype & subtypeMask == UInt32(bitPattern: cpuSubtype) & subtypeMask else { return .failure(.noMatchingSlice) }
        guard let commandCount = image.u32(16, bigEndian: false), let tableSize = image.u32(20, bigEndian: false),
              Int(tableSize) <= image.count - 32, Int(commandCount) <= Int(tableSize) / 8 else { return .failure(.malformed) }
        let table = image.restricted(to: 32..<(32 + Int(tableSize)))
        var cursor = 0
        var signature: Range<Int>?
        for _ in 0..<Int(commandCount) {
            guard let command = table.u32(cursor, bigEndian: false), let size = table.u32(cursor + 4, bigEndian: false),
                  size >= 8, Int(size) <= table.count - cursor else { return .failure(.malformed) }
            if command == codeSignatureCommand {
                guard signature == nil, size >= 16, let offset = table.u32(cursor + 8, bigEndian: false),
                      let length = table.u32(cursor + 12, bigEndian: false),
                      Int(offset) <= image.count, Int(length) <= image.count - Int(offset) else { return .failure(.malformed) }
                signature = Int(offset)..<(Int(offset) + Int(length))
            }
            cursor += Int(size)
        }
        guard let signature else { return .failure(.unsigned) }
        return superBlobEntitlements(image.restricted(to: signature))
    }

    private static func superBlobEntitlements(_ blob: Bytes) -> Result<Entitlements, Failure> {
        guard blob.u32(0, bigEndian: true) == superBlobMagic, let length = blob.u32(4, bigEndian: true),
              length >= 12, Int(length) <= blob.count, let count = blob.u32(8, bigEndian: true),
              count <= 256, 12 + Int(count) * 8 <= Int(length) else { return .failure(.malformed) }
        let superBlob = blob.restricted(to: 0..<Int(length))
        var slots: [UInt32: Bytes] = [:]
        for index in 0..<Int(count) {
            let entry = 12 + index * 8
            guard let slot = superBlob.u32(entry, bigEndian: true), let offset = superBlob.u32(entry + 4, bigEndian: true),
                  Int(offset) >= 12 + Int(count) * 8, Int(offset) <= superBlob.count - 8,
                  let size = superBlob.u32(Int(offset) + 4, bigEndian: true), size >= 8,
                  Int(size) <= superBlob.count - Int(offset), slots[slot] == nil else { return .failure(.malformed) }
            slots[slot] = superBlob.restricted(to: Int(offset)..<(Int(offset) + Int(size)))
        }
        guard let directory = slots[0], directory.u32(0, bigEndian: true) == codeDirectoryMagic else {
            return .failure(.missingCodeDirectory)
        }
        guard let flags = directory.u32(12, bigEndian: true) else { return .failure(.malformed) }
        guard flags & (adHocFlag | linkerSignedFlag) == 0 else { return .failure(.adHocSignature) }
        guard let der = slots[7] else { return .failure(.missingDEREntitlements) }
        guard der.u32(0, bigEndian: true) == derEntitlementsMagic,
              let dictionary = DERReader.entitlements(der.subdata(from: 8)) else { return .failure(.malformedEntitlements) }
        let entitlements = Entitlements(der: dictionary)
        if let xml = slots[5] {
            guard xml.u32(0, bigEndian: true) == xmlEntitlementsMagic,
                  let plist = (try? PropertyListSerialization.propertyList(
                      from: xml.subdata(from: 8), options: [], format: nil
                  )) as? [String: Any] else { return .failure(.malformedEntitlements) }
            guard Entitlements(plist: plist) == entitlements else { return .failure(.entitlementsMismatch) }
        }
        return .success(entitlements)
    }
}

// MARK: Bounded reads

/// A window of the file; offsets are relative to `range`, and nothing outside it is readable.
private struct Bytes {
    let data: Data
    let range: Range<Int>

    init(data: Data) {
        self.data = data
        range = 0..<data.count
    }

    private init(data: Data, range: Range<Int>) {
        self.data = data
        self.range = range
    }

    var count: Int { range.count }

    /// A sub-window; `sub` must lie inside this one (callers check).
    func restricted(to sub: Range<Int>) -> Bytes {
        let lower = range.lowerBound + max(0, min(sub.lowerBound, count))
        let upper = range.lowerBound + max(0, min(sub.upperBound, count))
        return Bytes(data: data, range: lower..<max(lower, upper))
    }

    func subdata(from offset: Int) -> Data {
        guard offset <= count else { return Data() }
        let start = data.startIndex + range.lowerBound + offset
        return data.subdata(in: start..<(data.startIndex + range.upperBound))
    }

    func u32(_ offset: Int, bigEndian: Bool) -> UInt32? {
        read(offset, width: 4, bigEndian: bigEndian).map { UInt32(truncatingIfNeeded: $0) }
    }

    func u64(_ offset: Int, bigEndian: Bool) -> UInt64? {
        read(offset, width: 8, bigEndian: bigEndian)
    }

    private func read(_ offset: Int, width: Int, bigEndian: Bool) -> UInt64? {
        guard offset >= 0, offset <= count - width else { return nil }
        let base = data.startIndex + range.lowerBound + offset
        var value: UInt64 = 0
        for position in 0..<width {
            value = (value << 8) | UInt64(data[base + (bigEndian ? position : width - 1 - position)])
        }
        return value
    }
}

// MARK: DER entitlements

/// A value in Apple's DER entitlements encoding.
fileprivate indirect enum DERValue {
    case bool(Bool)
    case integer
    case string(String)
    case array([DERValue])
    case dictionary([String: DERValue])

    var string: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    var bool: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    var strings: [String]? {
        switch self {
        case let .string(value): return [value]
        case let .array(values): return values.compactMap(\.string)
        case .bool, .integer, .dictionary: return nil
        }
    }
}

/// `[APPLICATION 16] { INTEGER version, [CONTEXT 16] { SEQUENCE { UTF8String key, value }* } }`;
/// values are BOOLEAN, INTEGER, UTF8String, SEQUENCE (array) or `[CONTEXT 16]` (dictionary).
fileprivate enum DERReader {
    private static let applicationTag: UInt8 = 0x70
    private static let dictionaryTag: UInt8 = 0xb0
    private static let sequenceTag: UInt8 = 0x30
    private static let stringTag: UInt8 = 0x0c
    private static let booleanTag: UInt8 = 0x01
    private static let integerTag: UInt8 = 0x02
    private static let maxDepth = 16

    static func entitlements(_ data: Data) -> [String: DERValue]? {
        let bytes = [UInt8](data)
        guard let top = element(bytes, at: 0, end: bytes.count), top.tag == applicationTag, top.next == bytes.count,
              let version = element(bytes, at: top.body.lowerBound, end: top.body.upperBound), version.tag == integerTag,
              let dictionary = element(bytes, at: version.next, end: top.body.upperBound), dictionary.tag == dictionaryTag,
              dictionary.next == top.body.upperBound,
              case let .dictionary(values)? = value(bytes, dictionary, depth: 0) else { return nil }
        return values
    }

    private struct Element {
        let tag: UInt8
        let body: Range<Int>
        var next: Int { body.upperBound }
    }

    private static func element(_ bytes: [UInt8], at start: Int, end: Int) -> Element? {
        guard start >= 0, start < end - 1, end <= bytes.count else { return nil }
        let tag = bytes[start]
        let first = Int(bytes[start + 1])
        var cursor = start + 2
        var length = first
        if first & 0x80 != 0 {
            let width = first & 0x7f
            guard width >= 1, width <= 4, cursor + width <= end else { return nil }
            length = 0
            for index in 0..<width { length = (length << 8) | Int(bytes[cursor + index]) }
            cursor += width
        }
        guard length <= end - cursor else { return nil }
        return Element(tag: tag, body: cursor..<(cursor + length))
    }

    private static func children(_ bytes: [UInt8], of parent: Element) -> [Element]? {
        var result: [Element] = []
        var cursor = parent.body.lowerBound
        while cursor < parent.body.upperBound {
            guard let child = element(bytes, at: cursor, end: parent.body.upperBound) else { return nil }
            result.append(child)
            cursor = child.next
        }
        return result
    }

    private static func value(_ bytes: [UInt8], _ item: Element, depth: Int) -> DERValue? {
        guard depth < maxDepth else { return nil }
        switch item.tag {
        case booleanTag:
            guard item.body.count == 1 else { return nil }
            return .bool(bytes[item.body.lowerBound] != 0)
        case integerTag:
            return item.body.isEmpty ? nil : .integer
        case stringTag:
            guard let text = String(bytes: bytes[item.body], encoding: .utf8) else { return nil }
            return .string(text)
        case sequenceTag:
            guard let items = children(bytes, of: item) else { return nil }
            var values: [DERValue] = []
            for child in items {
                guard let parsed = value(bytes, child, depth: depth + 1) else { return nil }
                values.append(parsed)
            }
            return .array(values)
        case dictionaryTag:
            guard let pairs = children(bytes, of: item) else { return nil }
            var values: [String: DERValue] = [:]
            for pair in pairs {
                guard pair.tag == sequenceTag, let parts = children(bytes, of: pair), parts.count == 2,
                      parts[0].tag == stringTag, case let .string(key)? = value(bytes, parts[0], depth: depth + 1),
                      values[key] == nil, let parsed = value(bytes, parts[1], depth: depth + 1) else { return nil }
                values[key] = parsed
            }
            return .dictionary(values)
        default:
            return nil
        }
    }
}
