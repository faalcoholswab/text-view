import Foundation
import ReaderCore
import SwiftUI

@MainActor
extension View {
    func opensReaderAnnotation(
        bookID: UUID, when ready: Bool, jump: @escaping (BookAnnotation) -> Void
    ) -> some View {
        modifier(ReaderAnnotationArrival(bookID: bookID, ready: ready, jump: jump))
    }
}

private struct InitialAnnotationKey: EnvironmentKey {
    static let defaultValue: BookAnnotation? = nil
}

extension EnvironmentValues {
    var initialReaderAnnotation: BookAnnotation? {
        get { self[InitialAnnotationKey.self] }
        set { self[InitialAnnotationKey.self] = newValue }
    }
}

@MainActor
private struct ReaderAnnotationArrival: ViewModifier {
    let bookID: UUID
    let ready: Bool
    let jump: (BookAnnotation) -> Void
    @Environment(\.initialReaderAnnotation) private var annotation
    @State private var opened = false

    func body(content: Content) -> some View {
        content.onChange(of: ready, initial: true) { _, ready in
            guard ready, !opened, let annotation, annotation.bookID == bookID else { return }
            opened = true
            jump(annotation)
        }
    }
}

@MainActor
struct LibraryAnnotationsDestination: View {
    let library: LibrarySession
    let open: (ReadingSelection, BookAnnotation) -> Void
    @State private var annotations = ReaderAnnotations()
    @State private var opening = false
    @State private var openError: String?

    var body: some View {
        AnnotationList(library: library, model: annotations, onJump: jump)
            .observesAnnotations(annotations, library: library, bookID: nil, scope: .library)
            .annotationNotice(Binding(
                get: { openError ?? annotations.notice },
                set: { if $0 == nil { openError = nil; annotations.notice = nil } }
            ))
    }

    private func jump(_ annotation: BookAnnotation) {
        guard !opening, library.catalog.contains(where: { $0.id == annotation.bookID }) else { return }
        opening = true
        Task {
            defer { opening = false }
            do {
                let selection = try await library.readerSelection(annotation.bookID)
                guard !selection.book.isSecretVault, library.catalog.contains(where: { $0.id == selection.id }) else {
                    return
                }
                open(selection, annotation)
            } catch is CancellationError {
            } catch {
                openError = String(localized: "이 구절의 책을 열지 못했어요. 서재에서 다시 열어 보세요.")
            }
        }
    }
}
