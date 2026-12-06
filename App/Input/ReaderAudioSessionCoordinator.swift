import Foundation

// A superseded read-aloud hold must not touch the shared audio session, even during a delayed retry.
@MainActor
final class ReaderAudioSessionCoordinator {
    static let shared = ReaderAudioSessionCoordinator()

    struct Hold: Equatable {
        fileprivate let id: Int
    }

    var onSpeechReleased: (@MainActor () -> Void)?
    private var holder: Int?
    private var nextHold = 0

    private init() {}

    var speechHoldsSession: Bool { holder != nil }

    func claim(keeping current: Hold?) -> Hold {
        if let current, holder == current.id { return current }
        nextHold += 1
        holder = nextHold
        return Hold(id: nextHold)
    }

    func holds(_ hold: Hold) -> Bool { holder == hold.id }

    func release(_ hold: Hold) {
        guard holder == hold.id else { return }
        holder = nil
        onSpeechReleased?()
    }

    func speechStillPaused() {
        guard holder == nil else { return }
        onSpeechReleased?()
    }
}
