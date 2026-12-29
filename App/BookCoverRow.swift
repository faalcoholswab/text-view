import DesignSystem
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct BookCoverRow<Content: View>: View {
    let book: Book
    let isMissing: Bool
    private let content: () -> Content

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var scaledCoverWidth: CGFloat = 56

    init(book: Book, isMissing: Bool = false, @ViewBuilder content: @escaping () -> Content) {
        self.book = book
        self.isMissing = isMissing
        self.content = content
    }

    private var coverWidth: CGFloat {
        min(max(scaledCoverWidth, 48), 72)
    }

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReadingSpacing.tight + 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: ReadingSpacing.item))
        layout {
            BookCoverThumbnail(book: book, isMissing: isMissing, width: coverWidth, cornerRadius: 4)
                .shadow(color: .black.opacity(0.10), radius: 3, y: 2)
            content()
        }
    }
}

@MainActor
struct BookCoverThumbnail: View {
    private struct LoadKey: Equatable, Sendable {
        let source: CoverStore.Source
        let maxPixels: Int
        let revision: UInt64
    }

    let book: Book
    let isMissing: Bool
    let width: CGFloat
    var cornerRadius: CGFloat = 6
    @Environment(\.displayScale) private var displayScale
    @Environment(LibrarySession.self) private var library: LibrarySession?
    @State private var revisionBox: CoverRevisionBox?
    @State private var loaded: (key: LoadKey, thumbnail: CoverStore.Thumbnail)?

    private var targetSize: CGSize {
        CGSize(width: width, height: width * 1.5)
    }

    private var coverSource: CoverStore.Source? {
        guard !isMissing, !book.isSecretVault else { return nil }
        switch book.format {
        case .plainText, .html, .markdown, .docx: return nil
        case .epub, .pdf, .comicArchive, .fb2, .mobi: return CoverStore.Source(book)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Group {
            if let source = coverSource {
                loadableArtwork(source)
            } else {
                coverArtwork(thumbnail: nil)
            }
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color(uiColor: .separator).opacity(0.6), lineWidth: 0.5))
        .opacity(isMissing ? 0.55 : 1)
        .accessibilityHidden(true)
    }

    private func loadableArtwork(_ source: CoverStore.Source) -> some View {
        let key: LoadKey? = revisionBox.flatMap { box in
            guard box.bookID == source.id else { return nil }
            return LoadKey(
                source: source, maxPixels: CoverStore.bucketedMaxPixels(for: targetSize, scale: displayScale),
                revision: box.value
            )
        }
        return coverArtwork(thumbnail: key == loaded?.key ? loaded?.thumbnail : nil)
            .task(id: source.id) { @MainActor in
                guard !Task.isCancelled else { return }
                revisionBox = CoverStore.observeRevision(for: source.id)
            }
            .task(id: key) { @MainActor in
                guard !Task.isCancelled else { return }
                guard let key else {
                    if loaded != nil { loaded = nil }
                    return
                }
                if loaded != nil, loaded?.key != key { loaded = nil }
                let store = book.storageMode == .linked ? try? await library?.store() : nil
                let image = await CoverStore.loadAsync(
                    for: book, store: store, revision: key.revision, maxPixels: key.maxPixels
                )
                guard !Task.isCancelled, CoverStore.revision(for: key.source.id) == key.revision else { return }
                if let image {
                    if loaded?.thumbnail !== image { loaded = (key, image) }
                } else if loaded != nil {
                    loaded = nil
                }
            }
            .onDisappear { loaded = nil }
    }

    @ViewBuilder
    private func coverArtwork(thumbnail: CoverStore.Thumbnail?) -> some View {
        if let thumbnail {
            Image(decorative: thumbnail.image, scale: displayScale)
                .resizable()
                .scaledToFill()
        } else if isMissing || book.isSecretVault {
            placeholderView
        } else {
            BookJacket(title: book.title, author: book.author, ink: BookInk(seed: book.id.uuid.0), width: width)
        }
    }

    private var placeholderView: some View {
        let tint = book.format.coverTint
        return ZStack {
            Color(uiColor: .tertiarySystemFill)
            tint.opacity(0.11)
            Image(systemName: book.format.coverSymbol)
                .font(width >= 74 ? .title2.weight(.medium) : .callout.weight(.medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint)
        }
    }
}

private extension BookFormat {
    var coverSymbol: String {
        switch self {
        case .epub: return "book.closed"
        case .plainText: return "doc.text"
        case .pdf: return "doc.richtext"
        case .comicArchive: return "photo.on.rectangle.angled"
        case .html: return "globe"
        case .markdown: return "doc.plaintext"
        case .fb2: return "book.pages"
        case .docx: return "doc.text.fill"
        case .mobi: return "book.closed.fill"
        }
    }

    var coverTint: Color {
        switch self {
        case .epub: return .indigo
        case .plainText: return .blue
        case .pdf: return .orange
        case .comicArchive: return .teal
        case .html: return .purple
        case .markdown: return .cyan
        case .fb2: return .mint
        case .docx: return .blue
        case .mobi: return .brown
        }
    }
}
