import Foundation

public enum ProTier: String, Sendable, Hashable, Codable {
    case free
    case pro
}

// Opening and reading existing library books must stay outside the Pro gates.
public enum ProFeature: String, CaseIterable, Sendable, Hashable, Codable, Identifiable {
    case extendedFormats
    case pdfOCRReflow
    case encodingConversion
    case openInPlace

    case customFonts
    case customThemes
    case verticalText
    case twoPageSpread
    case marginCrop
    case comicPanelZoom
    case smoothAutoScroll
    case rsvp

    case annotations
    case advancedTTS

    case unlimitedOrganization
    case autoSeries
    case secretVault
    case iCloudSync

    case unlimitedRemoteServers
    case remoteZipStreaming
    case wifiDownload

    case hardwareInputs
    case bonjourRemote
    case ecosystem
    case onDeviceAI

    public var id: String { rawValue }
    public var tier: ProTier { .pro }

    // Only an open reader can retain these features after Pro access ends.
    public static let readerSessionFeatures: Set<ProFeature> = [
        .customFonts, .customThemes, .verticalText, .twoPageSpread, .marginCrop, .comicPanelZoom,
        .smoothAutoScroll, .rsvp, .advancedTTS, .hardwareInputs, .bonjourRemote,
    ]
}

// This list is the paywall's free, ad-free promise.
public enum FreeCapability: String, CaseIterable, Sendable, Hashable, Codable {
    case noAds
    case coreFormats
    case cjkEncodings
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
    case singleRemoteServer
    case accessibility
    case keyboardShortcuts

    public var tier: ProTier { .free }

    public static let cjkEncodingCount = 11
}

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

    public static let standard = FreeAllowance(folders: 3, collections: 3, tags: 5, remoteServers: 1)
}
