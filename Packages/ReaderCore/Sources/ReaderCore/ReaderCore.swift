import Foundation

public enum BookFormat: String, Codable, CaseIterable, Sendable, Hashable {
    /// `html` was added in Stage 3 and `markdown`, `fb2`, `docx`, `mobi` in Phase 3; earlier raw
    /// values are unchanged, so stored records and backups keep decoding. Markdown files imported
    /// before Phase 3 stay `plainText` records and keep opening in the text viewer.
    case plainText, pdf, epub, comicArchive, html
    case markdown, fb2, docx, mobi

    public var displayName: String {
        switch self {
        case .plainText: return "텍스트"
        case .pdf: return "PDF"
        case .epub: return "전자책 (EPUB)"
        case .comicArchive: return "만화 압축 파일"
        case .html: return "HTML 문서"
        case .markdown: return "Markdown 문서"
        case .fb2: return "전자책 (FB2)"
        case .docx: return "Word 문서 (DOCX)"
        case .mobi: return "Kindle 전자책 (MOBI/AZW3)"
        }
    }

    public var fileExtensions: [String] {
        switch self {
        case .plainText: return ["txt", "text", "smi"]
        case .pdf: return ["pdf"]
        case .epub: return ["epub"]
        case .comicArchive: return ["cbz", "zip", "cbr", "rar", "cb7", "7z"]
        case .html: return ["html", "htm"]
        case .markdown: return ["md", "markdown"]
        case .fb2: return ["fb2"]
        case .docx: return ["docx"]
        case .mobi: return ["mobi", "azw3", "azw", "prc", "pdb"]
        }
    }

    /// Page formats store a 0-based page index in the byte-offset fields of progress and bookmarks.
    public var isPageBased: Bool {
        switch self {
        case .pdf, .comicArchive: return true
        case .plainText, .epub, .html, .markdown, .fb2, .docx, .mobi: return false
        }
    }

    /// Chapter formats store a packed `EPUBLocation` in the byte-offset fields of progress and bookmarks.
    /// Markdown, FB2, DOCX and MOBI are converted to an EPUB-compatible package and open in the EPUB viewer.
    public var usesChapterLocation: Bool {
        switch self {
        case .epub, .html, .markdown, .fb2, .docx, .mobi: return true
        case .plainText, .pdf, .comicArchive: return false
        }
    }

    public init?(fileExtension: String) {
        let suffix = fileExtension.hasPrefix(".") ? String(fileExtension.dropFirst()) : fileExtension
        guard let format = Self.allCases.first(where: { $0.fileExtensions.contains(suffix.lowercased()) }) else {
            return nil
        }
        self = format
    }
}

public struct Book: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var title: String
    public let format: BookFormat
    public var relativePath: String
    public var fileSizeBytes: UInt64
    public var preferredEncodingID: String?
    public var addedAt: Date
    public var lastOpenedAt: Date?
    /// Lowercase hex SHA-256 of the file content, when known.
    public var contentSHA256: String?
    public var folderID: UUID?
    public var tagIDs: [UUID]
    public var seriesTitle: String?
    /// Position within the series; fractional for in-between volumes such as 12.5.
    public var seriesIndex: Double?
    public var author: String?
    public var isSecretVault: Bool
    public var storageMode: BookStorageMode
    public var customVoiceID: String?

    public init(
        id: UUID = UUID(), title: String, format: BookFormat, relativePath: String,
        fileSizeBytes: UInt64, preferredEncodingID: String? = nil,
        addedAt: Date = Date(), lastOpenedAt: Date? = nil,
        contentSHA256: String? = nil, folderID: UUID? = nil, tagIDs: [UUID] = [],
        seriesTitle: String? = nil, seriesIndex: Double? = nil, author: String? = nil,
        isSecretVault: Bool = false, storageMode: BookStorageMode = .copied, customVoiceID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.format = format
        self.relativePath = relativePath
        self.fileSizeBytes = fileSizeBytes
        self.preferredEncodingID = preferredEncodingID
        self.addedAt = addedAt
        self.lastOpenedAt = lastOpenedAt
        self.contentSHA256 = contentSHA256
        self.folderID = folderID
        self.tagIDs = tagIDs
        self.seriesTitle = seriesTitle
        self.seriesIndex = seriesIndex
        self.author = author
        self.isSecretVault = isSecretVault
        self.storageMode = storageMode
        self.customVoiceID = customVoiceID
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, format, relativePath, fileSizeBytes, preferredEncodingID, addedAt, lastOpenedAt
        case contentSHA256, folderID, tagIDs, seriesTitle, seriesIndex, author, isSecretVault, storageMode
        case customVoiceID
    }

    /// Books encoded before the library-organization fields existed decode with their defaults.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(UUID.self, forKey: .id),
            title: try values.decode(String.self, forKey: .title),
            format: try values.decode(BookFormat.self, forKey: .format),
            relativePath: try values.decode(String.self, forKey: .relativePath),
            fileSizeBytes: try values.decode(UInt64.self, forKey: .fileSizeBytes),
            preferredEncodingID: try values.decodeIfPresent(String.self, forKey: .preferredEncodingID),
            addedAt: try values.decode(Date.self, forKey: .addedAt),
            lastOpenedAt: try values.decodeIfPresent(Date.self, forKey: .lastOpenedAt),
            contentSHA256: try values.decodeIfPresent(String.self, forKey: .contentSHA256),
            folderID: try values.decodeIfPresent(UUID.self, forKey: .folderID),
            tagIDs: try values.decodeIfPresent([UUID].self, forKey: .tagIDs) ?? [],
            seriesTitle: try values.decodeIfPresent(String.self, forKey: .seriesTitle),
            seriesIndex: try values.decodeIfPresent(Double.self, forKey: .seriesIndex),
            author: try values.decodeIfPresent(String.self, forKey: .author),
            isSecretVault: try values.decodeIfPresent(Bool.self, forKey: .isSecretVault) ?? false,
            storageMode: try values.enumValue(forKey: .storageMode, default: .copied),
            customVoiceID: try values.decodeIfPresent(String.self, forKey: .customVoiceID)
        )
    }
}

public struct ReadingProgress: Codable, Sendable, Hashable {
    public let bookID: UUID
    public private(set) var byteOffset: UInt64
    public private(set) var fraction: Double
    public var updatedAt: Date

    public init(bookID: UUID, byteOffset: UInt64, fraction: Double, updatedAt: Date = Date()) {
        self.bookID = bookID
        self.byteOffset = byteOffset
        self.fraction = fraction.isNaN ? 0 : min(max(fraction, 0), 1)
        self.updatedAt = updatedAt
    }

    /// Same book and position, ignoring `updatedAt`; `==` keeps comparing the timestamp too.
    public func hasSameReadingPosition(as other: ReadingProgress) -> Bool {
        bookID == other.bookID && byteOffset == other.byteOffset && fraction == other.fraction
    }

    public func validated(fileSize: UInt64) -> ReadingProgress {
        let offset = min(byteOffset, fileSize)
        let fraction = fileSize == 0 ? 0 : Double(offset) / Double(fileSize)
        return ReadingProgress(bookID: bookID, byteOffset: offset, fraction: fraction, updatedAt: updatedAt)
    }

    private enum CodingKeys: String, CodingKey { case bookID, byteOffset, fraction, updatedAt }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            bookID: try values.decode(UUID.self, forKey: .bookID),
            byteOffset: try values.decode(UInt64.self, forKey: .byteOffset),
            fraction: try values.decode(Double.self, forKey: .fraction),
            updatedAt: try values.decode(Date.self, forKey: .updatedAt)
        )
    }
}

public struct Bookmark: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public let bookID: UUID
    public let byteOffset: UInt64
    public var previewText: String
    public let createdAt: Date

    public init(id: UUID = UUID(), bookID: UUID, byteOffset: UInt64, previewText: String, createdAt: Date = Date()) {
        self.id = id
        self.bookID = bookID
        self.byteOffset = byteOffset
        self.previewText = String(previewText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey { case id, bookID, byteOffset, previewText, createdAt }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(UUID.self, forKey: .id),
            bookID: try values.decode(UUID.self, forKey: .bookID),
            byteOffset: try values.decode(UInt64.self, forKey: .byteOffset),
            previewText: try values.decode(String.self, forKey: .previewText),
            createdAt: try values.decode(Date.self, forKey: .createdAt)
        )
    }
}

public struct RemoteServer: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, CaseIterable, Sendable, Hashable {
        /// `komga` and `kavita` were added in Phase 3; earlier raw values are unchanged.
        case webDAV, opds, smb, komga, kavita

