import Foundation
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct QuoteCardShareSheet: View {
    let scope: LibraryOrganizer.Scope
    let excerpt: String
    let libraryBook: @MainActor () -> Book?

    @Environment(\.dismiss) private var dismiss
    @State private var theme: Theme = .paper
    @State private var rendered: (theme: Theme, image: UIImage?)?

    private static let width: CGFloat = 360
    private static let height: CGFloat = 480

    private enum Theme: CaseIterable, Hashable {
        case paper, sepia, night

        var title: LocalizedStringKey {
            switch self {
            case .paper: "밝게"
            case .sepia: "세피아"
            case .night: "어둡게"
            }
        }

        var palette: (paper: Color, ink: Color, accent: Color) {
            switch self {
            case .paper:
                (Color(red: 0.98, green: 0.97, blue: 0.95), Color(red: 0.15, green: 0.17, blue: 0.18),
                 Color(red: 0.28, green: 0.37, blue: 0.42))
            case .sepia:
                (Color(red: 0.95, green: 0.89, blue: 0.78), Color(red: 0.25, green: 0.16, blue: 0.11),
                 Color(red: 0.44, green: 0.28, blue: 0.16))
            case .night:
                (Color(red: 0.12, green: 0.15, blue: 0.19), Color(red: 0.93, green: 0.93, blue: 0.89),
                 Color(red: 0.64, green: 0.74, blue: 0.79))
            }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if scope == .library, let book = libraryBook() {
                    ScrollView {
                        VStack(spacing: 16) {
                            Picker("테마", selection: $theme) {
                                ForEach(Theme.allCases, id: \.self) { Text($0.title).tag($0) }
                            }
                            .pickerStyle(.segmented)

                            preview(book)
                        }
                        .frame(maxWidth: Self.width)
                        .padding(16)
                        .frame(maxWidth: .infinity)
                    }
                    .safeAreaInset(edge: .bottom) {
                        if let rendered, rendered.theme == theme, let image = rendered.image {
                            ShareLink(item: Image(uiImage: image),
                                      preview: SharePreview(book.title, image: Image(uiImage: image))) {
                                Label("이미지 공유", systemImage: "square.and.arrow.up")
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .background(.bar)
                        }
                    }
                    .task(id: theme) { [theme] in
                        guard !Task.isCancelled else { return }
                        rendered = (theme, render(theme))
                    }
                }
            }
            .navigationTitle("인용구 카드")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func preview(_ book: Book) -> some View {
        if let rendered, rendered.theme == theme {
            if let image = rendered.image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .accessibilityLabel(Text(verbatim: "\(cardExcerpt)\n\(book.title)"))
            } else {
                ContentUnavailableView("카드 이미지를 만들지 못했어요.", systemImage: "photo")
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity)
                .aspectRatio(Self.width / Self.height, contentMode: .fit)
        }
    }

    private var cardExcerpt: String {
        let prefix = excerpt.prefix(500)
        let text = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.endIndex == excerpt.endIndex ? text : text + "…"
    }

    private func render(_ theme: Theme) -> UIImage? {
        guard scope == .library, let book = libraryBook(), scope.includes(book) else { return nil }
        let renderer = ImageRenderer(content: card(book, theme: theme))
        renderer.scale = 3.0
        renderer.isOpaque = true
        return renderer.uiImage
    }

    private func card(_ book: Book, theme: Theme) -> some View {
        let palette = theme.palette
        let author = book.author?.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: "“")
                .font(.system(size: 52, design: .serif))
                .frame(height: 44, alignment: .topLeading)
                .foregroundStyle(palette.accent)

            Text(verbatim: cardExcerpt)
                .font(.system(size: 22, design: .serif))
                .lineSpacing(3)
                .lineLimit(9)

            Spacer(minLength: 24)

            Rectangle()
                .fill(palette.accent.opacity(0.55))
                .frame(width: 40, height: 1)
                .padding(.bottom, 12)

            VStack(alignment: .leading, spacing: 4) {
                Text(book.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(2)
                if let author, !author.isEmpty {
                    Text(author)
                        .font(.system(size: 13))
                        .foregroundStyle(palette.accent)
                        .lineLimit(1)
                }
            }
            .layoutPriority(1)
        }
        .foregroundStyle(palette.ink)
        .padding(32)
        .frame(width: Self.width, height: Self.height, alignment: .leading)
        .background(palette.paper)
    }
}
