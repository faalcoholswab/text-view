import Foundation
import SwiftData

// On iOS 17, a reused SwiftData context may miss another actor's save.
actor LibraryCatalogReader {
    private let container: ModelContainer

    init(container: ModelContainer) {
        self.container = container
    }

    func catalogSnapshot() throws -> CatalogSnapshot {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return try LibraryStoreActor.catalogSnapshot(in: context)
    }
}
