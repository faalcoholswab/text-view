import Foundation
import ReaderCore

public struct RemoteProgressState: Sendable {
    public let pageCount: Int?
    public let position: Position?
    public let supportsPageUpdates: Bool

    public struct Position: Sendable, Equatable {
        public let pageIndex: Int?
        public let completed: Bool
        public let updatedAt: Date?
        public let serverVersion: String?

        public init(pageIndex: Int?, completed: Bool, updatedAt: Date?, serverVersion: String? = nil) {
            self.pageIndex = pageIndex
            self.completed = completed
            self.updatedAt = updatedAt
            self.serverVersion = serverVersion
        }
    }

    public init(pageCount: Int?, position: Position?, supportsPageUpdates: Bool = true) {
        self.pageCount = pageCount.flatMap { $0 > 0 && $0 <= Int(Int32.max) ? $0 : nil }
        self.position = position
        self.supportsPageUpdates = supportsPageUpdates
    }
}

public struct RemoteProgressEcho: Codable, Equatable, Sendable {
    public let pageIndex: Int?
    public let completed: Bool
    // Optional so legacy position-only entries decode, but they never match a server echo.
    public let serverVersion: String?

    private init(_ position: RemoteProgressState.Position) {
        pageIndex = position.pageIndex
        completed = position.completed
        serverVersion = position.serverVersion
    }

    // Kavita and Komga write responses omit a version, so acknowledgement needs a read-back.
    public static func acknowledge(_ sent: RemoteProgressState.Position, before: RemoteProgressState,
                                   after: RemoteProgressState) -> Self? {
        guard let confirmed = after.position, let version = confirmed.serverVersion,
              let date = confirmed.updatedAt, version != before.position?.serverVersion,
              before.position?.updatedAt.map({ date >= $0 }) ?? true,
              confirmed.completed == sent.completed else { return nil }
        if sent.completed {
            guard before.position?.completed != true else { return nil }
            if let count = after.pageCount, confirmed.pageIndex != count - 1 { return nil }
        } else {
            guard sent.pageIndex != nil, confirmed.pageIndex == sent.pageIndex,
                  before.position?.completed != false || before.position?.pageIndex != sent.pageIndex else { return nil }
        }
        return Self(confirmed)
    }

    public static func acknowledge(komga payload: KomgaClient.ReadProgress, before: RemoteProgressState,
                                   after: RemoteProgressState) -> Self? {
        let index = payload.page.flatMap { $0 > 0 ? $0 - 1 : nil }
        let isLastPage = after.pageCount.map { count in index == count - 1 } ?? false
        let expected = RemoteProgressState.Position(pageIndex: index, completed: payload.completed == true || isLastPage,
                                                    updatedAt: nil)
        return acknowledge(expected, before: before, after: after)
    }

    func matches(_ position: RemoteProgressState.Position) -> Bool {
        guard let serverVersion, serverVersion == position.serverVersion else { return false }
        return completed == position.completed && pageIndex == position.pageIndex
    }
}

public enum RemoteProgressMapping {
    public static func seed(_ state: RemoteProgressState, book: Book, local: ReadingProgress?,
                            chapterCount: Int? = nil, observedAt: Date,
                            lastPushed: RemoteProgressEcho? = nil) -> ReadingProgress? {
        guard !book.isSecretVault, let remote = state.position else { return nil }
        guard state.supportsPageUpdates || remote.completed else { return nil }
        if let lastPushed, lastPushed.matches(remote) { return nil }
        let date = remote.updatedAt.map { min($0, observedAt) }
        if let local {
            guard let date, date > local.updatedAt else { return nil }
        }
        let candidate: ReadingProgress
        let updatedAt = date ?? observedAt
        if book.format.isPageBased {
            guard let count = state.pageCount, let index = resolvedIndex(remote, count: count) else { return nil }
            candidate = .init(bookID: book.id, pageIndex: index, pageCount: count, updatedAt: updatedAt)
        } else {
            let fraction: Double
            if remote.completed {
                fraction = 1
            } else {
                guard let count = state.pageCount, let index = resolvedIndex(remote, count: count) else { return nil }
                fraction = Double(index) / Double(count)
            }
            if book.format.usesChapterLocation {
                guard let chapterCount, (1...EPUBLocation.maxChapterIndex + 1).contains(chapterCount) else { return nil }
                let scaled = fraction * Double(chapterCount)
                let chapter = min(Int(scaled.rounded(.down)), chapterCount - 1)
                let location = EPUBLocation(chapterIndex: chapter, chapterProgress: scaled - Double(chapter))
                candidate = .init(bookID: book.id, location: location, chapterCount: chapterCount, updatedAt: updatedAt)
            } else {
                guard book.fileSizeBytes > 0 else { return nil }
                let offset = UInt64(exactly: (Double(book.fileSizeBytes) * fraction).rounded(.down)) ?? book.fileSizeBytes
                candidate = .init(bookID: book.id, byteOffset: offset, fraction: fraction, updatedAt: updatedAt)
            }
        }
        if let local {
            guard candidate.byteOffset > local.byteOffset else { return nil }
        } else if !book.format.isPageBased && candidate.byteOffset == 0 {
            return nil
        }
        return candidate
    }

