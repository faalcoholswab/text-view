import DesignSystem
import ReaderCore
import SwiftUI

@MainActor
struct ReaderNavigationSheet<Contents: View>: View {
    let library: LibrarySession
    let book: Book
    let annotations: ReaderAnnotations
    let jumpToBookmark: (Bookmark) -> Void
    let removeBookmark: (UUID) -> Void
    let jumpToAnnotation: (BookAnnotation) -> Void
    @ViewBuilder let contents: () -> Contents
    @State private var tab: Tab = .contents

    private enum Tab: Hashable { case contents, bookmarks, highlights }

    var body: some View {
        VStack(spacing: 0) {
            Picker("목차·기록", selection: $tab) {
                Text("목차").tag(Tab.contents)
                Text("책갈피").tag(Tab.bookmarks)
                Text("형광펜").tag(Tab.highlights)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, ReadingSpacing.gutter)
            .padding(.vertical, ReadingSpacing.compact)
            tabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("목차·기록")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private var tabContent: some View {
        if tab == .highlights {
            // Keep the annotation list's own scope checks and lock-triggered export cleanup.
            AnnotationList(library: library, book: book, model: annotations, showsNavigationTitle: false,
                           onJump: jumpToAnnotation)
        } else if book.isSecretVault && !library.isVaultUnlocked {
            ContentUnavailableView("비밀 서재가 잠겨 있어요", systemImage: "lock")
        } else if tab == .bookmarks {
            BookmarkList(library: library, bookID: book.id, jump: jumpToBookmark, remove: removeBookmark)
        } else {
            contents()
        }
    }
}
