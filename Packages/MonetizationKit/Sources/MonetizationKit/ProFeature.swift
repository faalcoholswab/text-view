import Foundation

public enum ProTier: String, Sendable, Hashable, Codable {
    case free
    case pro
}

/// Everything Pro adds, per the product plan's Free / Pro table (section 1.3). Anything not listed
/// here is free, and nothing here ever blocks opening or reading a book already in the library.
public enum ProFeature: String, CaseIterable, Sendable, Hashable, Codable, Identifiable {
    // Formats and import
    /// CBR (RAR), CB7 (7z), Markdown, MOBI / AZW3 / PDB, FB2 and DOCX imports.
    case extendedFormats
    case pdfOCRReflow
    /// Manual batch UTF-8 conversion with `.bak` backups.
    case encodingConversion
    /// Importing a book as a link to its original file instead of a copy.
    case openInPlace

    // Viewers
    case customFonts
    case customThemes
    case verticalText
    case twoPageSpread
    case marginCrop
    case comicPanelZoom
    case smoothAutoScroll
    case rsvp

    // Reading tools
    /// Highlights and notes, and their Markdown / Readwise / Obsidian exports.
    case annotations
    /// Per-book voice, pitch, sleep timer and the other advanced read-aloud controls.
    case advancedTTS

    // Library, security, sync
    /// Folders, collections and tags beyond `FreeAllowance`.
    case unlimitedOrganization
    case autoSeries
    case secretVault
    case iCloudSync

    // Remote and transfer
    /// SMB, Komga, Kavita and cloud drives, and more than `FreeAllowance.remoteServers` servers.
    case unlimitedRemoteServers
    case remoteZipStreaming
    /// Wi-Fi download, QR connection and bulk backup.
    case wifiDownload

    // Ecosystem, input, AI
    /// Volume keys, game controllers and Back Tap.
    case hardwareInputs
    case bonjourRemote
    /// Widgets, Apple Watch, Shortcuts and the share extension.
    case ecosystem
    /// On-device translation and comic AI sharpening.
    case onDeviceAI

    public var id: String { rawValue }
    public var tier: ProTier { .pro }

    /// How the open reader behaves (layout, rendering, scrolling, read-aloud, inputs). When Pro is
    /// lost mid-reading, only these stay as they are until the reader closes; every new action
    /// (imports, servers, organizing, annotations, exports, enabling settings, sync, AI requests)
    /// follows the resolved entitlement immediately.
    public static let readerSessionFeatures: Set<ProFeature> = [
        .customFonts, .customThemes, .verticalText, .twoPageSpread, .marginCrop, .comicPanelZoom,
        .smoothAutoScroll, .rsvp, .advancedTTS, .hardwareInputs, .bonjourRemote,
    ]
}

/// What stays free forever (and ad-free). Listed so the paywall can promise it and tests can pin
/// that none of it is ever gated.
public enum FreeCapability: String, CaseIterable, Sendable, Hashable, Codable {
    case noAds
    /// TXT, EPUB 2/3, PDF, HTML, CBZ/ZIP without limits.
    case coreFormats
    /// The 11 CJK encodings with automatic detection, lossless chunking, dedup and integrity checks.
    case cjkEncodings
    /// The four built-in themes (light, sepia, dark, AMOLED).
    case basicThemes
    case systemFonts
    case tocSearchBookmarks
    case basicAutoPageTurn
    case singlePageAndWebtoon
    case basicTTS
    case systemDictionary
    case basicLibrary
    case appLock
    case localJSONBackup
    case wifiUpload
    /// One WebDAV or OPDS server.
    case singleRemoteServer
    case accessibility
    case keyboardShortcuts

    public var tier: ProTier { .free }

    public static let cjkEncodingCount = 11
}

/// The free quantities; past them, creation (never access) needs Pro.
public struct FreeAllowance: Sendable, Hashable, Codable {
    public var folders: Int
    public var collections: Int
    public var tags: Int
    public var remoteServers: Int

    public init(folders: Int, collections: Int, tags: Int, remoteServers: Int) {
        self.folders = folders
        self.collections = collections
        self.tags = tags
        self.remoteServers = remoteServers
    }

    /// Enough to try organizing a library (e.g. 읽는 중 / 소장 / 만화 folders), not to run a large one.
    public static let standard = FreeAllowance(folders: 3, collections: 3, tags: 5, remoteServers: 1)
}
