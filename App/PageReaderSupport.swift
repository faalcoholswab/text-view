import DesignSystem
import Foundation
import Observation
import ReaderCore
import SwiftData
import SwiftUI
import UIKit

enum PageReaderError: Error {
    case fileUnavailable
}

/// Locates a page-based library file before a viewer opens it; call off the main actor.
enum PageReaderFile {
    static func locate(_ selection: ReadingSelection) throws -> (url: URL, size: UInt64) {
        let file: URL
        do { file = try selection.fileAccess?.url ?? BookFileAccess.managedURL(for: selection.book) }
        catch { throw PageReaderError.fileUnavailable }
        guard let size = try? LibraryPaths.regularSize(file), size > 0 else { throw PageReaderError.fileUnavailable }
        return (file, size)
    }
}

@MainActor
final class ReaderProgressDebounce {
    private let clock = ContinuousClock()
    private var firstChange: ContinuousClock.Instant?
    private var task: Task<Void, Never>?

    func schedule(_ flush: @escaping @MainActor (Bool) -> Void) {
        // Layout and WebKit reports can arrive after the lifecycle flush.
        guard UIApplication.shared.applicationState == .active else {
            flush(true)
            return
        }
        let now = clock.now
        let first = firstChange ?? now
        firstChange = first
        task?.cancel()
        let deadline = min(now.advanced(by: .seconds(3)), first.advanced(by: .seconds(15)))
        if deadline <= now {
            flush(false)
            return
        }
        task = Task { [clock] in
            do {
                try await clock.sleep(until: deadline, tolerance: .zero)
                try Task.checkCancellation()
                flush(false)
            } catch {}
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        firstChange = nil
    }
}

/// Library bookkeeping shared by the comic, PDF, and EPUB/HTML viewers: the current record, the
/// "recently opened" stamp, debounced page progress or chapter locations, and bookmarks.
@MainActor
@Observable
final class PageReaderSession {
    private(set) var selection: ReadingSelection
    var notice: String?

    let library: LibrarySession
    private let progressDebounce = ReaderProgressDebounce()
    @ObservationIgnored private var pendingProgress: ReadingProgress?
    @ObservationIgnored private var hasCurrentSnapshot = false
    @ObservationIgnored private var markedOpened = false
    @ObservationIgnored private var shownPage: Int?
    @ObservationIgnored private var seededProgress = false
    @ObservationIgnored private var shownLocation: EPUBLocation?
    @ObservationIgnored private var shownPageIsComplete = false
    /// Bumped by every scheduled chapter save; a failed write is requeued only while it is the latest.
    @ObservationIgnored private var chapterWriteGeneration = 0
    /// The generation of `pendingProgress` when it is a chapter save; nil for page saves.
    @ObservationIgnored private var pendingChapterWrite: Int?
    /// The newest chapter location scheduled in this session, written or not; the closing write repeats it.
    @ObservationIgnored private var latestChapterProgress: ReadingProgress?
    @ObservationIgnored private(set) var isActive = true

    init(selection: ReadingSelection, library: LibrarySession) {
        self.selection = selection
        self.library = library
    }

    var bookID: UUID { selection.id }
    var completedPage: Int? { shownPageIsComplete ? shownPage : nil }

    func didShowEnd() {
        if isActive { library.readerDidShowEnd(for: bookID) }
    }

    /// Rereads the record once per viewer so a position flushed by the previous viewer wins.
    func latestSelection() async throws -> ReadingSelection {
        if !hasCurrentSnapshot {
            let latest = try await library.readerSelection(selection.id, using: selection.fileAccess)
            try Task.checkCancellation()
            selection = latest
            hasCurrentSnapshot = true
        }
        return selection
    }