        /// HTTP(S)-based backends; `smb` is the only non-HTTP kind.
        public var usesHTTP: Bool {
            switch self {
            case .webDAV, .opds, .komga, .kavita: return true
            case .smb: return false
            }
        }
    }

    public enum ConfigurationError: Error, Equatable, Sendable {
        case endpointMustBeAbsoluteWithHost
        case endpointSchemeNotAllowed
        case endpointContainsUserInfo
        case endpointContainsQueryOrFragment
    }

    public let id: UUID
    public var name: String
    public let kind: Kind
    public let endpoint: URL
    public let credentialID: UUID?
    /// Permission to send credentials to this server's plaintext HTTP endpoint.
    public let allowsUnencryptedCredentials: Bool

    /// A server base URL, not a resource URL. Credentials are resolved separately by ID.
    public init(
        id: UUID = UUID(), name: String, kind: Kind, endpoint: URL, credentialID: UUID? = nil,
        allowsUnencryptedCredentials: Bool = false
    ) throws {
        guard endpoint.baseURL == nil,
              let parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), let host = parts.host, !host.isEmpty else {
            throw ConfigurationError.endpointMustBeAbsoluteWithHost
        }
        switch kind {
        case .webDAV, .opds, .komga, .kavita:
            guard scheme == "https" || scheme == "http" else { throw ConfigurationError.endpointSchemeNotAllowed }
        case .smb:
            guard scheme == "smb" else { throw ConfigurationError.endpointSchemeNotAllowed }
        }
        // The decoded accessors return nil when escaped bytes are not valid UTF-8, which
        // would let a present component slip through; the percent-encoded forms do not.
        guard parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil else {
            throw ConfigurationError.endpointContainsUserInfo
        }
        guard parts.percentEncodedQuery == nil, parts.percentEncodedFragment == nil else {
            throw ConfigurationError.endpointContainsQueryOrFragment
        }
        self.id = id
        self.name = name
        self.kind = kind
        self.endpoint = endpoint
        self.credentialID = credentialID
        self.allowsUnencryptedCredentials = allowsUnencryptedCredentials
    }

    /// True for plain `http` to a host that is not loopback, link-local, private IPv4/IPv6 or `.local`:
    /// credentials and content would cross an untrusted network unencrypted, so the UI warns.
    public var usesInsecureTransport: Bool {
        guard kind.usesHTTP, endpoint.scheme?.lowercased() == "http", let host = endpoint.host?.lowercased() else {
            return false
        }
        return !Self.isLocalNetworkHost(host)
    }

    static func isLocalNetworkHost(_ rawHost: String) -> Bool {
        let host = rawHost.hasPrefix("[") && rawHost.hasSuffix("]") ? String(rawHost.dropFirst().dropLast()) : rawHost
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".localhost") { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        if octets.count == 4, !octets.contains(nil) {
            let a = octets[0]!, b = octets[1]!
            return a == 127 || a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
                || (a == 169 && b == 254)
        }
        if host.contains(":") {
            return host == "::1" || host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd")
        }
        return false
    }

    private enum CodingKeys: String, CodingKey { case id, name, kind, endpoint, credentialID, allowsUnencryptedCredentials }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let endpoint = try values.decode(URL.self, forKey: .endpoint)
        // Preserve the behavior of HTTP servers saved before the consent setting existed.
        let consent = values.contains(.allowsUnencryptedCredentials)
            ? try values.decode(Bool.self, forKey: .allowsUnencryptedCredentials)
            : endpoint.scheme?.lowercased() == "http"
        try self.init(
            id: values.decode(UUID.self, forKey: .id),
            name: values.decode(String.self, forKey: .name),
            kind: values.decode(Kind.self, forKey: .kind),
            endpoint: endpoint,
            credentialID: values.decodeIfPresent(UUID.self, forKey: .credentialID),
            allowsUnencryptedCredentials: consent
        )
    }
}

public struct ViewerSettings: Codable, Sendable, Hashable {
    /// `custom` draws with `ViewerSettings.customColors`; older app versions read it as `light`.
    public enum Theme: String, Codable, CaseIterable, Sendable { case light, sepia, dark, amoled, custom }
    public enum ReadingMode: String, Codable, CaseIterable, Sendable { case paged, scroll }
    /// `followSystem` shows `theme` while the system is light and `darkTheme` while it is dark.
    public enum ThemePolicy: String, Codable, CaseIterable, Sendable { case fixed, followSystem }

    public struct Text: Codable, Sendable, Hashable {
        public enum FontStyle: String, Codable, CaseIterable, Sendable { case system, serif, rounded, monospaced }
        public enum Alignment: String, Codable, CaseIterable, Sendable { case leading, justified }
        public enum FontWeight: String, Codable, CaseIterable, Sendable { case light, regular, medium, semibold, bold }
        /// How hard line breaks inside paragraphs of plain-text files are shown.
        public enum LineBreakMode: String, Codable, CaseIterable, Sendable {
            /// The file's line breaks as written.
            case original
            /// The engine samples the file and joins lines it detects as hard-wrapped.
            case automatic
            /// Every single line break inside a paragraph is joined; blank lines still separate paragraphs.
            case removeBreaks
        }
        /// Text flow: horizontal lines, or CJK vertical columns read right to left.
        public enum WritingDirection: String, Codable, CaseIterable, Sendable {
            case horizontal, vertical

            public var koreanName: String {
                switch self {
                case .horizontal: return "가로쓰기"
                case .vertical: return "세로쓰기"
                }
            }

            /// Vertical text pages turn right to left, so forward taps, swipes, and keys flip.
            public var turnsPagesRightToLeft: Bool { self == .vertical }
        }
        /// Two pages side by side while paging TXT and EPUB; see `TextSpreadLayout`.
        public enum PageSpread: String, Codable, CaseIterable, Sendable {
            case off
            /// Only on a landscape screen where two comfortable columns fit at the text size.
            case automatic
        }

        public static let defaultFontSize: Double = 18
        public static let defaultLineHeightMultiple: Double = 1.4
        public static let defaultHorizontalMargin: Double = 20
        public static let defaultParagraphSpacing: Double = 8
        public static let defaultVerticalMargin: Double = 10
        public static let defaultLetterSpacing: Double = 0
        public static let defaultFirstLineIndent: Double = 0
        public static let defaultWordSpacing: Double = 0
        public static let letterSpacingRange: ClosedRange<Double> = -0.05...0.2
        public static let wordSpacingRange: ClosedRange<Double> = -0.1...0.5
        public static let firstLineIndentRange: ClosedRange<Double> = 0...4
        private static let fontSizeRange: ClosedRange<Double> = 8...72
        private static let lineHeightRange: ClosedRange<Double> = 1...3
        private static let marginRange: ClosedRange<Double> = 0...64
        private static let paragraphSpacingRange: ClosedRange<Double> = 0...32

        /// Clamps to 8...72 points; non-finite values use the default.
        public var fontSize: Double {
            didSet {
                fontSize = Self.validated(fontSize, in: Self.fontSizeRange, defaultValue: Self.defaultFontSize)
            }
        }

        /// Clamps to 1...3; non-finite values use the default.
        public var lineHeightMultiple: Double {
            didSet {
                lineHeightMultiple = Self.validated(
                    lineHeightMultiple, in: Self.lineHeightRange, defaultValue: Self.defaultLineHeightMultiple
                )
            }
        }

        public var horizontalMargin: Double {
            didSet {
                horizontalMargin = Self.validated(
                    horizontalMargin, in: Self.marginRange, defaultValue: Self.defaultHorizontalMargin
                )
            }
        }

        /// Space after each paragraph in points; clamps to 0...32, non-finite values use the default.
        public var paragraphSpacing: Double {
            didSet {
                paragraphSpacing = Self.validated(
                    paragraphSpacing, in: Self.paragraphSpacingRange, defaultValue: Self.defaultParagraphSpacing
                )
            }
        }

        /// Top and bottom page inset in points; clamps to 0...64, non-finite values use the default.
        public var verticalMargin: Double {
            didSet {
                verticalMargin = Self.validated(
                    verticalMargin, in: Self.marginRange, defaultValue: Self.defaultVerticalMargin
                )
            }
        }

        public var alignment: Alignment

        public var fontStyle: FontStyle

        public var customFontName: String? {
            didSet { customFontName = Self.normalizedFontName(customFontName) }
        }

        /// Extra space between characters as a fraction of the font size (em); clamps to -0.05...0.2.
        public var letterSpacing: Double {
            didSet {
                letterSpacing = Self.validated(
                    letterSpacing, in: Self.letterSpacingRange, defaultValue: Self.defaultLetterSpacing
                )
            }
        }

        /// Indent of each paragraph's first line in em; clamps to 0...4.
        public var firstLineIndent: Double {
            didSet {
                firstLineIndent = Self.validated(
                    firstLineIndent, in: Self.firstLineIndentRange, defaultValue: Self.defaultFirstLineIndent
                )
            }
        }

        /// Extra space added to each space character, in em on top of `letterSpacing`; clamps to -0.1...0.5.
        /// The text itself is never changed, so TXT byte offsets map exactly as without it.
        public var wordSpacing: Double {
            didSet {
                wordSpacing = Self.validated(wordSpacing, in: Self.wordSpacingRange, defaultValue: Self.defaultWordSpacing)
            }
        }

        public var fontWeight: FontWeight
        public var lineBreakMode: LineBreakMode
        /// Whether TXT files are scanned for chapter headings to build a table of contents.
        public var autoDetectTextChapters: Bool
        /// Raw user text with extra TXT chapter rules: comma or newline separated, `re:` entries are regexes.
        /// Capped at `maxChapterKeywordsLength` UTF-16 units; control characters other than `\n` are dropped.
        public var chapterKeywords: String {
            didSet { chapterKeywords = Self.normalizedChapterKeywords(chapterKeywords) }
        }
        /// Breaks long words at line ends with a hyphen (mostly affects Latin text).
        public var hyphenation: Bool
        /// Horizontal or vertical (CJK) text flow for TXT and EPUB; not part of reading presets.
        public var writingDirection: WritingDirection
        /// Two-page spreads while paging TXT and EPUB; not part of reading presets.
        public var pageSpread: PageSpread

        public static let maxChapterKeywordsLength = 2000

        /// Settings saved before `lineBreakMode` stored this flag; `true` maps to `.automatic`.
        public var unwrapHardLineBreaks: Bool {
            get { lineBreakMode != .original }
            set { lineBreakMode = newValue ? .automatic : .original }
        }

