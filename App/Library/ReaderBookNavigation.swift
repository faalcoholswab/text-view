import Foundation
import Observation
import ReaderCore
import SwiftUI

@MainActor
@Observable
final class ReaderBookNavigationState {
    let bookID: UUID
    var offersNext = false

    init(bookID: UUID) { self.bookID = bookID }
}

@MainActor
private struct ReaderBookNavigationModifier: ViewModifier {
    let neighbors: BookNeighbors
    @Binding var offersNext: Bool
    let open: @MainActor (Book) -> Void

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
            .alert("책을 다 읽었어요", isPresented: $offersNext, presenting: neighbors.next) { next in
                Button("다음 책") { open(next) }
                Button("취소", role: .cancel) {}
            } message: { next in
                Text(next.title)
            }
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
        neighbors: BookNeighbors, offersNext: Binding<Bool>, open: @escaping @MainActor (Book) -> Void
    ) -> some View {
        modifier(ReaderBookNavigationModifier(neighbors: neighbors, offersNext: offersNext, open: open))
    }
}