    /// The stored page clamped to the opened document; restoring does not count as a change.
    func restoredPage(pageCount: Int) -> Int {
        guard pageCount > 0 else { return 0 }
        let page = min(max(selection.progress?.pageIndex ?? 0, 0), pageCount - 1)
        shownPage = page
        shownPageIsComplete = selection.progress?.fraction == 1
        return page
    }

    func markOpened(fileSize: UInt64) async throws {
        guard !markedOpened else { return }
        do {
            let store = try await library.store()
            try Task.checkCancellation()
            try await store.markOpened(selection.id, fileSize: fileSize, at: Date())
            markedOpened = true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            notice = String(localized: "최근에 읽은 기록을 저장하지 못했어요.")
        }
    }

    /// The first page is on screen. A book without saved progress records it now, so a
    /// one-page document, where no page change ever happens, still reads as finished.
    func didConfirmDisplay(page: Int, pageCount: Int) {
        guard isActive, !seededProgress, selection.progress == nil, pendingProgress == nil,
              page == shownPage else { return }
        seededProgress = true
        scheduleSave(page: page, pageCount: pageCount, showsFinalPage: false)
    }

    /// Call only for a page measured on screen, never for a requested one that may not arrive.
    func pageDidChange(_ page: Int, pageCount: Int, showsFinalPage: Bool = false) {
        // A restored anchor may already be on screen, but not yet recorded as finished.
        guard isActive, pageCount > 0,
              page != shownPage || (showsFinalPage && !shownPageIsComplete) else { return }
        shownPage = page
        scheduleSave(page: page, pageCount: pageCount, showsFinalPage: showsFinalPage)
    }

    private func scheduleSave(page: Int, pageCount: Int, showsFinalPage: Bool) {
        guard pageCount > 0 else { return }
        let progress = ReadingProgress(
            bookID: selection.id, pageIndex: page, pageCount: pageCount, showsFinalPage: showsFinalPage
        )
        shownPageIsComplete = progress.fraction == 1
        pendingProgress = progress
        pendingChapterWrite = nil
        scheduleProgressFlush(for: progress)
    }

    @discardableResult
    func flushProgress(background: Bool = true) -> Bool {
        progressDebounce.cancel()
        let progressToWrite = pendingProgress
        if let progress = progressToWrite {
            pendingProgress = nil
            let chapterWrite = pendingChapterWrite
            pendingChapterWrite = nil
            library.enqueueReaderWrite(for: selection.id, progress: progress) {
                _ = try await $0.updateProgress(progress)
            } onFailure: { [weak self] in
                guard let self else { return }
                if let chapterWrite {
                    // Requeued only while no newer chapter save exists and the reader is still there.
                    if isActive, chapterWrite == chapterWriteGeneration, pendingProgress == nil,
                       shownLocation?.packed == progress.epubLocation.packed {
                        pendingProgress = progress
                        pendingChapterWrite = chapterWrite
                    }
                } else if isActive, shownPage == progress.pageIndex,
                          shownPageIsComplete == (progress.fraction == 1), pendingProgress == nil {
                    pendingProgress = progress
                }
                notice = String(localized: "읽던 위치를 저장하지 못했어요.")
            }
        }
        if background { library.assertBackgroundTime(for: selection.id) }
        return progressToWrite != nil
    }

    func addBookmark(page: Int, preview: String) {
        let bookmark = Bookmark(bookID: selection.id, pageIndex: page, previewText: preview)
        Task {
            do {
                try await library.write(refresh: .bookmarks) { try await $0.addBookmark(bookmark) }
                Self.announceBookmarkAdded()
            } catch { notice = String(localized: "책갈피를 저장하지 못했어요.") }
        }
    }

    /// The add button gives no visual change, so VoiceOver hears the result instead.
    private static func announceBookmarkAdded() {
        UIAccessibility.post(notification: .announcement, argument: String(localized: "책갈피를 추가했어요."))
    }

