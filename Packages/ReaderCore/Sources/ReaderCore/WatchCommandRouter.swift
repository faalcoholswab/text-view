import Foundation

public enum WatchCommandRouter {
    public enum Route: Equatable, Sendable {
        case snapshotOnly
        case perform(ReaderRemoteCommand)
        case respond(ReaderCommandOutcome)
    }

    public static func route(_ command: WatchCommand, status: ReaderRemoteStatus, playbackRequested: Bool?) -> Route {
        guard let readerCommand = command.readerCommand else { return .snapshotOnly }
        guard status.hasActiveReader,
              ReaderCommandPolicy.allows(isExternalRemote: true, isRedacted: status.isRedacted) else {
            return .respond(.noActiveReader)
        }
        if readerCommand == .toggleTTS {
            guard let playbackRequested else { return .respond(.unavailable) }
            guard command.needsReaderAction(playbackRequested: playbackRequested) else { return .respond(.performed) }
        }
        return .perform(readerCommand)
    }
}
