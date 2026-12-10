import Foundation

public extension BookFormat {
    static let importableExtensions = Self.allCases.flatMap(\.fileExtensions)

    init?(importableExtension name: String) {
        guard Self.importableExtensions.contains(name), let format = BookFormat(fileExtension: name) else { return nil }
        self = format
    }

    func acceptsStoredExtension(_ name: String) -> Bool {
        let stored = BookFormat(importableExtension: name)
        return stored == self || (self == .plainText && stored == .markdown)
    }
}

public struct ImportFormatResolution: Sendable {
    public struct Hint: Sendable {
        public let name: String
        public let format: BookFormat
        public let inferred: Bool
    }

    public enum ArchiveKind: Equatable, Sendable {
        case zip, rar, sevenZip, epub, docx
    }

    public enum Failure: Error, Equatable, Sendable {
        case unknownType, unsupported, formatMismatch(expected: BookFormat)
    }

    public let name: String
    public let format: BookFormat
    public let inferred: Bool

    public var checksInferredText: Bool { format == .markdown || (inferred && format == .plainText) }

    public static func hint(for displayName: String, declaredExtension: () -> String?) -> Hint? {
        let suffix = (displayName as NSString).pathExtension.lowercased()
        if let format = BookFormat(importableExtension: suffix) {
            return Hint(name: suffix, format: format, inferred: false)
        }
        guard let declared = declaredExtension(), let format = BookFormat(importableExtension: declared) else { return nil }
        return Hint(name: declared, format: format, inferred: true)
    }

    public static func shouldProbeZIP(signature: ArchiveKind?, hint: Hint?) -> Bool {
        signature == .zip || (signature == nil && [.epub, .comicArchive, .docx].contains(hint?.format))
    }

    public static func copyFormat(signature: ArchiveKind?, hint: Hint?, expected: BookFormat?) -> BookFormat? {
        switch signature {
        case .zip: return hint?.format == .docx ? .docx : .comicArchive
        case .rar, .sevenZip: return .comicArchive
        case .epub: return .epub
        case .docx: return .docx
        case nil: return hint.map { hintedFormat($0, expected: expected) }
        }
    }

    public static func unsupportedFailure(for displayName: String) -> Failure {
        (displayName as NSString).pathExtension.isEmpty ? .unknownType : .unsupported
    }

    public static func resolve(
        displayName: String, hint: Hint?, archive: ArchiveKind?, expected: BookFormat?
    ) throws -> Self {
        let result: Self
        let hasSuffix = !(displayName as NSString).pathExtension.isEmpty

        func archiveFormat(_ name: String, _ format: BookFormat, alias: String? = nil) -> Self {
            if let hint, hint.name == name || hint.name == alias {
                return Self(name: hint.name, format: format, inferred: hint.inferred)
            }
            return Self(name: name, format: format, inferred: !hasSuffix)
        }

        switch archive {
        case .zip: result = archiveFormat("cbz", .comicArchive, alias: "zip")
        case .rar: result = archiveFormat("cbr", .comicArchive, alias: "rar")
        case .sevenZip: result = archiveFormat("cb7", .comicArchive, alias: "7z")
        case .epub: result = archiveFormat("epub", .epub)
        case .docx: result = archiveFormat("docx", .docx)
        case nil:
            guard let hint else { throw unsupportedFailure(for: displayName) }
            result = Self(name: hint.name, format: hintedFormat(hint, expected: expected), inferred: hint.inferred)
        }
        if let expected, expected != result.format { throw Failure.formatMismatch(expected: expected) }
        return result
    }

    private static func hintedFormat(_ hint: Hint, expected: BookFormat?) -> BookFormat {
        if expected == .plainText, hint.format == .markdown { return .plainText }
        return hint.format
    }
}