    func deleteBookmark(_ id: UUID) {
        let bookID = selection.id
        Task {
            do { try await library.write(refresh: .bookmarks) { try await $0.deleteBookmark(id, from: bookID) } }
            catch { notice = String(localized: "책갈피를 삭제하지 못했어요.") }
        }
    }

    func close() {
        guard isActive else { return }
        flushProgress()
        isActive = false
    }

    // MARK: Chapter locations (EPUB and HTML)

    /// The stored chapter location clamped to the opened document; restoring does not count as a change.
    func restoredLocation(chapterCount: Int) -> EPUBLocation {
        let stored = selection.progress?.epubLocation ?? EPUBLocation(chapterIndex: 0, chapterProgress: 0)
        let location = stored.clamped(chapterCount: chapterCount)
        shownLocation = location
        return location
    }

    /// The restored location is on screen. A book without saved progress records it now, so a
    /// short document that is never scrolled still shows as opened in the library.
    func didConfirmDisplay(location: EPUBLocation, chapterCount: Int) {
        guard isActive, !seededProgress, selection.progress == nil, pendingProgress == nil,
              location.packed == shownLocation?.packed else { return }
        seededProgress = true
        scheduleSave(ReadingProgress(bookID: selection.id, location: location, chapterCount: chapterCount))
    }

    func locationDidChange(_ location: EPUBLocation, chapterCount: Int) {
        guard isActive, chapterCount > 0, location.packed != shownLocation?.packed else { return }
        if let shownLocation, location.chapterIndex != shownLocation.chapterIndex {
            flushProgress()
        }
        shownLocation = location
        scheduleSave(ReadingProgress(bookID: selection.id, location: location, chapterCount: chapterCount))
    }

    /// Closes a chapter reader. Its last write takes a reserved place in the book's write queue
    /// right away, so a reopen of the book waits for it; the place is filled with the outgoing
    /// document's sampled location (when it moved) or the newest known one, and retried twice.
    /// A write that already failed after an earlier save is covered by repeating the newest one.
    func closeChapterReader(finalLocation: Task<EPUBLocation?, Never>?, chapterCount: Int) {
        guard isActive else { return }
        isActive = false
        progressDebounce.cancel()
        let known = latestChapterProgress
        pendingProgress = nil
        pendingChapterWrite = nil
        chapterWriteGeneration += 1
        guard known != nil || finalLocation != nil else { return }
        let bookID = selection.id
        let shown = shownLocation
        let slot = library.reserveReaderWrite(for: bookID, retries: 2)
        library.assertBackgroundTime(for: bookID)
        Task {
            var newest = known
            if let location = await finalLocation?.value, chapterCount > 0, location.packed != shown?.packed {
                newest = ReadingProgress(bookID: bookID, location: location, chapterCount: chapterCount)
            }
            guard let progress = newest else {
                slot.release()
                return
            }
            slot.fill(progress: progress) { _ = try await $0.updateProgress(progress) } onFailure: { [weak self] in
                self?.notice = "읽던 위치를 저장하지 못했어요."
            }
        }
    }

    private func scheduleSave(_ progress: ReadingProgress) {
        pendingProgress = progress
        latestChapterProgress = progress
        chapterWriteGeneration += 1
        pendingChapterWrite = chapterWriteGeneration
        scheduleProgressFlush(for: progress)
    }

    private func scheduleProgressFlush(for progress: ReadingProgress) {
        let book = selection.book
        if LibrarySession.isFinished(progress, format: book.format, fileSize: book.fileSizeBytes) {
            flushProgress()
            return
        }
        progressDebounce.schedule { [weak self] in self?.flushProgress(background: $0) }
    }

    func addBookmark(location: EPUBLocation, preview: String) {
        let bookmark = Bookmark(bookID: selection.id, location: location, previewText: preview)
        Task {
            do {
                try await library.write(refresh: .bookmarks) { try await $0.addBookmark(bookmark) }
                Self.announceBookmarkAdded()
            } catch { notice = "책갈피를 저장하지 못했어요." }
        }
    }

