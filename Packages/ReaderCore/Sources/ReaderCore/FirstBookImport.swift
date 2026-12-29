import Foundation

/// Tracks only a picker launched by the first-book guide. The library uses the
/// same picker, and a late dismissal from another request must not reopen the guide.
public enum FirstBookImport: Equatable, Sendable {
    case idle
    case dismissingGuide(BookStorageMode)
    case ready(BookStorageMode)
    case picking(UUID)
    case importing(UUID)
    case resumeGuide
    case offerTips

    public mutating func guideDismissed() {
        if case let .dismissingGuide(mode) = self { self = .ready(mode) }
    }

    public mutating func pickerPresented(_ id: UUID?) {
        switch self {
        case .ready, .resumeGuide:
            self = id.map(Self.picking) ?? .resumeGuide
        default: break
        }
    }

    public mutating func cancelled(_ id: UUID) {
        if self == .picking(id) { self = .resumeGuide }
    }

    public mutating func received(_ id: UUID) {
        if self == .picking(id) { self = .importing(id) }
    }

    public mutating func finished(_ id: UUID, added: Bool) {
        if self == .importing(id) { self = added ? .offerTips : .resumeGuide }
    }
}
