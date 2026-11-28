import Foundation

/// Who may configure the shared audio session: read-aloud or the volume-key page turner.
/// Read-aloud holds it from activation until its deactivation has finished, including its one
/// delayed retry; only then may the volume keys take their quiet session. So the volume keys
/// never reclaim a session read-aloud is still releasing, and read-aloud restores its own
/// spoken-audio configuration whenever it activates again.
///
/// Holds are owner-scoped: each activation gets a `Hold`, only the current one can release, and
/// it releases once. A read-aloud controller whose hold was superseded must not touch the
/// session at all, because it now belongs to someone else.
@MainActor
final class ReaderAudioSessionCoordinator {
    static let shared = ReaderAudioSessionCoordinator()

    struct Hold: Equatable {
        fileprivate let id: Int
    }

    /// Told when read-aloud has let go (paused or stopped), so the volume keys can take over.
    var onSpeechReleased: (@MainActor () -> Void)?
    private var holder: Int?
    private var nextHold = 0

    private init() {}

    /// Read-aloud is playing, preparing, or still letting go of the session.
    var speechHoldsSession: Bool { holder != nil }

    /// Read-aloud activated the session. Keeps `current` when it is still the holder, so a
    /// controller re-activating keeps one hold; otherwise starts a new one.
    func claim(keeping current: Hold?) -> Hold {
        if let current, holder == current.id { return current }
        nextHold += 1
        holder = nextHold
        return Hold(id: nextHold)
    }

    func holds(_ hold: Hold) -> Bool { holder == hold.id }

    /// Called once the holder's release attempts are over, also a failed one, so the volume
    /// keys are never left waiting; their category mixes, so taking over never stops other
    /// audio. A superseded hold releases nothing.
    func release(_ hold: Hold) {
        guard holder == hold.id else { return }
        holder = nil
        onSpeechReleased?()
    }

    /// Read-aloud stayed paused after an interruption ended or a resume failed: the volume keys'
    /// earlier take-over may have failed meanwhile, so they try again.
    func speechStillPaused() {
        guard holder == nil else { return }
        onSpeechReleased?()
    }
}