    // Kavita and Komga lack conditional writes; allow regression only for an explicit user reset.
    public static func push(_ local: ReadingProgress, book: Book, against state: RemoteProgressState,
                            lastPushed: RemoteProgressEcho? = nil,
                            allowsRegression: Bool = false) -> RemoteProgressState.Position? {
        guard !book.isSecretVault, book.id == local.bookID else { return nil }
        let finished = local.isFinished(format: book.format, fileSize: book.fileSizeBytes)
        guard state.supportsPageUpdates || finished else { return nil }
        let count = state.pageCount
        let index: Int?
        if book.format.isPageBased {
            index = count.map { min(local.pageIndex, $0 - 1) } ?? local.pageIndex
        } else if let count {
            index = min(Int((local.fraction * Double(count)).rounded(.down)), count - 1)
        } else {
            index = nil
        }
        guard finished || index.map({ $0 < Int(Int32.max) }) == true else { return nil }
        if let remote = state.position {
            let remoteIndex = remote.pageIndex.map { raw in count.map { min(raw, $0 - 1) } ?? raw }
            if remote.completed == finished && (finished || remoteIndex == index) { return nil }
            if lastPushed?.matches(remote) != true {
                if let date = remote.updatedAt, date >= local.updatedAt { return nil }
                if !allowsRegression, !finished,
                   remote.completed || (remoteIndex ?? -1) >= (index ?? -1) { return nil }
            }
        }
        return .init(pageIndex: index, completed: finished, updatedAt: local.updatedAt)
    }

    public static func isUnchanged(since decided: RemoteProgressState, now current: RemoteProgressState) -> Bool {
        decided.position == current.position && decided.pageCount == current.pageCount
            && decided.supportsPageUpdates == current.supportsPageUpdates
    }

    public static func komgaPayload(_ position: RemoteProgressState.Position) -> KomgaClient.ReadProgress? {
        if position.completed { return .init(completed: true) }
        guard let index = position.pageIndex, (0..<Int(Int32.max)).contains(index) else { return nil }
        return .init(page: index + 1)
    }

    public static func kavitaPage(_ position: RemoteProgressState.Position, pageCount: Int?) -> Int? {
        // Kavita saves a zero-based index until completion, then the page count (develop@7fcf108, ReaderService.cs:223–273).
        if position.completed { return pageCount.flatMap { $0 > 0 && $0 <= Int(Int32.max) ? $0 : nil } }
        return position.pageIndex.flatMap { (0..<Int(Int32.max)).contains($0) ? $0 : nil }
    }

    private static func resolvedIndex(_ remote: RemoteProgressState.Position, count: Int) -> Int? {
        if remote.completed { return count - 1 }
        return remote.pageIndex.flatMap { $0 >= 0 ? min($0, count - 1) : nil }
    }

}

enum RemoteProgressDate {
    static func parse(_ raw: String?) -> Date? {
        guard let raw, raw.utf8.count <= 40, raw.utf8.allSatisfy({ (0x20...0x7E).contains($0) }),
              let seconds = raw.index(raw.startIndex, offsetBy: 19, limitedBy: raw.endIndex),
              raw.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-](?:[01][0-9]|2[0-3]):?[0-5][0-9])?\z"#,
                        options: .regularExpression) != nil else { return nil }
        let isDigit = { (character: Character) in ("0"..."9").contains(character) }
        var rest = raw[seconds...]
        var fraction = 0.0
        if rest.first == "." {
            let digits = rest.dropFirst().prefix(while: isDigit)
            guard !digits.isEmpty, let value = Double("0." + digits.prefix(9)) else { return nil }
            fraction = value
            rest = rest[digits.endIndex...]
        }
        let zone = rest.isEmpty ? "Z" : String(rest)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let whole = String(raw[..<seconds])
        let utc = whole + "Z"
        guard let date = formatter.date(from: utc), formatter.string(from: date) == utc else { return nil }
        if zone == "Z" { return date.addingTimeInterval(fraction) }
        return formatter.date(from: whole + zone)?.addingTimeInterval(fraction)
    }
}
