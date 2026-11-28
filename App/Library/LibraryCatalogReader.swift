import Foundation
import SwiftData

/// Full-catalog refreshes fetch and sort every row. Running them here, not on `LibraryStoreActor`,
/// keeps reading-progress saves from queueing behind them. Each read uses a fresh context: models
/// registered in an older context may not reflect a save made by the writer on iOS 17.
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