        public init(
            fontSize: Double = Text.defaultFontSize,
            lineHeightMultiple: Double = Text.defaultLineHeightMultiple,
            horizontalMargin: Double = Text.defaultHorizontalMargin,
            fontStyle: FontStyle = .system,
            customFontName: String? = nil,
            paragraphSpacing: Double = Text.defaultParagraphSpacing,
            verticalMargin: Double = Text.defaultVerticalMargin,
            alignment: Alignment = .leading,
            letterSpacing: Double = Text.defaultLetterSpacing,
            firstLineIndent: Double = Text.defaultFirstLineIndent,
            fontWeight: FontWeight = .regular,
            unwrapHardLineBreaks: Bool = false,
            lineBreakMode: LineBreakMode? = nil,
            autoDetectTextChapters: Bool = true,
            chapterKeywords: String = "",
            hyphenation: Bool = false,
            writingDirection: WritingDirection = .horizontal,
            wordSpacing: Double = Text.defaultWordSpacing,
            pageSpread: PageSpread = .off
        ) {
            self.pageSpread = pageSpread
            self.wordSpacing = Self.validated(wordSpacing, in: Self.wordSpacingRange, defaultValue: Self.defaultWordSpacing)
            self.autoDetectTextChapters = autoDetectTextChapters
            self.chapterKeywords = Self.normalizedChapterKeywords(chapterKeywords)
            self.hyphenation = hyphenation
            self.writingDirection = writingDirection
            self.letterSpacing = Self.validated(
                letterSpacing, in: Self.letterSpacingRange, defaultValue: Self.defaultLetterSpacing
            )
            self.firstLineIndent = Self.validated(
                firstLineIndent, in: Self.firstLineIndentRange, defaultValue: Self.defaultFirstLineIndent
            )
            self.fontWeight = fontWeight
            self.lineBreakMode = lineBreakMode ?? (unwrapHardLineBreaks ? .automatic : .original)
            self.paragraphSpacing = Self.validated(
                paragraphSpacing, in: Self.paragraphSpacingRange, defaultValue: Self.defaultParagraphSpacing
            )
            self.verticalMargin = Self.validated(
                verticalMargin, in: Self.marginRange, defaultValue: Self.defaultVerticalMargin
            )
            self.alignment = alignment
            self.fontSize = Self.validated(fontSize, in: Self.fontSizeRange, defaultValue: Self.defaultFontSize)
            self.lineHeightMultiple = Self.validated(
                lineHeightMultiple, in: Self.lineHeightRange, defaultValue: Self.defaultLineHeightMultiple
            )
            self.horizontalMargin = Self.validated(
                horizontalMargin, in: Self.marginRange, defaultValue: Self.defaultHorizontalMargin
            )
            self.fontStyle = fontStyle
            self.customFontName = Self.normalizedFontName(customFontName)
        }

        private static func validated(_ value: Double, in range: ClosedRange<Double>, defaultValue: Double) -> Double {
            guard value.isFinite else { return defaultValue }
            return min(max(value, range.lowerBound), range.upperBound)
        }

        private static func normalizedFontName(_ value: String?) -> String? {
            guard let value, value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
                return nil
            }
            let name = value.trimmingCharacters(in: .whitespaces)
            return !name.isEmpty && name.utf8.count <= 256 ? name : nil
        }

        public static func normalizedChapterKeywords(_ value: String) -> String {
            var result = ""
            var length = 0
            for character in value {
                // CRLF and other line separators become a plain `\n`.
                let kept = character.isNewline ? "\n" : String(character.unicodeScalars.filter {
                    $0.properties.generalCategory != .control
                })
                let units = kept.utf16.count
                guard length + units <= maxChapterKeywordsLength else { break }
                result += kept
                length += units
            }
            return result
        }

        private enum CodingKeys: String, CodingKey {
            case fontSize, lineHeightMultiple, horizontalMargin, fontStyle, customFontName
            case paragraphSpacing, verticalMargin, alignment
            case letterSpacing, firstLineIndent, fontWeight, unwrapHardLineBreaks, lineBreakMode
            case autoDetectTextChapters, chapterKeywords, hyphenation, writingDirection, wordSpacing, pageSpread
        }

