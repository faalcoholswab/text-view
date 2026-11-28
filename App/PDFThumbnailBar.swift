import DesignSystem
import Observation
import PDFKit
import SwiftUI
import UIKit

@MainActor
struct PDFThumbnailBar: View {
    let page: Int
    let pageCount: Int
    let palette: ReaderPalette
    let loader: PDFThumbnailLoader
    let isObscured: Bool
    let go: (Int) -> Void
    let scrubbingChanged: (Bool) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .caption2) private var captionHeight: CGFloat = 16
    @GestureState private var dragging = false
    @State private var dragPages: Range<Int>?
    @State private var lastTarget: Int?

    private let cellWidth: CGFloat = 52
    private let previewHeight: CGFloat = 52

    private struct LoadRequest: Equatable {
        let pages: Range<Int>
        let allowed: Bool
    }

    var body: some View {
        GeometryReader { geometry in
            let gap = ReadingSpacing.tight
            let stride = cellWidth + gap
            let capacity = max(1, Int((geometry.size.width + gap) / stride))
            let count = min(pageCount, capacity)
            let start = min(max(0, page - count / 2), pageCount - count)
            let pages = dragPages ?? start..<(start + count)
            let request = LoadRequest(
                pages: pages, allowed: !isObscured && scenePhase == .active && !ReaderPowerPolicy.shared.critical
            )

            HStack(spacing: gap) {
                ForEach(pages, id: \.self, content: cell)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($dragging) { _, state, _ in state = true }
                    .onChanged { value in
                        guard !pages.isEmpty else { return }
                        if dragPages == nil { dragPages = pages }
                        let slot = min(pages.count - 1, Int(max(0, value.location.x) / stride))
                        let target = pages.lowerBound + slot
                        guard target != lastTarget else { return }
                        lastTarget = target
                        go(target)
                    }
            )
            .frame(maxWidth: .infinity, alignment: .center)
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("쪽 미리보기")
            .accessibilityValue("\(pageCount)쪽 중 \(page + 1)쪽")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: if page + 1 < pageCount { go(page + 1) }
                case .decrement: if page > 0 { go(page - 1) }
                @unknown default: break
                }
            }
            .onChange(of: request, initial: true) { _, request in
                loader.setVisiblePages(request.allowed ? request.pages.sorted { abs($0 - page) < abs($1 - page) } : [])
            }
        }
        .frame(height: previewHeight + ReadingSpacing.tight + captionHeight)
        .padding(.horizontal, ReadingSpacing.item)
        .onChange(of: dragging) { _, active in
            if !active {
                dragPages = nil
                lastTarget = nil
            }
            scrubbingChanged(active)
        }
        .onDisappear {
            loader.setVisiblePages([])
            scrubbingChanged(false)
        }
    }

    private func cell(_ index: Int) -> some View {
        let selected = index == page
        return VStack(spacing: ReadingSpacing.tight) {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(palette.text.opacity(selected ? 0.16 : 0.06))
                if let thumbnail = loader.images[index] {
                    Image(decorative: thumbnail.image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .padding(3)
                } else {
                    Image(systemName: "doc")
                        .font(.body)
                        .foregroundStyle(palette.secondary)
                }
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(selected ? palette.accent : palette.text.opacity(0.18), lineWidth: selected ? 2 : 1)
            }
            .frame(height: previewHeight)
            Text(verbatim: (index + 1).formatted())
                .font(.caption2.monospacedDigit().weight(selected ? .bold : .regular))
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .frame(height: captionHeight)
        }
        .frame(width: cellWidth)
    }
}

/// Synchronous viewport updates can cancel stale work even while PDFKit is drawing.
@MainActor @Observable
final class PDFThumbnailLoader {
    private(set) var images: [Int: PDFThumbnailRenderer.Thumbnail] = [:]
    @ObservationIgnored private var source: PDFThumbnailRenderer.Source?
    @ObservationIgnored private var visible: [Int] = []
    @ObservationIgnored private var attempted: Set<Int> = []
    @ObservationIgnored private var work: (index: Int, task: Task<Void, Never>)?
    @ObservationIgnored private var recency: [Int] = []
    @ObservationIgnored private var bytes = 0
    // Visible images and cached images share this bound. At 3× a square thumbnail uses ~0.84 MiB.
    private static let byteLimit = 24 * 1_024 * 1_024
    private static let countLimit = 64

