import Foundation

public struct NowPlayingMetadata: Equatable, Sendable {
    public let title: String
    public let albumTitle: String?

    public static func make(bookTitle: String, sectionTitle: String, privateTitle: String, isPrivate: Bool) -> Self {
        if isPrivate { return Self(title: privateTitle, albumTitle: nil) }
        return Self(title: sectionTitle.isEmpty ? bookTitle : sectionTitle, albumTitle: bookTitle)
    }
}

public enum ReaderCommandPolicy {
    public static func allows(isExternalRemote: Bool, isRedacted: Bool) -> Bool {
        !isExternalRemote || !isRedacted
    }
}