        public func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(fontSize, forKey: .fontSize)
            try values.encode(lineHeightMultiple, forKey: .lineHeightMultiple)
            try values.encode(horizontalMargin, forKey: .horizontalMargin)
            try values.encode(fontStyle, forKey: .fontStyle)
            try values.encodeIfPresent(customFontName, forKey: .customFontName)
            try values.encode(paragraphSpacing, forKey: .paragraphSpacing)
            try values.encode(verticalMargin, forKey: .verticalMargin)
            try values.encode(alignment, forKey: .alignment)
            try values.encode(letterSpacing, forKey: .letterSpacing)
            try values.encode(firstLineIndent, forKey: .firstLineIndent)
            try values.encode(fontWeight, forKey: .fontWeight)
            try values.encode(lineBreakMode, forKey: .lineBreakMode)
            // Older app versions only read the flag.
            try values.encode(unwrapHardLineBreaks, forKey: .unwrapHardLineBreaks)
            try values.encode(autoDetectTextChapters, forKey: .autoDetectTextChapters)
            try values.encode(chapterKeywords, forKey: .chapterKeywords)
            try values.encode(hyphenation, forKey: .hyphenation)
            try values.encode(writingDirection, forKey: .writingDirection)
            try values.encode(wordSpacing, forKey: .wordSpacing)
            try values.encode(pageSpread, forKey: .pageSpread)
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                fontSize: values.lenientDouble(forKey: .fontSize) ?? Self.defaultFontSize,
                lineHeightMultiple: values.lenientDouble(forKey: .lineHeightMultiple)
                    ?? Self.defaultLineHeightMultiple,
                horizontalMargin: values.lenientDouble(forKey: .horizontalMargin)
                    ?? Self.defaultHorizontalMargin,
                fontStyle: try values.enumValue(forKey: .fontStyle, default: .system),
                customFontName: values.lenientString(forKey: .customFontName),
                paragraphSpacing: values.lenientDouble(forKey: .paragraphSpacing) ?? Self.defaultParagraphSpacing,
                verticalMargin: values.lenientDouble(forKey: .verticalMargin) ?? Self.defaultVerticalMargin,
                alignment: try values.enumValue(forKey: .alignment, default: .leading),
                letterSpacing: values.lenientDouble(forKey: .letterSpacing) ?? Self.defaultLetterSpacing,
                firstLineIndent: values.lenientDouble(forKey: .firstLineIndent) ?? Self.defaultFirstLineIndent,
                fontWeight: try values.enumValue(forKey: .fontWeight, default: .regular),
                unwrapHardLineBreaks: values.lenientBool(forKey: .unwrapHardLineBreaks) ?? false,
                lineBreakMode: values.lenientString(forKey: .lineBreakMode).flatMap(LineBreakMode.init(rawValue:)),
                autoDetectTextChapters: values.lenientBool(forKey: .autoDetectTextChapters) ?? true,
                chapterKeywords: values.lenientString(forKey: .chapterKeywords) ?? "",
                hyphenation: values.lenientBool(forKey: .hyphenation) ?? false,
                writingDirection: try values.enumValue(forKey: .writingDirection, default: .horizontal),
                wordSpacing: values.lenientDouble(forKey: .wordSpacing) ?? Self.defaultWordSpacing,
                pageSpread: try values.enumValue(forKey: .pageSpread, default: .off)
            )
        }
    }

    /// Reader chrome and page-turn behavior shared by every viewer.
    public struct ReaderBehavior: Codable, Sendable, Hashable {
        public enum PageTransition: String, Codable, CaseIterable, Sendable {
            case slide, instant
            /// The page peels away like paper (TXT and EPUB; other readers turn instantly).
            case curl

            /// The transition a turn shows: `instant` under Reduce Motion or reduced power.
            public func resolved(reduceMotion: Bool, reducedPower: Bool) -> PageTransition {
                reduceMotion || reducedPower ? .instant : self
            }
        }
        /// How a picture in an EPUB chapter opens in the zoom view.
        public enum ImageZoomTrigger: String, Codable, CaseIterable, Sendable { case longPress, tap, off }
        /// Which parts of the reading area turn pages; see `action(x:y:reversed:)`.
        public enum TapZoneLayout: String, Codable, CaseIterable, Sendable {
            /// Left third previous, right third next, bottom strip next, center menu.
            case leftRight
            /// Upper half previous, lower half next, center box menu.
            case topBottom
            /// Everything except the center box turns forward.
            case allNext
        }
        /// How strongly the reading guide dims the text outside its clear band.
        public enum ReadingGuideDimming: String, Codable, CaseIterable, Sendable { case low, medium, high }

        public static let defaultAutoPageTurnInterval: Double = 0
        public static let autoPageTurnIntervalRange: ClosedRange<Double> = 3...60
        /// Written with every encode. Settings without it predate the `.instant` default, and their
        /// `.slide` (the old default) is read once as `.instant`.
        public static let pageTransitionRevision = 1

        /// Hides the top and bottom bars a few seconds after they appear.
        public var autoHideChrome: Bool
        /// A thin single-line position footer while the bars are hidden.
        public var showStatusFooter: Bool
        public var pageTransition: PageTransition
        /// Swaps previous and next taps (`leftRight` and `topBottom` layouts) for left-handed reading.
        public var reverseTapZones: Bool
        public var tapZoneLayout: TapZoneLayout
        /// Dims the reading area while read-aloud (TTS) speaks.
        public var speechDimScreen: Bool
        /// Pauses read-aloud when headphones are unplugged or disconnected.
        public var speechPauseOnHeadphoneDisconnect: Bool
        /// Keeps the screen on while read-aloud speaks. Off by default: speech continues with the screen off.
        public var speechKeepsScreenAwake: Bool
        /// Position and percent text in the status footer; clock and battery follow their own switches.
        public var showFooterProgress: Bool
        /// A draggable clear band over a few lines with the rest of the reading surface dimmed.
        public var readingGuideEnabled: Bool
        public var readingGuideDimming: ReadingGuideDimming
        public var keepScreenAwake: Bool
        /// A long press by default, so a tap on a picture still turns the page.
        public var imageZoomTrigger: ImageZoomTrigger
        /// Compact previous/next buttons beside the bottom slider that jump between chapters and bookmarks.
        public var showQuickNavigationButtons: Bool
        /// Retired automatic page-turn interval. Kept in the wire format for older settings,
        /// backups and sync payloads; current readers never act on it.
        public var autoPageTurnInterval: Double {
            didSet {
                autoPageTurnInterval = Self.validatedAutoPageTurnInterval(autoPageTurnInterval)
            }
        }
        /// Skips decorative symbol runs and divider lines during read-aloud (TTS).
        public var speechSkipSymbols: Bool
        /// Symbols read-aloud never speaks while `speechSkipSymbols` is on; divider runs are skipped regardless.
        public var speechSkippedCharacters: String {
            didSet { speechSkippedCharacters = Self.normalizedSkippedCharacters(speechSkippedCharacters) }
        }
        /// Current time in the reading status footer.
        public var showClock: Bool
        /// Battery level in the reading status footer.
        public var showBattery: Bool

        public static let defaultSpeechSkippedCharacters = "★☆◆◇■□▲△▼▽●○◎◈※♡♥♤♠♧♣♩♪♫♬†‡§"
        public static let maxSpeechSkippedCharacters = 128

        public init(
            autoHideChrome: Bool = true, showStatusFooter: Bool = true, pageTransition: PageTransition = .instant,
            reverseTapZones: Bool = false, keepScreenAwake: Bool = false, imageZoomTrigger: ImageZoomTrigger = .longPress,
            showQuickNavigationButtons: Bool = true,
            autoPageTurnInterval: Double = ReaderBehavior.defaultAutoPageTurnInterval,
            speechSkipSymbols: Bool = true,
            speechSkippedCharacters: String = ReaderBehavior.defaultSpeechSkippedCharacters,
            showClock: Bool = false, showBattery: Bool = false,
            tapZoneLayout: TapZoneLayout = .leftRight,
            speechDimScreen: Bool = false, speechPauseOnHeadphoneDisconnect: Bool = true,
            showFooterProgress: Bool = true,
            readingGuideEnabled: Bool = false, readingGuideDimming: ReadingGuideDimming = .medium,
            speechKeepsScreenAwake: Bool = false
        ) {
            self.speechKeepsScreenAwake = speechKeepsScreenAwake
            self.readingGuideEnabled = readingGuideEnabled
            self.readingGuideDimming = readingGuideDimming
            self.tapZoneLayout = tapZoneLayout
            self.speechDimScreen = speechDimScreen
            self.speechPauseOnHeadphoneDisconnect = speechPauseOnHeadphoneDisconnect
            self.showFooterProgress = showFooterProgress
            self.speechSkippedCharacters = Self.normalizedSkippedCharacters(speechSkippedCharacters)
            self.showClock = showClock
            self.showBattery = showBattery
            self.autoHideChrome = autoHideChrome
            self.showStatusFooter = showStatusFooter
            self.pageTransition = pageTransition
            self.reverseTapZones = reverseTapZones
            self.keepScreenAwake = keepScreenAwake
            self.imageZoomTrigger = imageZoomTrigger
            self.showQuickNavigationButtons = showQuickNavigationButtons
            self.autoPageTurnInterval = Self.validatedAutoPageTurnInterval(autoPageTurnInterval)
            self.speechSkipSymbols = speechSkipSymbols
        }

        private static func validatedAutoPageTurnInterval(_ value: Double) -> Double {
            guard value.isFinite, value > 0 else { return 0 }
            return min(max(value.rounded(), autoPageTurnIntervalRange.lowerBound), autoPageTurnIntervalRange.upperBound)
        }

        /// Drops whitespace, control characters, and repeats, keeping the first `maxSpeechSkippedCharacters` scalars.
        private static func normalizedSkippedCharacters(_ value: String) -> String {
            var seen = Set<Unicode.Scalar>()
            var result = String.UnicodeScalarView()
            for scalar in value.unicodeScalars where result.count < maxSpeechSkippedCharacters {
                let properties = scalar.properties
                guard !properties.isWhitespace, properties.generalCategory != .control,
                      properties.generalCategory != .format, seen.insert(scalar).inserted else { continue }
                result.append(scalar)
            }
            return String(result)
        }

        private enum CodingKeys: String, CodingKey {
            case autoHideChrome, showStatusFooter, pageTransition, reverseTapZones, keepScreenAwake, imageZoomTrigger
            case showQuickNavigationButtons, autoPageTurnInterval, speechSkipSymbols
            case readAloudIgnoredSymbols, showClock, showBattery
            case legacySpeechSkippedCharacters = "speechSkippedCharacters"
            case tapZoneLayout, speechDimScreen, speechPauseOnHeadphoneDisconnect, showFooterProgress
            case pageTransitionRevision, readingGuideEnabled, readingGuideDimming, speechKeepsScreenAwake
        }

        public func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(autoHideChrome, forKey: .autoHideChrome)
            try values.encode(showStatusFooter, forKey: .showStatusFooter)
            try values.encode(pageTransition, forKey: .pageTransition)
            try values.encode(Self.pageTransitionRevision, forKey: .pageTransitionRevision)
            try values.encode(reverseTapZones, forKey: .reverseTapZones)
            try values.encode(keepScreenAwake, forKey: .keepScreenAwake)
            try values.encode(imageZoomTrigger, forKey: .imageZoomTrigger)
            try values.encode(showQuickNavigationButtons, forKey: .showQuickNavigationButtons)
            try values.encode(autoPageTurnInterval, forKey: .autoPageTurnInterval)
            try values.encode(speechSkipSymbols, forKey: .speechSkipSymbols)
            try values.encode(speechSkippedCharacters, forKey: .readAloudIgnoredSymbols)
            try values.encode(showClock, forKey: .showClock)
            try values.encode(showBattery, forKey: .showBattery)
            try values.encode(tapZoneLayout, forKey: .tapZoneLayout)
            try values.encode(speechDimScreen, forKey: .speechDimScreen)
            try values.encode(speechPauseOnHeadphoneDisconnect, forKey: .speechPauseOnHeadphoneDisconnect)
            try values.encode(showFooterProgress, forKey: .showFooterProgress)
            try values.encode(readingGuideEnabled, forKey: .readingGuideEnabled)
            try values.encode(readingGuideDimming, forKey: .readingGuideDimming)
            try values.encode(speechKeepsScreenAwake, forKey: .speechKeepsScreenAwake)
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = ReaderBehavior()
            let revision = (try? values.decodeIfPresent(Int.self, forKey: .pageTransitionRevision)) ?? nil
            var pageTransition: PageTransition = try values.enumValue(
                forKey: .pageTransition, default: defaults.pageTransition
            )
            if (revision ?? 0) < Self.pageTransitionRevision, pageTransition == .slide { pageTransition = .instant }
            self.init(
                autoHideChrome: values.lenientBool(forKey: .autoHideChrome) ?? defaults.autoHideChrome,
                showStatusFooter: values.lenientBool(forKey: .showStatusFooter) ?? defaults.showStatusFooter,
                pageTransition: pageTransition,
                reverseTapZones: values.lenientBool(forKey: .reverseTapZones) ?? defaults.reverseTapZones,
                keepScreenAwake: values.lenientBool(forKey: .keepScreenAwake) ?? defaults.keepScreenAwake,
                imageZoomTrigger: try values.enumValue(forKey: .imageZoomTrigger, default: defaults.imageZoomTrigger),
                showQuickNavigationButtons: values.lenientBool(forKey: .showQuickNavigationButtons)
                    ?? defaults.showQuickNavigationButtons,
                autoPageTurnInterval: values.lenientDouble(forKey: .autoPageTurnInterval)
                    ?? defaults.autoPageTurnInterval,
                speechSkipSymbols: values.lenientBool(forKey: .speechSkipSymbols)
                    ?? defaults.speechSkipSymbols,
                speechSkippedCharacters: values.lenientString(forKey: .readAloudIgnoredSymbols)
                    ?? values.lenientString(forKey: .legacySpeechSkippedCharacters)
                    ?? defaults.speechSkippedCharacters,
                showClock: values.lenientBool(forKey: .showClock) ?? defaults.showClock,
                showBattery: values.lenientBool(forKey: .showBattery) ?? defaults.showBattery,
                tapZoneLayout: try values.enumValue(forKey: .tapZoneLayout, default: defaults.tapZoneLayout),
                speechDimScreen: values.lenientBool(forKey: .speechDimScreen) ?? defaults.speechDimScreen,
                speechPauseOnHeadphoneDisconnect: values.lenientBool(forKey: .speechPauseOnHeadphoneDisconnect)
                    ?? defaults.speechPauseOnHeadphoneDisconnect,
                showFooterProgress: values.lenientBool(forKey: .showFooterProgress) ?? defaults.showFooterProgress,
                readingGuideEnabled: values.lenientBool(forKey: .readingGuideEnabled) ?? defaults.readingGuideEnabled,
                readingGuideDimming: try values.enumValue(
                    forKey: .readingGuideDimming, default: defaults.readingGuideDimming
                ),
                speechKeepsScreenAwake: values.lenientBool(forKey: .speechKeepsScreenAwake)
                    ?? defaults.speechKeepsScreenAwake
            )
        }
    }

    public struct Comic: Codable, Sendable, Hashable {
        public var readingDirection: ComicReadingDirection
        public var fitMode: ComicFitMode
        /// Two-page spreads: never, in landscape / wide layouts only, or always.
        public var spreadMode: ComicSpreadMode
        /// The first page (the cover) is shown on its own in a spread.
        public var coverPageAlone: Bool
        /// A page wider than tall (a printed spread) is shown on its own in a spread.
        public var widePageAlone: Bool
        /// Trims blank page margins detected from the pixels.
        public var marginCropMode: ComicMarginCropMode
        /// Neighbouring pages use a common crop so page size does not jump while turning.
        public var matchAdjacentCropScale: Bool
        public var imageCorrection: ComicImageCorrectionPreset

        public init(
            readingDirection: ComicReadingDirection = .leftToRight, fitMode: ComicFitMode = .fitScreen,
            spreadMode: ComicSpreadMode = .automatic, coverPageAlone: Bool = true, widePageAlone: Bool = true,
            marginCropMode: ComicMarginCropMode = .off, matchAdjacentCropScale: Bool = true,
            imageCorrection: ComicImageCorrectionPreset = .off
        ) {
            self.readingDirection = readingDirection
            self.fitMode = fitMode
            self.spreadMode = spreadMode
            self.coverPageAlone = coverPageAlone
            self.widePageAlone = widePageAlone
            self.marginCropMode = marginCropMode
            self.matchAdjacentCropScale = matchAdjacentCropScale
            self.imageCorrection = imageCorrection
        }

        // `pageFit` is the Stage 1 key ("fitPage" / "fitWidth"); it is only read, never written.
        private enum CodingKeys: String, CodingKey {
            case readingDirection, fitMode, pageFit
            case spreadMode, coverPageAlone, widePageAlone, marginCropMode, matchAdjacentCropScale
            case imageCorrection
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let fitMode = values.lenientString(forKey: .fitMode).flatMap(ComicFitMode.init(rawValue:))
                ?? values.lenientString(forKey: .pageFit).flatMap(ComicFitMode.init(legacyPageFit:))
                ?? .fitScreen
            self.init(
                readingDirection: try values.enumValue(forKey: .readingDirection, default: .leftToRight),
                fitMode: fitMode,
                spreadMode: try values.enumValue(forKey: .spreadMode, default: .automatic),
                coverPageAlone: values.lenientBool(forKey: .coverPageAlone) ?? true,
                widePageAlone: values.lenientBool(forKey: .widePageAlone) ?? true,
                marginCropMode: try values.enumValue(forKey: .marginCropMode, default: .off),
                matchAdjacentCropScale: values.lenientBool(forKey: .matchAdjacentCropScale) ?? true,
                imageCorrection: try values.enumValue(forKey: .imageCorrection, default: .off)
            )
        }

        public func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(readingDirection, forKey: .readingDirection)
            try values.encode(fitMode, forKey: .fitMode)
            try values.encode(spreadMode, forKey: .spreadMode)
            try values.encode(coverPageAlone, forKey: .coverPageAlone)
            try values.encode(widePageAlone, forKey: .widePageAlone)
            try values.encode(marginCropMode, forKey: .marginCropMode)
            try values.encode(matchAdjacentCropScale, forKey: .matchAdjacentCropScale)
            try values.encode(imageCorrection, forKey: .imageCorrection)
        }
    }

    /// PDF layout; zoom itself is per session and not stored.
    public struct PDF: Codable, Sendable, Hashable {
        /// Nested so the name never clashes with PDFKit's `PDFDisplayMode` in the app.
        public enum DisplayMode: String, Codable, CaseIterable, Sendable {
            case singleContinuous, singlePage, twoUpContinuous, twoUp

            public var koreanName: String {
                switch self {
                case .singleContinuous: return "한 쪽 연속"
                case .singlePage: return "한 쪽씩"
                case .twoUpContinuous: return "두 쪽 연속"
                case .twoUp: return "두 쪽씩"
                }
            }

            public var isContinuous: Bool { self == .singleContinuous || self == .twoUpContinuous }
            public var isTwoUp: Bool { self == .twoUpContinuous || self == .twoUp }
        }

        public enum FitMode: String, Codable, CaseIterable, Sendable {
            case fitWidth, fitPage

            public var koreanName: String {
                switch self {
                case .fitWidth: return "폭 맞춤"
                case .fitPage: return "화면 맞춤"
                }
            }
        }

        public enum MarginCropMode: String, Codable, CaseIterable, Sendable {
            case off, uniform, oddEven, perPage
        }

        public var displayMode: DisplayMode
        public var fitMode: FitMode
        /// The thumbnail scrubber bar under the page while the chrome is shown.
        public var showsThumbnails: Bool
        public var marginCropMode: MarginCropMode

        public init(
            displayMode: DisplayMode = .singleContinuous, fitMode: FitMode = .fitWidth,
            showsThumbnails: Bool = true, marginCropMode: MarginCropMode = .off
        ) {
            self.displayMode = displayMode
            self.fitMode = fitMode
            self.showsThumbnails = showsThumbnails
            self.marginCropMode = marginCropMode
        }

        private enum CodingKeys: String, CodingKey { case displayMode, fitMode, showsThumbnails, marginCropMode }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                displayMode: try values.enumValue(forKey: .displayMode, default: .singleContinuous),
                fitMode: try values.enumValue(forKey: .fitMode, default: .fitWidth),
                showsThumbnails: values.lenientBool(forKey: .showsThumbnails) ?? true,
                marginCropMode: try values.enumValue(forKey: .marginCropMode, default: .off)
            )
        }
    }

    /// Non-touch reader inputs: volume keys, a game controller, and Back Tap. Everything is off
    /// by default, also for settings saved before this existed.
    public struct HardwareInput: Codable, Sendable, Hashable {
        public enum GamepadButton: String, Codable, CaseIterable, Sendable {
            case dpadUp, dpadDown, dpadLeft, dpadRight
            case leftShoulder, rightShoulder, leftTrigger, rightTrigger
            case buttonA, buttonB, buttonX, buttonY

            /// D-pad left/right follow the reading direction like the arrow keys do.
            public var isHorizontalDirection: Bool { self == .dpadLeft || self == .dpadRight }
        }

        public static let defaultGamepadMapping: [GamepadButton: ReaderRemoteCommand] = [
            .dpadUp: .previousPage, .dpadDown: .nextPage, .dpadLeft: .previousPage, .dpadRight: .nextPage,
            .leftShoulder: .previousPage, .rightShoulder: .nextPage,
            .leftTrigger: .toggleDimScreen, .rightTrigger: .toggleAutoScroll,
            .buttonA: .nextPage, .buttonB: .previousPage, .buttonX: .addBookmark, .buttonY: .toggleTTS,
        ]

        /// Volume up turns back and volume down turns forward unless `volumeKeysInverted`.
        public var volumeKeysTurnPages: Bool
        public var volumeKeysInverted: Bool
        public var gamepadEnabled: Bool
        /// A button without an entry does nothing.
        public var gamepadMapping: [GamepadButton: ReaderRemoteCommand]
        public var backTapEnabled: Bool
        public var backTapSensitivity: BackTapSensitivity
        /// What a double tap on the back of the device does.
        public var backTapCommand: ReaderRemoteCommand
        // Allowing remote control is a per-device choice kept outside these synced settings; an
        // older `bonjourRemoteEnabled` key in synced or restored JSON is ignored.

        public init(
            volumeKeysTurnPages: Bool = false, volumeKeysInverted: Bool = false, gamepadEnabled: Bool = false,
            gamepadMapping: [GamepadButton: ReaderRemoteCommand] = HardwareInput.defaultGamepadMapping,
            backTapEnabled: Bool = false, backTapSensitivity: BackTapSensitivity = .medium,
            backTapCommand: ReaderRemoteCommand = .nextPage
        ) {
            self.volumeKeysTurnPages = volumeKeysTurnPages
            self.volumeKeysInverted = volumeKeysInverted
            self.gamepadEnabled = gamepadEnabled
            self.gamepadMapping = gamepadMapping
            self.backTapEnabled = backTapEnabled
            self.backTapSensitivity = backTapSensitivity
            self.backTapCommand = backTapCommand
        }

        /// The command for a pressed button; left/right swap when pages turn right to left.
        public func command(for button: GamepadButton, rightToLeft: Bool) -> ReaderRemoteCommand? {
            guard let command = gamepadMapping[button] else { return nil }
            guard rightToLeft, button.isHorizontalDirection else { return command }
            switch command {
            case .previousPage: return .nextPage
            case .nextPage: return .previousPage
            default: return command
            }
        }

        /// The page turn for one volume key press.
        public func volumeCommand(louder: Bool) -> ReaderRemoteCommand {
            louder != volumeKeysInverted ? .previousPage : .nextPage
        }

        private enum CodingKeys: String, CodingKey {
            case volumeKeysTurnPages, volumeKeysInverted, gamepadEnabled, gamepadMapping
            case backTapEnabled, backTapSensitivity, backTapCommand
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            // Stored as a string map so the JSON stays an object; unknown buttons or commands are dropped.
            let mapping = ((try? values.decodeIfPresent([String: LenientElement<String>].self, forKey: .gamepadMapping))
                ?? nil).map { raw in
                    Dictionary(uniqueKeysWithValues: raw.compactMap { key, value -> (GamepadButton, ReaderRemoteCommand)? in
                        guard let button = GamepadButton(rawValue: key),
                              let command = value.value.flatMap(ReaderRemoteCommand.init(rawValue:)) else { return nil }
                        return (button, command)
                    })
                }
            self.init(
                volumeKeysTurnPages: values.lenientBool(forKey: .volumeKeysTurnPages) ?? false,
                volumeKeysInverted: values.lenientBool(forKey: .volumeKeysInverted) ?? false,
                gamepadEnabled: values.lenientBool(forKey: .gamepadEnabled) ?? false,
                gamepadMapping: mapping ?? Self.defaultGamepadMapping,
                backTapEnabled: values.lenientBool(forKey: .backTapEnabled) ?? false,
                backTapSensitivity: try values.enumValue(forKey: .backTapSensitivity, default: .medium),
                backTapCommand: try values.enumValue(forKey: .backTapCommand, default: .nextPage)
            )
        }

        public func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(volumeKeysTurnPages, forKey: .volumeKeysTurnPages)
            try values.encode(volumeKeysInverted, forKey: .volumeKeysInverted)
            try values.encode(gamepadEnabled, forKey: .gamepadEnabled)
            try values.encode(
                Dictionary(uniqueKeysWithValues: gamepadMapping.map { ($0.key.rawValue, $0.value.rawValue) }),
                forKey: .gamepadMapping
            )
            try values.encode(backTapEnabled, forKey: .backTapEnabled)
            try values.encode(backTapSensitivity, forKey: .backTapSensitivity)
            try values.encode(backTapCommand, forKey: .backTapCommand)
        }
    }

    public var theme: Theme
    public var readingMode: ReadingMode
    public var text: Text
    public var comic: Comic
    public var pdf: PDF
    /// EPUB and HTML documents; font size, line height, margin, and theme come from `text` and `theme`.
    public var epubRenderMode: EPUBRenderMode
    public var reader: ReaderBehavior
    /// Colors of the `custom` theme; kept while another theme is chosen.
    public var customColors: CustomThemeColors
    /// Reader-saved presets, at most `maxUserPresets`, ids unique.
    public var userPresets: [ReadingPreset] {
        didSet { userPresets = Self.normalizedPresets(userPresets) }
    }
    public var speech: Speech
    public var autoScroll: AutoScroll
    public var rsvp: RSVP
    /// Saved color pairs; keeps the first record per ID, up to `CustomThemePreset.maxPresets`.
    public var customThemePresets: [CustomThemePreset] {
        didSet { customThemePresets = CustomThemePreset.normalized(customThemePresets) }
    }
    public var hardwareInput: HardwareInput
    /// `fixed` (the default) always shows `theme`; see `displayedTheme(systemIsDark:)`.
    public var themePolicy: ThemePolicy
    /// The theme shown while the system is dark under `followSystem`.
    public var darkTheme: Theme
    /// Colors of `darkTheme` when it is `custom`, apart from the light choice's `customColors`.
    public var darkCustomColors: CustomThemeColors

    public static let maxUserPresets = 12

    public init(
        theme: Theme = .light, readingMode: ReadingMode = .paged, text: Text = Text(), comic: Comic = Comic(),
        epubRenderMode: EPUBRenderMode = .richWithImages, reader: ReaderBehavior = ReaderBehavior(),
        customColors: CustomThemeColors = .default, userPresets: [ReadingPreset] = [], pdf: PDF = PDF(),
        speech: Speech = Speech(), autoScroll: AutoScroll = AutoScroll(), rsvp: RSVP = RSVP(),
        customThemePresets: [CustomThemePreset] = [], hardwareInput: HardwareInput = HardwareInput(),
        themePolicy: ThemePolicy = .fixed, darkTheme: Theme = .dark, darkCustomColors: CustomThemeColors? = nil
    ) {
        self.theme = theme
        self.themePolicy = themePolicy
        self.darkTheme = darkTheme
        self.darkCustomColors = darkCustomColors ?? customColors
        self.readingMode = readingMode
        self.text = text
        self.comic = comic
        self.pdf = pdf
        self.epubRenderMode = epubRenderMode
        self.reader = reader
        self.customColors = customColors
        self.userPresets = Self.normalizedPresets(userPresets)
        self.speech = speech
        self.autoScroll = autoScroll
        self.rsvp = rsvp
        self.customThemePresets = CustomThemePreset.normalized(customThemePresets)
        self.hardwareInput = hardwareInput
    }

    private static func normalizedPresets(_ presets: [ReadingPreset]) -> [ReadingPreset] {
        var seen = Set<UUID>()
        return Array(presets.filter { seen.insert($0.id).inserted }.prefix(maxUserPresets))
    }

    private enum CodingKeys: String, CodingKey {
        case theme, readingMode, text, comic, epubRenderMode, reader, customColors, userPresets, pdf
        case speech, autoScroll, rsvp, customThemePresets, hardwareInput, themePolicy, darkTheme, darkCustomColors
    }

    /// Top-level keys of the look and layout a book (or later a series) can set apart from the app
    /// default; reader behavior, speech, presets, and input settings are always shared.
    static let layeredKeyNames: Set<String> = Set([
        CodingKeys.theme, .themePolicy, .darkTheme, .customColors, .darkCustomColors, .readingMode, .text,
        .epubRenderMode, .comic, .pdf,
    ].map(\.stringValue))

    /// Whether the dark choice is the one shown while the system appearance is (or is not) dark.
    public func showsDarkChoice(systemIsDark: Bool) -> Bool {
        themePolicy == .followSystem && systemIsDark
    }

    /// The theme to draw while the system appearance is (or is not) dark.
    public func displayedTheme(systemIsDark: Bool) -> Theme {
        showsDarkChoice(systemIsDark: systemIsDark) ? darkTheme : theme
    }

    /// The custom colors that go with `displayedTheme(systemIsDark:)`.
    public func displayedCustomColors(systemIsDark: Bool) -> CustomThemeColors {
        showsDarkChoice(systemIsDark: systemIsDark) ? darkCustomColors : customColors
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // Settings saved before `reader` existed carry the old `scroll` default, which never applied
        // to EPUB; they move to page turning, the new default. Newer settings keep their choice.
        let isLegacy = !values.contains(.reader)
        let storedMode: ReadingMode = try values.enumValue(forKey: .readingMode, default: .paged)
        let customColors = (try? values.decodeIfPresent(CustomThemeColors.self, forKey: .customColors)) ?? .default
        self.init(
            theme: try values.enumValue(forKey: .theme, default: .light),
            readingMode: isLegacy ? .paged : storedMode,
            text: (try? values.decodeIfPresent(Text.self, forKey: .text)) ?? Text(),
            comic: (try? values.decodeIfPresent(Comic.self, forKey: .comic)) ?? Comic(),
            epubRenderMode: try values.enumValue(forKey: .epubRenderMode, default: .richWithImages),
            reader: (try? values.decodeIfPresent(ReaderBehavior.self, forKey: .reader)) ?? ReaderBehavior(),
            customColors: customColors,
            // One unreadable preset never costs the others.
            userPresets: ((try? values.decodeIfPresent([LenientElement<ReadingPreset>].self, forKey: .userPresets))
                ?? nil)?.compactMap(\.value) ?? [],
            pdf: (try? values.decodeIfPresent(PDF.self, forKey: .pdf)) ?? PDF(),
            speech: (try? values.decodeIfPresent(Speech.self, forKey: .speech)) ?? Speech(),
            autoScroll: (try? values.decodeIfPresent(AutoScroll.self, forKey: .autoScroll)) ?? AutoScroll(),
            rsvp: (try? values.decodeIfPresent(RSVP.self, forKey: .rsvp)) ?? RSVP(),
            customThemePresets: (try? values.decode([LenientElement<CustomThemePreset>].self, forKey: .customThemePresets))?
                .compactMap(\.value) ?? [],
            hardwareInput: (try? values.decodeIfPresent(HardwareInput.self, forKey: .hardwareInput)) ?? HardwareInput(),
            themePolicy: try values.enumValue(forKey: .themePolicy, default: .fixed),
            darkTheme: try values.enumValue(forKey: .darkTheme, default: .dark),
            // Settings from before the dark choice had its own colors start with the light ones.
            darkCustomColors: (try? values.decodeIfPresent(CustomThemeColors.self, forKey: .darkCustomColors)) ?? nil
        )
    }

    /// The settings with the preset's theme, colors, and typography; see `ReadingPreset.applied(to:)`.
    public func applying(_ preset: ReadingPreset) -> ViewerSettings { preset.applied(to: self) }
}

