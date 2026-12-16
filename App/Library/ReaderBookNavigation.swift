import DesignSystem
import Foundation
import Observation
import ReaderCore
import SwiftUI
import UIKit

@MainActor
@Observable
final class ReaderBookNavigationState {
    let bookID: UUID
    var showsCompletion = false

    init(bookID: UUID) { self.bookID = bookID }
}

@MainActor
private struct ReaderBookNavigationModifier: ViewModifier {
    let neighbors: BookNeighbors
    @Binding var showsCompletion: Bool
    let bookTitle: String?
    let onRestart: (@MainActor () -> Void)?
    let onReturnToLibrary: @MainActor () -> Void
    let open: @MainActor (Book) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(LibrarySession.self) private var library: LibrarySession?
    @Environment(ViewerSettingsStore.self) private var settings: ViewerSettingsStore?
    @State private var details: ReaderEndOfBookDetails?
    @State private var celebrated = false
    @State private var cover: (bookID: UUID, image: UIImage)?

    private var currentTitle: String {
        if let title = bookTitle ?? details?.title { return title }
        if let library, let bookID = settings?.activeBookID {
            let grid = neighbors.next?.isSecretVault == true && library.isVaultUnlocked ? library.vaultGrid : library.publicGrid
            if let title = grid.rows.first(where: { $0.id == bookID })?.book.title { return title }
        }
        return String(localized: "책을 다 읽었어요")
    }

    private var actions: [ReaderMenuAction] {
        var actions: [ReaderMenuAction] = []
        if let book = neighbors.previous {
            actions.append(ReaderMenuAction(
                title: String(localized: "이전 책"), systemImage: "arrow.backward", hint: book.title
            ) { open(book) })
        }
        if let book = neighbors.next {
            actions.append(ReaderMenuAction(
                title: String(localized: "다음 책"), systemImage: "arrow.forward", hint: book.title
            ) { open(book) })
        }
        return actions
    }

    func body(content: Content) -> some View {
        content
            .environment(\.readerBookActions, actions)
            .onPreferenceChange(ReaderEndOfBookDetailsKey.self) { details = $0 }
            .overlay(alignment: .bottom) {
                if showsCompletion {
                    let next = neighbors.next
                    ReaderEndOfBookCard(
                        bookTitle: currentTitle, nextBookTitle: next?.title,
                        nextBookCover: cover?.bookID == next?.id ? cover?.image : nil,
                        palette: settings?.value.palette,
                        onOpenNextBook: {
                            guard let next else { return }
                            showsCompletion = false
                            open(next)
                        },
                        onRestart: {
                            showsCompletion = false
                            (onRestart ?? details?.restart)?()
                        },
                        onReturnToLibrary: {
                            showsCompletion = false
                            onReturnToLibrary()
                            dismiss()
                        },
                        onDismiss: { showsCompletion = false }
                    )
                    .padding(ReadingSpacing.gutter)
                    .task(id: next?.id) {
                        cover = nil
                        guard let next, !next.isSecretVault, let revision = CoverStore.revision(for: next.id) else { return }
                        let pixels = CoverStore.bucketedMaxPixels(for: CGSize(width: 36, height: 48), scale: displayScale)
                        let store = next.storageMode == .linked ? try? await library?.store() : nil
                        let thumbnail = await CoverStore.loadAsync(for: next, store: store, revision: revision, maxPixels: pixels)
                        guard !Task.isCancelled, CoverStore.revision(for: next.id) == revision else { return }
                        cover = thumbnail.map { (next.id, UIImage(cgImage: $0.image)) }
                    }
                }
            }
            .animation(FluidMotion.motion(FluidMotion.snappy, reduceMotion: reduceMotion), value: showsCompletion)
            .onChange(of: showsCompletion, initial: true) { _, offered in
                guard offered, !celebrated else { return }
                celebrated = true
                ReaderHaptics.play(.success, enabled: settings?.value.comfort.hapticsEnabled ?? true)
            }
    }
}

private struct ReaderEndOfBookDetails: Equatable {
    let title: String
    let bookID: UUID
    let restart: @MainActor () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.bookID == rhs.bookID && lhs.title == rhs.title
    }
}

private struct ReaderEndOfBookDetailsKey: PreferenceKey {
    static let defaultValue: ReaderEndOfBookDetails? = nil

    static func reduce(value: inout ReaderEndOfBookDetails?, nextValue: () -> ReaderEndOfBookDetails?) {
        value = nextValue() ?? value
    }
}

private struct ReaderBookActionsKey: EnvironmentKey {
    static let defaultValue: [ReaderMenuAction] = []
}

extension EnvironmentValues {
    var readerBookActions: [ReaderMenuAction] {
        get { self[ReaderBookActionsKey.self] }
        set { self[ReaderBookActionsKey.self] = newValue }
    }
}

extension View {
    @MainActor
    func readerBookNavigation(
        neighbors: BookNeighbors, showsCompletion: Binding<Bool>, bookTitle: String? = nil,
        onRestart: (@MainActor () -> Void)? = nil, onReturnToLibrary: @escaping @MainActor () -> Void,
        open: @escaping @MainActor (Book) -> Void
    ) -> some View {
        modifier(ReaderBookNavigationModifier(
            neighbors: neighbors, showsCompletion: showsCompletion, bookTitle: bookTitle,
            onRestart: onRestart, onReturnToLibrary: onReturnToLibrary, open: open
        ))
    }

    @MainActor
    func readerEndOfBookDetails(_ book: Book, restart: @escaping @MainActor () -> Void) -> some View {
        preference(key: ReaderEndOfBookDetailsKey.self, value: ReaderEndOfBookDetails(
            title: book.title, bookID: book.id, restart: restart
        ))
    }
}
