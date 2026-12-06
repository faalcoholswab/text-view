enum ReaderSpeechIntent: Equatable {
    case start
    case pause
    case resume

    init(isActive: Bool, isPaused: Bool) {
        self = !isActive ? .start : isPaused ? .resume : .pause
    }

    func canPerform(isActive: Bool, isPaused: Bool) -> Bool {
        switch self {
        case .start: return !isActive
        case .pause: return isActive && !isPaused
        case .resume: return isActive && isPaused
        }
    }
}
