import Foundation
import ReaderCore
import XCTest

final class ReaderNavigationPropertyTests: XCTestCase {
    func testJumpReturnMatchesBrowsingAndSwapLawsForEveryShortTrace() throws {
        enum Event: CustomStringConvertible {
            case jump(Int, Int), take(Int), turn, clear
            var description: String {
                switch self {
                case let .jump(place, time): return "jump(\(place),\(time))"
                case let .take(place): return "take(\(place))"
                case .turn: return "turn"
                case .clear: return "clear"
                }
            }
        }
        enum Model {
            case empty, browsing(Int, Int, Int), swapped(Int, Bool, Int)
            var view: (Int?, ReaderJumpDirection) {
                switch self {
                case .empty: return (nil, .back)
                case let .browsing(place, _, _): return (place, .back)
                case let .swapped(place, forward, _): return (place, forward ? .forward : .back)
                }
            }
        }
        let places = [0, 1]
        let events: [Event] = [.clear, .turn] + places.map(Event.take) + places.flatMap { place in
            [0, 1, 119, 120, 121, 239].map { .jump(place, $0) }
        }
        func check(_ actual: ReaderJumpReturn<Int>, _ model: Model, trace: [Event], depth: Int) throws {
            guard depth > 0 else { return }
            for event in events {
                var next = actual
                var expected = model
                let path = trace + [event]
                switch event {
                case let .jump(place, time):
                    if case let .browsing(first, previous, _) = model, (previous..<(previous + 120)).contains(time) {
                        expected = .browsing(first, time, 0)
                    } else {
                        expected = .browsing(place, time, 0)
                    }
                    next.willJump(from: place, at: Double(time))
                case let .take(place):
                    let (target, direction) = model.view
                    let destination = target == place ? nil : target
                    try requireReaderProperty(next.take(current: place) == destination, "\(path) destination")
                    expected = destination == nil ? .empty : .swapped(place, direction == .back, 0)
                case .turn:
                    next.didTurnPage()
                    switch model {
                    case .empty:
                        expected = .empty
                    case let .browsing(first, previous, turns):
                        expected = turns + 1 >= ReaderJumpReturn<Int>.pageTurnLimit
                            ? .empty : .browsing(first, previous, turns + 1)
                    case let .swapped(target, forward, turns):
                        expected = turns + 1 >= ReaderJumpReturn<Int>.pageTurnLimit
                            ? .empty : .swapped(target, forward, turns + 1)
                    }
                case .clear:
                    next.clear()
                    expected = .empty
                }
                let (location, direction) = expected.view
                try requireReaderProperty(next.location == location && next.direction == direction
                                          && next.isAvailable == (location != nil), "\(path) return-button state")
                try check(next, expected, trace: path, depth: depth - 1)
            }
        }
        try check(.init(), .empty, trace: [], depth: 4)
    }

    func testLaunchRestoreConsumesEveryKindOfStoredValueAcrossShortTraces() throws {
        enum Event: CaseIterable {
            case openFirst, openSecond, openPrivate, close, corrupt, disable, enable, launch
        }
        let suite = "ReaderNavigationPropertyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = readerPropertyID(1), second = readerPropertyID(2)
        func check(_ trace: [Event], saved: UUID?, enabled: Bool) throws {
            let restore = ReaderLaunchRestore(defaults: defaults)
            if trace.count == 4 {
                try requireReaderProperty(restore.takeBookToRestore() == (enabled ? saved : nil), "\(trace) final launch")
                try requireReaderProperty(restore.takeBookToRestore() == nil, "\(trace) second launch")
                return
            }
            let bookKey = ReaderLaunchRestore.bookKey
            let preference = ReaderLaunchRestore.enabledKey
            let previousBook = defaults.string(forKey: bookKey)
            let previousPreference = defaults.object(forKey: preference) as? Bool
            for event in Event.allCases {
                let path = trace + [event]
                var nextBook = saved
                var nextEnabled = enabled
                defer {
                    if defaults.string(forKey: bookKey) != previousBook { defaults.set(previousBook, forKey: bookKey) }
                    if defaults.object(forKey: preference) as? Bool != previousPreference {
                        defaults.set(previousPreference, forKey: preference)
                    }
                }
                switch event {
                case .openFirst, .openSecond:
                    let id = event == .openFirst ? first : second
                    restore.readerDidOpen(id, isPrivate: false)
                    nextBook = id
                case .openPrivate:
                    restore.readerDidOpen(readerPropertyID(3), isPrivate: true)
                    nextBook = nil
                case .close:
                    restore.readerDidClose()
                    nextBook = nil
                case .corrupt:
                    defaults.set("invalid", forKey: bookKey)
                    nextBook = nil
                case .disable, .enable:
                    nextEnabled = event == .enable
                    defaults.set(nextEnabled, forKey: preference)
                case .launch:
                    try requireReaderProperty(restore.takeBookToRestore() == (enabled ? saved : nil), "\(path) launch")
                    nextBook = nil
                    try requireReaderProperty(defaults.object(forKey: bookKey) == nil, "\(path) consume")
                }
                try requireReaderProperty(restore.isEnabled == nextEnabled, "\(path) preference")
                try check(path, saved: nextBook, enabled: nextEnabled)
            }
        }
        try check([], saved: nil, enabled: true)
    }
}