    /// Korean copy for a failed open; a missing file also refreshes the library's file check.
    func openFailureMessage(for error: Error) async -> String {
        switch error {
        case PageReaderError.fileUnavailable:
            await library.refreshInventory()
            return String(localized: "서재 파일을 찾을 수 없거나 열 수 없어요. 파일 앱에서 삭제했다면 다시 가져와 주세요.")
        case let error as FileImportError:
            return error.errorDescription ?? String(localized: "파일을 열 수 없어요.")
        default:
            return String(localized: "문서를 열지 못했어요. 다시 시도하거나 원본 파일을 다시 가져와 주세요.")
        }
    }
}

/// The pages one position of `PageReaderControls` shows (0-based, `first...last`) out of `pageCount`.
struct PageReaderSpan: Equatable {
    let first: Int
    let last: Int
    let pageCount: Int
}

/// Page slider with an "n / N" label and previous/next buttons for page-based viewers. It draws no
/// background; the floating bar around it supplies one (`readerHUDSurface`).
@MainActor
struct PageReaderControls: View {
    let page: Int
    let pageCount: Int
    let enabled: Bool
    /// Right-to-left comics advance toward the left, so the slider and buttons mirror.
    let rightToLeft: Bool
    let palette: ReaderPalette
    let go: (Int) -> Void
    /// Reports slider drags so the floating bars stay up while the reader scrubs.
    var scrubbingChanged: (Bool) -> Void = { _ in }
    /// For viewers whose positions are screens of one or two pages (comic spreads): `page` and
    /// `pageCount` then count screens, and this names the pages a screen shows. nil: one page each.
    var span: ((Int) -> PageReaderSpan)? = nil
    /// A thumbnail strip can supply scrubbing instead, leaving one row for buttons and position.
    var showsSlider = true
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var scrubbing = false
    @State private var scrubPage = 0.0

    private func pages(at position: Int) -> PageReaderSpan {
        span?(position) ?? PageReaderSpan(first: position, last: position, pageCount: pageCount)
    }

    /// "n" or "n–m" (1-based) and the total page count.
    private func positionText(_ position: Int) -> String {
        let covered = pages(at: position)
        let range = covered.first == covered.last ? "\(covered.first + 1)" : "\(covered.first + 1)–\(covered.last + 1)"
        return "\(range) / \(covered.pageCount)"
    }

    /// The pages (1-based, "n" or "n–m") of the position the previous / next button goes to.
    private var previousTargetPages: String { targetPages(page > 0 ? page - 1 : 0) }
    private var nextTargetPages: String { targetPages(min(page + 1, max(pageCount - 1, 0))) }

    private func targetPages(_ position: Int) -> String {
        let covered = pages(at: position)
        guard span != nil, covered.first != covered.last else { return "\(covered.first + 1)" }
        return "\(covered.first + 1)–\(covered.last + 1)"
    }

    /// Positions are screens (one page or a spread) when `span` is set.
    private var sliderHint: Text {
        span == nil ? Text("위아래로 쓸어 한 쪽씩 이동해요.") : Text("위아래로 쓸어 한 화면씩 이동해요.")
    }

    var body: some View {
        let shown = min(max(scrubbing ? Int(scrubPage.rounded()) : page, 0), max(pageCount - 1, 0))
        let shownPages = pages(at: shown)
        let fraction = shownPages.pageCount > 0 ? Double(shownPages.last + 1) / Double(shownPages.pageCount) : 0
        let percent = fraction.formatted(.percent.precision(.fractionLength(0)))

        VStack(spacing: ReadingSpacing.tight) {
            if !showsSlider {
                HStack {
                    if rightToLeft { nextIconButton } else { previousIconButton }
                    positionSummary(shown: shown, percent: percent)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                    if rightToLeft { previousIconButton } else { nextIconButton }
                }
            } else if dynamicTypeSize.isAccessibilitySize {
                accessibilityLayout(shown: shown, percent: percent)
            } else {
                compactLayout(shown: shown, percent: percent)
            }
        }
        .padding(.horizontal, ReadingSpacing.item)
        .foregroundStyle(palette.text)
        .tint(palette.accent)
        .onDisappear {
            if scrubbing {
                scrubbing = false
                scrubbingChanged(false)
            }
        }
    }

