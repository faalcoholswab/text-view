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
    /// Unlike the public catalog, this checks for any record without loading or exposing vault data.
    func isEmptyForFirstLaunch() throws -> Bool {
        try modelContext.fetchCount(FetchDescriptor<BookRecord>()) == 0
    }
}
