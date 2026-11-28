import Foundation

/// Container formats accepted by user font import; raw values are the expected file extensions.
public enum UserFontFormat: String, Codable, CaseIterable, Sendable, Hashable {
    case trueType = "ttf"
    case openType = "otf"
    case trueTypeCollection = "ttc"
}

/// A persisted imported font. The app supplies and verifies face names with its font registrar.
public struct UserFontRecord: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var displayName: String
    /// The name under which the app stored the imported file.
    public let fileName: String
    /// A collection can register multiple faces; retain all of their PostScript names.
    public let postScriptNames: [String]
    public let format: UserFontFormat
    public let sizeBytes: Int
    public let importedAt: Date

    public init(
        id: UUID = UUID(), displayName: String, fileName: String, postScriptNames: [String],
        format: UserFontFormat, sizeBytes: Int, importedAt: Date = Date()
    ) {
        self.id = id
        self.displayName = displayName
        self.fileName = fileName
        self.postScriptNames = postScriptNames
        self.format = format
        self.sizeBytes = sizeBytes
        self.importedAt = importedAt
    }
}

/// Container preflight only; a valid signature is not proof that the font tables can be loaded.
public enum UserFontMetadata {
    public static let maximumSizeBytes = 32 * 1024 * 1024
    /// Both SFNT and TTC need at least 12 bytes for their fixed header fields.
    public static let minimumSizeBytes = 12

    public enum ValidationError: Error, Equatable, Sendable {
        case fileTooShort
        case fileTooLarge
        case unsupportedExtension
        case invalidMagic
        case extensionMismatch(expected: UserFontFormat)
    }

    /// Checks a font already in memory and returns the format matching its validated extension.
    public static func validate(data: Data, fileName: String) throws -> UserFontFormat {
        try validate(header: data.prefix(4), fileName: fileName, sizeBytes: data.count)
    }

    /// Same check without loading the whole font. Pass at least the first four bytes and the actual file size.
    /// `00 01 00 00` allows `.ttf` or `.otf`; `true` requires `.ttf`, `OTTO` requires `.otf`,
    /// and `ttcf` requires `.ttc`. The result matches the declared extension.
    public static func validate(header: Data, fileName: String, sizeBytes: Int) throws -> UserFontFormat {
        guard sizeBytes >= minimumSizeBytes, header.count >= 4 else { throw ValidationError.fileTooShort }
        guard sizeBytes <= maximumSizeBytes else { throw ValidationError.fileTooLarge }
        let suffix = (fileName as NSString).pathExtension.lowercased()
        guard let declared = UserFontFormat(rawValue: suffix) else { throw ValidationError.unsupportedExtension }
        let expected: UserFontFormat
        switch Array(header.prefix(4)) {
        case [0x00, 0x01, 0x00, 0x00]: expected = declared == .openType ? .openType : .trueType
        case [0x74, 0x72, 0x75, 0x65]: expected = .trueType
        case [0x4F, 0x54, 0x54, 0x4F]: expected = .openType
        case [0x74, 0x74, 0x63, 0x66]: expected = .trueTypeCollection
        default: throw ValidationError.invalidMagic
        }
        guard declared == expected else { throw ValidationError.extensionMismatch(expected: expected) }
        return declared
    }
}
