import Foundation

/// A reader action any non-touch input can request: hardware keys, gamepad, Back Tap,
/// the Bonjour remote, the Watch companion, or a Shortcut.
public enum ReaderRemoteCommand: String, Codable, CaseIterable, Sendable {
    case previousPage, nextPage, toggleAutoScroll, toggleTTS, addBookmark, toggleDimScreen
}

/// Where a reader action came from, so inputs can yield to each other (volume keys during TTS).
public enum ReaderCommandSource: String, Codable, CaseIterable, Sendable {
    case keyboard, volumeKeys, gamepad, backTap, bonjourRemote, watch, shortcut
}

/// What happened to a requested action.
public enum ReaderCommandOutcome: String, Codable, Sendable {
    case performed
    /// No reader is open (or it is closing).
    case noActiveReader
    /// The open reader cannot do this (no TTS for comics, no further page, a sheet covers the page).
    case unavailable
}

/// The reader state reported to remote controllers and companions. A secret vault book never
/// reveals its title or position: `init` drops both whenever `isSecretVault` is true.
public struct ReaderRemoteStatus: Codable, Equatable, Sendable {
    public static let idle = ReaderRemoteStatus(hasActiveReader: false)
    public static let maxTitleLength = 256

    public let hasActiveReader: Bool
    /// True when the open book is in the secret vault and `title`/`progress` were withheld.
    public let isRedacted: Bool
    public let title: String?
    /// Reading position in 0...1.
    public let progress: Double?
    public let isSpeaking: Bool
    public let isAutoScrolling: Bool
    public let isDimmed: Bool

    public init(
        hasActiveReader: Bool, isSecretVault: Bool = false, title: String? = nil, progress: Double? = nil,
        isSpeaking: Bool = false, isAutoScrolling: Bool = false, isDimmed: Bool = false
    ) {
        self.hasActiveReader = hasActiveReader
        isRedacted = hasActiveReader && isSecretVault
        self.title = hasActiveReader && !isSecretVault ? title.map { String($0.prefix(Self.maxTitleLength)) } : nil
        self.progress = hasActiveReader && !isSecretVault ? progress.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil } : nil
        self.isSpeaking = hasActiveReader && isSpeaking
        self.isAutoScrolling = hasActiveReader && isAutoScrolling
        self.isDimmed = hasActiveReader && isDimmed
    }

    private enum CodingKeys: String, CodingKey {
        case hasActiveReader, isRedacted, title, progress, isSpeaking, isAutoScrolling, isDimmed
    }

    /// Decoding goes through `init` too, so a peer cannot smuggle vault data past the redaction.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            hasActiveReader: try values.decode(Bool.self, forKey: .hasActiveReader),
            isSecretVault: try values.decodeIfPresent(Bool.self, forKey: .isRedacted) ?? false,
            title: try values.decodeIfPresent(String.self, forKey: .title),
            progress: try values.decodeIfPresent(Double.self, forKey: .progress),
            isSpeaking: try values.decodeIfPresent(Bool.self, forKey: .isSpeaking) ?? false,
            isAutoScrolling: try values.decodeIfPresent(Bool.self, forKey: .isAutoScrolling) ?? false,
            isDimmed: try values.decodeIfPresent(Bool.self, forKey: .isDimmed) ?? false
        )
    }
}