    private func compactLayout(shown: Int, percent: String) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: ReadingSpacing.compact) {
                if rightToLeft { nextIconButton } else { previousIconButton }
                if pageCount > 1 {
                    pageSlider(shown: shown, percent: percent)
                } else {
                    Spacer(minLength: 0)
                }
                if rightToLeft { previousIconButton } else { nextIconButton }
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            // The slider already speaks the position; a single-page document has only this.
            positionSummary(shown: shown, percent: percent)
                .accessibilityHidden(pageCount > 1)
        }
    }

    private func accessibilityLayout(shown: Int, percent: String) -> some View {
        VStack(spacing: ReadingSpacing.compact) {
            positionSummary(shown: shown, percent: percent)
                .accessibilityHidden(pageCount > 1)
            if pageCount > 1 {
                pageSlider(shown: shown, percent: percent)
            }
            VStack(spacing: ReadingSpacing.compact) {
                if rightToLeft {
                    nextTextButton
                    previousTextButton
                } else {
                    previousTextButton
                    nextTextButton
                }
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, ReadingSpacing.compact)
    }

    private func pageSlider(shown: Int, percent: String) -> some View {
        Slider(
            value: Binding(
                get: { scrubbing ? scrubPage : Double(page) },
                set: { value in
                    if scrubbing { scrubPage = value } else { go(Int(value.rounded())) }
                }
            ),
            in: 0...Double(pageCount - 1),
            step: 1,
            onEditingChanged: { editing in
                if editing { scrubPage = Double(page) }
                scrubbing = editing
                scrubbingChanged(editing)
                if !editing { go(Int(scrubPage.rounded())) }
            }
        )
        .frame(minHeight: ReadingSpacing.minTouchTarget)
        .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
        .accessibilityLabel("쪽 이동")
        .accessibilityValue(Text("\(positionText(shown))쪽, \(percent)"))
        .accessibilityHint(sliderHint)
        .disabled(!enabled)
    }

    private func positionSummary(shown: Int, percent: String) -> some View {
        Text(verbatim: "\(positionText(shown)) · \(percent)")
            .font(ReadingTypography.label.monospacedDigit())
            .foregroundStyle(palette.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(Text("\(positionText(shown))쪽, \(percent)"))
    }

    private var previousIconButton: some View {
        Button {
            go(page - 1)
        } label: {
            Image(systemName: rightToLeft ? "chevron.forward" : "chevron.backward")
        }
        .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
        .foregroundStyle(palette.accent)
        .disabled(!enabled || page <= 0)
        .accessibilityLabel("이전 쪽")
        .accessibilityHint(Text("\(previousTargetPages)쪽으로 이동해요."))
    }

    private var nextIconButton: some View {
        Button {
            go(page + 1)
        } label: {
            Image(systemName: rightToLeft ? "chevron.backward" : "chevron.forward")
        }
        .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
        .foregroundStyle(palette.accent)
        .disabled(!enabled || page + 1 >= pageCount)
        .accessibilityLabel("다음 쪽")
        .accessibilityHint(Text("\(nextTargetPages)쪽으로 이동해요."))
    }

    private var previousTextButton: some View {
        Button {
            go(page - 1)
        } label: {
            navigationLabel("이전 쪽")
        }
        .disabled(!enabled || page <= 0)
        .accessibilityHint(Text("\(previousTargetPages)쪽으로 이동해요."))
    }

    private var nextTextButton: some View {
        Button {
            go(page + 1)
        } label: {
            navigationLabel("다음 쪽")
        }
        .disabled(!enabled || page + 1 >= pageCount)
        .accessibilityHint(Text("\(nextTargetPages)쪽으로 이동해요."))
    }

    private func navigationLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(
                minWidth: ReadingSpacing.minTouchTarget,
                maxWidth: .infinity,
                minHeight: ReadingSpacing.minTouchTarget
            )
            .contentShape(Rectangle())
    }
}

