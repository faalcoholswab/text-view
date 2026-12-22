import Foundation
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
    var contentsCount: Int? = nil
    var bookmarkCount: Int? = nil
    var annotationCount: Int? = nil
    var textPage: ((UInt64) -> Int?)? = nil
    @ViewBuilder let contents: () -> Contents
    @Environment(ViewerSettingsStore.self) private var settings: ViewerSettingsStore?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var tab: Tab = .contents

    private enum Tab: Hashable { case contents, bookmarks, highlights }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    picker.pickerStyle(.menu)
                } else {
                    picker.pickerStyle(.segmented)
                }
            }
            .padding(.horizontal, ReadingSpacing.gutter)
            .padding(.vertical, ReadingSpacing.compact)
            tabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("목차·기록")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: tab) {
            ReaderHaptics.play(.quickAction, enabled: settings?.value.comfort.hapticsEnabled ?? true)
        }
    }

    private var picker: some View {
        Picker("목차·기록", selection: $tab) {
            segmentTitle("목차", count: contentsCount).tag(Tab.contents)
            segmentTitle("책갈피", count: bookmarkCount).tag(Tab.bookmarks)
            segmentTitle("형광펜", count: annotationCount).tag(Tab.highlights)
        }
    }

    private func segmentTitle(_ title: LocalizedStringKey, count: Int?) -> Text {
        let label = Text(title)
        guard !book.isSecretVault || library.isVaultUnlocked, let count else { return label }
        return label + Text(verbatim: " \(count.formatted())")
    }

    @ViewBuilder
    private var tabContent: some View {
        if tab == .highlights {
            AnnotationList(library: library, book: book, model: annotations, showsNavigationTitle: false,
                           textPage: textPage, onJump: jumpToAnnotation)
        } else if book.isSecretVault && !library.isVaultUnlocked {
            ContentUnavailableView("비밀 서재가 잠겨 있어요", systemImage: "lock")
        } else if tab == .bookmarks {
            BookmarkList(library: library, bookID: book.id, jump: jumpToBookmark, remove: removeBookmark)
        } else {
            contents()
        }
    }
}