extension ViewerSettings.Theme {
    /// Dark and AMOLED are dark; `custom` is dark when its background is darker than its text.
    public func isDark(custom colors: CustomThemeColors) -> Bool {
        switch self {
        case .light, .sepia: return false
        case .dark, .amoled: return true
        case .custom: return Self.luminance(colors.backgroundRGB) < Self.luminance(colors.textRGB)
        }
    }

    private static func luminance(_ rgb: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let value = Double((rgb >> shift) & 0xFF) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }
}

/// Colors of the custom theme as uppercase `#RRGGBB`; invalid input falls back to the default color.
public struct CustomThemeColors: Codable, Sendable, Hashable {
    public static let defaultBackgroundHex = "#FBFAF7"
    public static let defaultTextHex = "#26221F"
    public static let `default` = CustomThemeColors()

    public var backgroundHex: String {
        didSet { backgroundHex = Self.normalizedHex(backgroundHex) ?? Self.defaultBackgroundHex }
    }
    public var textHex: String {
        didSet { textHex = Self.normalizedHex(textHex) ?? Self.defaultTextHex }
    }

    public init(backgroundHex: String = CustomThemeColors.defaultBackgroundHex,
                textHex: String = CustomThemeColors.defaultTextHex) {
        self.backgroundHex = Self.normalizedHex(backgroundHex) ?? Self.defaultBackgroundHex
        self.textHex = Self.normalizedHex(textHex) ?? Self.defaultTextHex
    }

