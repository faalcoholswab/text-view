import Foundation
import SwiftData

@MainActor
enum FirstLaunchOnboarding {
    private static let resolvedKey = "onboarding.firstLaunchResolved"

    static var isResolved: Bool { UserDefaults.standard.bool(forKey: resolvedKey) }

    static func markResolved() {
        UserDefaults.standard.set(true, forKey: resolvedKey)
    }
}

extension LibraryStoreActor {
    func isEmptyForFirstLaunch() throws -> Bool {
        try modelContext.fetchCount(FetchDescriptor<BookRecord>()) == 0
    }
}
