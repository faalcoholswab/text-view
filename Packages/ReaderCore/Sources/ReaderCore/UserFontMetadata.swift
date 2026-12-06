import Foundation

public enum UserFontFormat: String, Codable, CaseIterable, Sendable, Hashable {
    case trueType = "ttf"
    case openType = "otf"
    case trueTypeCollection = "ttc"
}

public struct UserFontRecord: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var displayName: String
    public let fileName: String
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

// A valid signature does not prove the font tables can be loaded.
public enum UserFontMetadata {
    public static let maximumSizeBytes = 32 * 1024 * 1024
    public static let minimumSizeBytes = 12

    public enum ValidationError: Error, Equatable, Sendable {
        case fileTooShort
        case fileTooLarge
        case unsupportedExtension
        case invalidMagic
        case extensionMismatch(expected: UserFontFormat)
    }

    public static func validate(data: Data, fileName: String) throws -> UserFontFormat {
        try validate(header: data.prefix(4), fileName: fileName, sizeBytes: data.count)
    }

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