    func open(fileURL: URL, fileAccess: BookFileAccess.Lease?) {
        close()
        source = .init(id: UUID(), url: fileURL, fileAccess: fileAccess)
    }

    func close() {
        setVisiblePages([])
        if let id = source?.id {
            source = nil
            Task { await PDFThumbnailRenderer.shared.release(id) }
        }
        images.removeAll()
        recency.removeAll()
        bytes = 0
    }

    func setVisiblePages(_ pages: [Int]) {
        visible = pages
        attempted.formIntersection(pages)
        for index in pages.reversed() where images[index] != nil { touch(index) }
        if let work, !pages.contains(work.index) { work.task.cancel() }
        schedule()
    }

    private func schedule() {
        guard work == nil, let source, !ReaderPowerPolicy.current.critical,
              let index = visible.first(where: { images[$0] == nil && !attempted.contains($0) }) else { return }
        let task = Task { [weak self] in
            let thumbnail: PDFThumbnailRenderer.Thumbnail?
            if ReaderPowerPolicy.current.reduced {
                try? await Task.sleep(for: .milliseconds(120))
            }
            if Task.isCancelled {
                thumbnail = nil
            } else {
                thumbnail = await PDFThumbnailRenderer.shared.render(index, from: source)
            }
            self?.finished(index, sourceID: source.id, thumbnail: thumbnail)
        }
        work = (index, task)
    }

    private func finished(_ index: Int, sourceID: UUID, thumbnail: PDFThumbnailRenderer.Thumbnail?) {
        work = nil
        if !Task.isCancelled, !ReaderPowerPolicy.current.critical, source?.id == sourceID, visible.contains(index) {
            attempted.insert(index)
            if let thumbnail { insert(thumbnail, at: index) }
        }
        schedule()
    }

    private func insert(_ thumbnail: PDFThumbnailRenderer.Thumbnail, at index: Int) {
        guard thumbnail.cost <= Self.byteLimit else { return }
        while bytes + thumbnail.cost > Self.byteLimit || images.count >= Self.countLimit {
            if let evicted = images.removeValue(forKey: recency.removeFirst()) { bytes -= evicted.cost }
        }
        images[index] = thumbnail
        bytes += thumbnail.cost
        touch(index)
    }

    private func touch(_ index: Int) {
        if let old = recency.firstIndex(of: index) { recency.remove(at: old) }
        recency.append(index)
    }
}

/// The shared actor is the process-wide render limit (one). Its PDFKit objects never leave it.
actor PDFThumbnailRenderer {
    static let shared = PDFThumbnailRenderer()

    struct Source: Sendable {
        let id: UUID
        let url: URL
        let fileAccess: BookFileAccess.Lease?
    }

    // CGImage is immutable; no PDFKit or mutable UIKit state crosses to the UI.
    final class Thumbnail: @unchecked Sendable {
        let image: CGImage
        var cost: Int { image.bytesPerRow * image.height }
        init(_ image: CGImage) { self.image = image }
    }

    private var source: Source?
    private var document: PDFDocument?

    func release(_ id: UUID) {
        if source?.id == id {
            document = nil
            source = nil
        }
    }

    func render(_ index: Int, from input: Source) -> Thumbnail? {
        guard !Task.isCancelled, !ReaderPowerPolicy.current.critical else { return nil }
        return autoreleasepool {
            if source?.id != input.id {
                document = nil
                source = input
                document = PDFDocument(url: input.url)
            }
            guard !Task.isCancelled, let document, !document.isLocked, let page = document.page(at: index) else {
                return nil
            }
            let size = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox)).size
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
            let longest = max(size.width, size.height)
            guard longest <= 50_000, !Task.isCancelled, !ReaderPowerPolicy.current.critical else { return nil }
            let target = CGSize(width: max(1, size.width / longest * 156),
                                height: max(1, size.height / longest * 156))
            // PDFKit cannot interrupt this synchronous call; a cancelled result is never retained.
            guard let image = page.thumbnail(of: target, for: .cropBox).cgImage, !Task.isCancelled,
                  image.width <= 512, image.height <= 512 else { return nil }
            return Thumbnail(image)
        }
    }
}