    public init(backgroundRGB: UInt32, textRGB: UInt32) {
        self.init(backgroundHex: Self.hex(backgroundRGB), textHex: Self.hex(textRGB))
    }

    /// `0xRRGGBB` of `backgroundHex`.
    public var backgroundRGB: UInt32 { Self.rgb(fromHex: backgroundHex) ?? 0 }
    /// `0xRRGGBB` of `textHex`.
    public var textRGB: UInt32 { Self.rgb(fromHex: textHex) ?? 0 }

    /// Accepts `RGB` or `RRGGBB` with an optional `#` and surrounding whitespace; nil when invalid.
    public static func normalizedHex(_ value: String) -> String? {
        rgb(fromHex: value).map(hex)
    }

    public static func rgb(fromHex value: String) -> UInt32? {
        var digits = Substring(value.trimmingCharacters(in: .whitespacesAndNewlines))
        if digits.hasPrefix("#") { digits = digits.dropFirst() }
        guard digits.count == 3 || digits.count == 6,
              digits.unicodeScalars.allSatisfy(\.properties.isASCIIHexDigit) else { return nil }
        let expanded = digits.count == 3 ? String(digits.flatMap { [$0, $0] }) : String(digits)
        return UInt32(expanded, radix: 16)
    }

    public static func hex(_ rgb: UInt32) -> String {
        let value = rgb & 0xFFFFFF
        let digits = String(value, radix: 16, uppercase: true)
        return "#" + String(repeating: "0", count: 6 - digits.count) + digits
    }

