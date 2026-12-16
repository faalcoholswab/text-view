import Observation

@MainActor
@Observable
public final class RemoteListingPages {
    public private(set) var listing: RemoteListing
    @ObservationIgnored private var visited = Set<RemoteItem.ID>()
    @ObservationIgnored private var seen = Set<RemoteItem.ID>()

    public init(_ first: RemoteListing) {
        listing = first
        if let id = first.pageID { visited.insert(id) }
        if first.nextPage != nil { seen = Set(first.items.lazy.map(\.id)) }
    }

    public func append(_ page: RemoteListing, requested cursor: RemoteItem.ID) {
        guard cursor == listing.nextPage, visited.insert(cursor).inserted else { return }
        if let id = page.pageID { visited.insert(id) }
        let additions = page.items.filter { seen.insert($0.id).inserted }
        listing.items.append(contentsOf: additions)
        listing.nextPage = page.nextPage.flatMap { visited.contains($0) ? nil : $0 }
        if page.isTruncated { listing.isTruncated = true }
    }
}
