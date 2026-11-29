import Foundation

public struct TextChapterCacheKey: Sendable {
    // Bump when chapter detection changes in a way that affects cached results.
    private static let detectorVersion = "1"

    let documentID: String
    let digest: String

    public init(
        documentID: String, contentIdentity: String, encoding: TextEncodingKind,
        keywords: String, osVersionSalt: String
    ) {
        self.documentID = documentID
        let fields = [Self.detectorVersion, documentID, contentIdentity, encoding.rawValue, keywords, osVersionSalt]
        digest = TextSHA256.hexDigest(of: fields.map { "\($0.utf8.count):\($0)" }.joined().utf8)
    }

    struct Entry: Codable {
        let digest: String
        let detection: TextChapterDetection
    }
}