/// Bookmarks of one book, newest first; text and page viewers decide how a bookmark jumps.
@MainActor
struct BookmarkList: View {
    let library: LibrarySession
    let bookID: UUID
    let jump: (Bookmark) -> Void
    let remove: (UUID) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var bookmarks: [Bookmark] = []

    var body: some View {
        List {
            ForEach(bookmarks) { bookmark in
                Button {
                    jump(bookmark)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: ReadingSpacing.compact) {
                        Image(systemName: "bookmark.fill")
                            .font(.footnote)
                            .foregroundStyle(ReadingColor.accent)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                            Text(bookmark.previewText.isEmpty ? "책갈피" : bookmark.previewText)
                                .foregroundStyle(ReadingColor.text)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(bookmark.createdAt, format: .dateTime.year().month().day().hour().minute())
                                .font(.footnote)
                                .foregroundStyle(ReadingColor.muted)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .combine)
                }
                .accessibilityHint("책갈피 위치로 이동해요.")
            }
            .onDelete { indices in
                for index in indices { remove(bookmarks[index].id) }
            }
        }
        .overlay {
            if bookmarks.isEmpty {
                EmptyState(
                    title: "책갈피가 없어요",
                    message: "읽기 화면의 책갈피 추가 버튼으로 현재 위치를 저장하세요.",
                    systemImage: "bookmark"
                )
                .padding(ReadingSpacing.gutter)
                .allowsHitTesting(false)
            }
        }
        .readerBookmarks(library: library, bookID: bookID) { bookmarks = $0 }
    }
}

extension View {
    /// Publishes the book's saved bookmarks (newest first) whenever they change, for lists and quick navigation.
    @MainActor
    func readerBookmarks(
        library: LibrarySession, bookID: UUID, publish: @escaping ([Bookmark]) -> Void
    ) -> some View {
        background {
            if let context = library.bookmarkContext {
                BookmarkQueryReader(bookID: bookID, publish: publish)
                    .environment(\.modelContext, context)
                    .id(library.bookmarkGeneration)
            }
        }
    }
}

@MainActor
private struct BookmarkQueryReader: View {
    @Query private var records: [BookRecord]
    let bookID: UUID
    let publish: ([Bookmark]) -> Void

    init(bookID: UUID, publish: @escaping ([Bookmark]) -> Void) {
        _records = Query(filter: #Predicate<BookRecord> { $0.bookID == bookID })
        self.bookID = bookID
        self.publish = publish
    }

    var body: some View {
        let snapshots = (records.first?.bookmarks ?? []).map { $0.snapshot(bookID: bookID) }
            .sorted { $0.createdAt > $1.createdAt }
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: snapshots, initial: true) { _, values in publish(values) }
    }
}

extension View {
    /// Sheet chrome shared by the page viewers: a navigation stack with a bottom "완료" bar.
    func readerSheetChrome(done: @escaping () -> Void) -> some View {
        // Stacked below rather than a safe-area inset: an inset on a NavigationStack does not
        // reach the lists inside it, so their last rows came to rest under the bar.
        VStack(spacing: 0) {
            NavigationStack { self }
            VStack(spacing: 0) {
                Divider()
                Button(action: done) {
                    Text("완료")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(ReadingColor.accent)
                .padding(.horizontal, ReadingSpacing.gutter)
                .padding(.vertical, ReadingSpacing.tight)
            }
            .background(.bar)
        }
    }
}
