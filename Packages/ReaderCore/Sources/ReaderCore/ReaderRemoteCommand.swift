import Foundation

public enum ReaderRemoteCommand: String, Codable, CaseIterable, Sendable {
    case previousPage, nextPage, toggleAutoScroll, toggleTTS, addBookmark, toggleDimScreen
}

public enum ReaderCommandSource: String, Codable, CaseIterable, Sendable {
    case keyboard, volumeKeys, gamepad, backTap, bonjourRemote, watch, shortcut
}

public enum ReaderCommandOutcome: String, Codable, Sendable {
    case performed
    case noActiveReader
    case unavailable
}

public struct ReaderRemoteStatus: Codable, Equatable, Sendable {
    public static let idle = ReaderRemoteStatus(hasActiveReader: false)
    public static let maxTitleLength = 256

    public let hasActiveReader: Bool
    public let isRedacted: Bool
    public let title: String?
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

    // Decoding goes through `init` too, so a peer cannot smuggle vault data past the redaction.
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