    private enum CodingKeys: String, CodingKey { case backgroundHex, textHex }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            backgroundHex: values.lenientString(forKey: .backgroundHex) ?? Self.defaultBackgroundHex,
            textHex: values.lenientString(forKey: .textHex) ?? Self.defaultTextHex
        )
    }
}

/// A named look: theme, custom colors, and typography. Built-ins have fixed ids.
public struct ReadingPreset: Codable, Sendable, Hashable, Identifiable {
    public static let maxNameLength = 24

    public let id: UUID
    public var name: String {
        didSet {
            if name != oldValue { name = Self.normalizedName(name) }
        }
    }
    /// The light or (when the theme follows the system) dark theme choice.
    public enum ThemeSlot: String, Codable, Sendable { case light, dark }

    public var theme: ViewerSettings.Theme
    public var customColors: CustomThemeColors
    public var text: ViewerSettings.Text
    /// The choice a saved preset was captured from; nil for built-ins and presets saved before it
    /// was recorded, which target a choice by the theme's brightness.
    public var capturedSlot: ThemeSlot?

    /// Captures the theme and colors shown while the system is (or is not) dark, the choice they
    /// came from, and the typography.
    public init(id: UUID = UUID(), name: String, capturing settings: ViewerSettings, systemIsDark: Bool = false) {
        self.init(id: id, name: Self.normalizedName(name), theme: settings.displayedTheme(systemIsDark: systemIsDark),
                  customColors: settings.displayedCustomColors(systemIsDark: systemIsDark), text: settings.text,
                  capturedSlot: settings.showsDarkChoice(systemIsDark: systemIsDark) ? .dark : .light)
    }

    init(id: UUID, name: String, theme: ViewerSettings.Theme, customColors: CustomThemeColors, text: ViewerSettings.Text,
         capturedSlot: ThemeSlot? = nil) {
        self.id = id
        self.name = Self.cleanedName(name)
        self.theme = theme
        self.customColors = customColors
        self.text = text
        self.capturedSlot = capturedSlot
    }

    /// Copies theme, custom colors, and typography; line-break cleanup and TXT chapter rules stay as they were.
    /// When the theme follows the system, the theme and its colors fill the captured choice (without
    /// one, the dark choice for a dark theme and the light one otherwise); the other choice stays.
    public func applied(to settings: ViewerSettings) -> ViewerSettings {
        var result = settings
        let slot = capturedSlot ?? (theme.isDark(custom: customColors) ? .dark : .light)
        if settings.themePolicy == .followSystem && slot == .dark {
            result.darkTheme = theme
            result.darkCustomColors = customColors
        } else {
            result.theme = theme
            result.customColors = customColors
        }
        result.text.fontSize = text.fontSize
        result.text.lineHeightMultiple = text.lineHeightMultiple
        result.text.horizontalMargin = text.horizontalMargin
        result.text.verticalMargin = text.verticalMargin
        result.text.paragraphSpacing = text.paragraphSpacing
        result.text.alignment = text.alignment
        result.text.fontStyle = text.fontStyle
        result.text.customFontName = text.customFontName
        result.text.letterSpacing = text.letterSpacing
        result.text.firstLineIndent = text.firstLineIndent
        result.text.wordSpacing = text.wordSpacing
        result.text.fontWeight = text.fontWeight
        result.text.hyphenation = text.hyphenation
        return result
    }

    /// Whether applying the preset would change nothing.
    public func matches(_ settings: ViewerSettings) -> Bool { applied(to: settings) == settings }

    public static let builtIns: [ReadingPreset] = [
        ReadingPreset(
            id: builtInID(1), name: "문단 산책", theme: .light, customColors: .default,
            text: .init(fontSize: 21, lineHeightMultiple: 1.8, horizontalMargin: 24, paragraphSpacing: 17,
                        verticalMargin: 15)
        ),
        ReadingPreset(
            id: builtInID(2), name: "잉크 정원", theme: .sepia, customColors: .default,
            text: .init(fontSize: 19, lineHeightMultiple: 1.5, horizontalMargin: 30, fontStyle: .serif,
                        paragraphSpacing: 7, verticalMargin: 23, firstLineIndent: 0.75)
        ),
        ReadingPreset(
            id: builtInID(3), name: "새벽 안개", theme: .dark, customColors: .default,
            text: .init(fontSize: 19, lineHeightMultiple: 1.9, horizontalMargin: 26, fontStyle: .rounded,
                        paragraphSpacing: 6, verticalMargin: 18, letterSpacing: 0.02)
        ),
        ReadingPreset(
            id: builtInID(4), name: "선명한 활자", theme: .light, customColors: .default,
            text: .init(fontSize: 29, lineHeightMultiple: 1.7, horizontalMargin: 18, paragraphSpacing: 13,
                        verticalMargin: 16, letterSpacing: 0.03, fontWeight: .bold)
        ),
    ]

    public var isBuiltIn: Bool { Self.builtIns.contains { $0.id == id } }

    private static func builtInID(_ number: Int) -> UUID {
        UUID(uuidString: "5E7A0000-0000-4000-8000-00000000000\(number)")!
    }

    /// Control characters dropped, trimmed, at most `maxNameLength` characters; empty becomes "내 설정".
    public static func normalizedName(_ value: String) -> String {
        normalizedName(value, limit: maxNameLength)
    }

