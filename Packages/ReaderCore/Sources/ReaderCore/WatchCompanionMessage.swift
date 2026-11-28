import Foundation

public enum WatchCommand: String, Codable, CaseIterable, Sendable {
    case previousPage, nextPage, playTTS, pauseTTS, addBookmark, requestProgress

    public var readerCommand: ReaderRemoteCommand? {
        switch self {
        case .previousPage: return .previousPage
        case .nextPage: return .nextPage
        case .playTTS, .pauseTTS: return .toggleTTS
        case .addBookmark: return .addBookmark
        case .requestProgress: return nil
        }
    }

    public func needsReaderAction(playbackRequested: Bool) -> Bool {
        switch self {
        case .playTTS: return !playbackRequested
        case .pauseTTS: return playbackRequested
        case .requestProgress: return false
        default: return true
        }
    }
}

public struct WatchProgressSnapshot: Equatable, Sendable {
    private let status: ReaderRemoteStatus
    public var hasActiveReader: Bool { status.hasActiveReader }
    public var title: String? { status.title }
    public var progress: Double? { status.progress }
    /// True while playback is requested, including when speech is still preparing.
    public var isSpeaking: Bool { status.isSpeaking }

    public init(status: ReaderRemoteStatus) {
        self.status = status.isRedacted ? .idle : ReaderRemoteStatus(
            hasActiveReader: status.hasActiveReader,
            title: status.title.map { String($0.unicodeScalars.prefix(512)) },
            progress: status.progress, isSpeaking: status.isSpeaking
        )
    }
}

extension WatchProgressSnapshot: Codable {
    public init(from decoder: Decoder) throws {
        self.init(status: try ReaderRemoteStatus(from: decoder))
    }

    public func encode(to encoder: Encoder) throws {
        try status.encode(to: encoder)
    }
}

public enum WatchCompanionMessage: Equatable, Sendable {
    case command(WatchCommand)
    case progress(WatchProgressSnapshot, outcome: ReaderCommandOutcome? = nil)

    private static let payloadKey = "textview.watch"
    private static let maximumBytes = 8 * 1024

    private struct Packet: Codable {
        let version: Int
        var command: WatchCommand?
        var progress: WatchProgressSnapshot?
        var outcome: ReaderCommandOutcome?
    }

    public func encode() throws -> Data {
        let packet: Packet
        switch self {
        case let .command(command): packet = Packet(version: 1, command: command)
        case let .progress(snapshot, outcome): packet = Packet(version: 1, progress: snapshot, outcome: outcome)
        }
        return try JSONEncoder().encode(packet)
    }

    public func dictionary() throws -> [String: Any] {
        [Self.payloadKey: try encode()]
    }

    public init(dictionary: [String: Any]) throws {
        guard let data = dictionary[Self.payloadKey] as? Data else { throw FormatError.invalidMessage }
        try self.init(data: data)
    }

    public init(data: Data) throws {
        guard data.count <= Self.maximumBytes else { throw FormatError.invalidMessage }
        let packet = try JSONDecoder().decode(Packet.self, from: data)
        guard packet.version == 1 else { throw FormatError.invalidMessage }
        switch (packet.command, packet.progress) {
        case let (.some(command), .none) where packet.outcome == nil: self = .command(command)
        case let (.none, .some(progress)): self = .progress(progress, outcome: packet.outcome)
        default: throw FormatError.invalidMessage
        }
    }

    public enum FormatError: Error { case invalidMessage }
}