    static func normalizedName(_ value: String, limit: Int) -> String {
        String(cleanedName(value).prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Decoding uses cleanup without the input cap so previously saved names are preserved.
    private static func cleanedName(_ value: String) -> String {
        let cleaned = String(String.UnicodeScalarView(value.unicodeScalars.filter {
            $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "내 설정" : cleaned
    }

    private enum CodingKeys: String, CodingKey { case id, name, theme, customColors, text, capturedSlot }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(UUID.self, forKey: .id),
            name: values.lenientString(forKey: .name) ?? "",
            theme: try values.enumValue(forKey: .theme, default: .light),
            customColors: (try? values.decodeIfPresent(CustomThemeColors.self, forKey: .customColors)) ?? .default,
            text: (try? values.decodeIfPresent(ViewerSettings.Text.self, forKey: .text)) ?? .init(),
            capturedSlot: values.lenientString(forKey: .capturedSlot).flatMap(ThemeSlot.init(rawValue:))
        )
    }
}

extension ViewerSettings.Text {
    /// The preset typography fields back at their defaults; line-break cleanup and TXT chapter rules stay.
    public func withDefaultTypography() -> ViewerSettings.Text {
        var settings = ViewerSettings()
        settings.text = self
        let defaults = ReadingPreset(id: UUID(), name: "", theme: .light, customColors: .default, text: .init())
        return defaults.applied(to: settings).text
    }

    public var hasDefaultTypography: Bool { withDefaultTypography() == self }
}

/// What a tap on the reading area does.
public enum ReaderTapAction: Sendable, Equatable {
    case previous, next, toggleChrome
}

extension ViewerSettings.ReaderBehavior.TapZoneLayout {
    public static let bottomStrip = 0.78
    public static let leftStrip = 0.33
    public static let rightStrip = 0.67
    /// The center menu box of `topBottom` and `allNext` (exclusive bounds).
    public static let centerBoxX = 0.33...0.67
    public static let centerBoxY = 0.30...0.70

    /// `x` and `y` are normalized to the reading area (0...1, clamped; non-finite reads as 0.5).
    /// `reversed` swaps previous and next for `leftRight` and `topBottom`.
    public func action(x: Double, y: Double, reversed: Bool) -> ReaderTapAction {
        let x = x.isFinite ? min(max(x, 0), 1) : 0.5
        let y = y.isFinite ? min(max(y, 0), 1) : 0.5
        switch self {
        case .leftRight:
            // The bottom strip always turns forward; `reversed` swaps only the left and right strips.
            if y >= Self.bottomStrip { return .next }
            if x >= Self.rightStrip { return reversed ? .previous : .next }
            if x <= Self.leftStrip { return reversed ? .next : .previous }
            return .toggleChrome
        case .topBottom:
            if Self.inCenterBox(x: x, y: y) { return .toggleChrome }
            let forward = y >= 0.5
            return forward != reversed ? .next : .previous
        case .allNext:
            return Self.inCenterBox(x: x, y: y) ? .toggleChrome : .next
        }
    }

    private static func inCenterBox(x: Double, y: Double) -> Bool {
        x > centerBoxX.lowerBound && x < centerBoxX.upperBound && y > centerBoxY.lowerBound && y < centerBoxY.upperBound
    }
}

/// Decodes to nil instead of failing, so one bad array element is dropped on its own.
private struct LenientElement<Wrapped: Decodable>: Decodable {
    let value: Wrapped?

    init(from decoder: Decoder) throws {
        value = try? Wrapped(from: decoder)
    }
}

/// How the EPUB viewer shows a chapter: the book's own markup with its images, or extracted text only.
public enum EPUBRenderMode: String, Codable, CaseIterable, Sendable, Hashable {
    case richWithImages, textOnly
}

/// A position in a chapter-based document (EPUB spine item or a single HTML document).
/// Stored packed in the existing `byteOffset` fields, so the SwiftData schema stays V1.
public struct EPUBLocation: Sendable, Hashable {
    /// Positions within a chapter are kept in millionths.
    public static let progressScale: UInt64 = 1_000_000
    public static let maxChapterIndex = 999_999

    public let chapterIndex: Int
    /// Scroll position within the chapter, 0...1.
    public let chapterProgress: Double

    public init(chapterIndex: Int, chapterProgress: Double) {
        self.chapterIndex = min(max(chapterIndex, 0), Self.maxChapterIndex)
        let units = Self.units(for: chapterProgress)
        self.chapterProgress = Double(units) / Double(Self.progressScale)
    }

    public init(packed: UInt64) {
        let chapter = min(packed / Self.progressScale, UInt64(Self.maxChapterIndex))
        self.init(
            chapterIndex: Int(chapter),
            chapterProgress: Double(packed % Self.progressScale) / Double(Self.progressScale)
        )
    }

    public var packed: UInt64 {
        UInt64(chapterIndex) * Self.progressScale + Self.units(for: chapterProgress)
    }

    /// The location clamped to an opened document's chapter count.
    public func clamped(chapterCount: Int) -> EPUBLocation {
        guard chapterCount > 0 else { return EPUBLocation(chapterIndex: 0, chapterProgress: 0) }
        guard chapterIndex < chapterCount else { return EPUBLocation(chapterIndex: chapterCount - 1, chapterProgress: 1) }
        return self
    }

    /// Whole-book fraction for library progress labels.
    public func bookFraction(chapterCount: Int) -> Double {
        guard chapterCount > 0 else { return 0 }
        let location = clamped(chapterCount: chapterCount)
        return min(max((Double(location.chapterIndex) + location.chapterProgress) / Double(chapterCount), 0), 1)
    }

    private static func units(for progress: Double) -> UInt64 {
        guard progress.isFinite else { return 0 }
        // Rounding keeps `init(packed:)` → `packed` exact; the top unit stays inside the chapter.
        return min(UInt64((min(max(progress, 0), 1) * Double(progressScale)).rounded()), progressScale - 1)
    }
}

public enum ComicReadingDirection: String, Codable, CaseIterable, Sendable, Hashable {
    case leftToRight, rightToLeft, vertical
}

/// When comic pages are shown two at a time.
public enum ComicSpreadMode: String, Codable, CaseIterable, Sendable, Hashable {
    /// Always one page.
    case single
    /// Two pages when the view is wider than tall (landscape iPhone, iPad).
    case automatic
    /// Always two pages.
    case twoPage

    public var koreanName: String {
        switch self {
        case .single: return "한 쪽"
        case .automatic: return "가로 화면에서 두 쪽"
        case .twoPage: return "항상 두 쪽"
        }
    }

    /// Whether spreads apply for a view of the given size; vertical (webtoon) reading never spreads.
    public func showsSpreads(viewWidth: Double, viewHeight: Double, direction: ComicReadingDirection) -> Bool {
        guard direction != .vertical else { return false }
        switch self {
        case .single: return false
        case .twoPage: return true
        case .automatic: return viewWidth.isFinite && viewHeight.isFinite && viewHeight > 0 && viewWidth > viewHeight
        }
    }
}

/// How blank comic page margins are trimmed.
public enum ComicMarginCropMode: String, Codable, CaseIterable, Sendable, Hashable {
    case off, automatic, aggressive

    public var koreanName: String {
        switch self {
        case .off: return "끄기"
        case .automatic: return "자동"
        case .aggressive: return "강하게"
        }
    }
}

public enum ComicFitMode: String, Codable, CaseIterable, Sendable, Hashable {
    case fitWidth, fitScreen, original

    init?(legacyPageFit raw: String) {
        switch raw {
        case "fitPage": self = .fitScreen
        case "fitWidth": self = .fitWidth
        default: return nil
        }
    }
}

extension ReadingProgress {
    /// `byteOffset` keeps the clamped page index even if its screen also shows the final page.
    public init(
        bookID: UUID, pageIndex: Int, pageCount: Int, showsFinalPage: Bool = false, updatedAt: Date = Date()
    ) {
        let count = max(pageCount, 0)
        let index = count == 0 ? 0 : min(max(pageIndex, 0), count - 1)
        self.init(
            bookID: bookID, byteOffset: UInt64(index),
            fraction: count == 0 ? 0 : (showsFinalPage ? 1 : Double(index + 1) / Double(count)),
            updatedAt: updatedAt
        )
    }

    public var pageIndex: Int { Int(clamping: byteOffset) }

    public static let chapterEndProgress = 0.995

    public func isFinished(format: BookFormat, fileSize: UInt64) -> Bool {
        switch format {
        case .comicArchive, .pdf:
            return fraction == 1
        case .plainText:
            return fileSize > 0 && byteOffset == fileSize
        case .epub, .html, .markdown, .fb2, .docx, .mobi:
            let location = epubLocation
            let fractionIfLast = location.bookFraction(chapterCount: location.chapterIndex + 1)
            return location.chapterProgress >= Self.chapterEndProgress && abs(fraction - fractionIfLast) < 1e-9
        }
    }

    /// Text positions are byte offsets; page positions keep their index and fraction because
    /// the page count is only known once the document is open (a page needs at least one byte).
    public func validated(format: BookFormat, fileSize: UInt64) -> ReadingProgress {
        if format.usesChapterLocation {
            // A packed chapter location is unrelated to the file size; only its fields are normalized.
            return ReadingProgress(
                bookID: bookID, byteOffset: EPUBLocation(packed: byteOffset).packed,
                fraction: fraction, updatedAt: updatedAt
            )
        }
        guard format.isPageBased else { return validated(fileSize: fileSize) }
        return ReadingProgress(
            bookID: bookID, byteOffset: min(byteOffset, fileSize), fraction: fraction, updatedAt: updatedAt
        )
    }

    /// `byteOffset` carries the packed location; `fraction` is the whole-book position.
    public init(bookID: UUID, location: EPUBLocation, chapterCount: Int, updatedAt: Date = Date()) {
        let clamped = location.clamped(chapterCount: chapterCount)
        self.init(
            bookID: bookID, byteOffset: clamped.packed,
            fraction: clamped.bookFraction(chapterCount: chapterCount), updatedAt: updatedAt
        )
    }

    public var epubLocation: EPUBLocation { EPUBLocation(packed: byteOffset) }
}

extension Bookmark {
    public init(
        id: UUID = UUID(), bookID: UUID, location: EPUBLocation, previewText: String, createdAt: Date = Date()
    ) {
        self.init(id: id, bookID: bookID, byteOffset: location.packed, previewText: previewText, createdAt: createdAt)
    }

    public var epubLocation: EPUBLocation { EPUBLocation(packed: byteOffset) }
}

extension Bookmark {
    public init(id: UUID = UUID(), bookID: UUID, pageIndex: Int, previewText: String, createdAt: Date = Date()) {
        self.init(
            id: id, bookID: bookID, byteOffset: UInt64(max(pageIndex, 0)),
            previewText: previewText, createdAt: createdAt
        )
    }

    public var pageIndex: Int { Int(clamping: byteOffset) }
}

private extension KeyedDecodingContainer {
    func enumValue<E: RawRepresentable>(forKey key: Key, default fallback: E) throws -> E where E.RawValue == String {
        guard let raw = lenientString(forKey: key) else { return fallback }
        return E(rawValue: raw) ?? fallback
    }

    /// A value of the wrong JSON type is treated like an unrecognized one, not as a decode failure.
    func lenientString(forKey key: Key) -> String? {
        (try? decodeIfPresent(String.self, forKey: key)) ?? nil
    }

    func lenientDouble(forKey key: Key) -> Double? {
        (try? decodeIfPresent(Double.self, forKey: key)) ?? nil
    }

    func lenientBool(forKey key: Key) -> Bool? {
        (try? decodeIfPresent(Bool.self, forKey: key)) ?? nil
    }
}
