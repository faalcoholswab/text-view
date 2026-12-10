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
final class ReaderSaveWork {
    private let clock = ContinuousClock()
    private var task: Task<Void, Never>?

    var now: ContinuousClock.Instant { clock.now }
    var isForeground: Bool { UIApplication.shared.applicationState == .active }

    @discardableResult
    func apply<Position>(
        _ effects: [ReaderSaveLifecycle<Position>.Effect], library: LibrarySession, bookID: UUID,
        onEvent: @escaping @MainActor (ReaderSaveLifecycle<Position>.Event) -> Void,
        showNotice: () -> Void, reserveFinal: ((ReadingProgress?) -> Void)?
    ) -> Bool {
        var enqueued = false
        for effect in effects {
            switch effect {
            case let .enqueue(write):
                enqueued = true
                library.enqueueReaderProgress(write.progress) { onEvent(.writeFailed(write)) }
            case let .reserveFinal(known):
                reserveFinal?(known)
            case .assertBackground:
                library.assertBackgroundTime(for: bookID)
            case let .armTimer(deadline):
                armTimer(until: deadline) { onEvent(.timerFired) }
            case .cancelTimer:
                task?.cancel()
                task = nil
            case .showNotice:
                showNotice()
            }
        }
        return enqueued
    }

    private func armTimer(until deadline: ContinuousClock.Instant, fire: @escaping @MainActor () -> Void) {
        task?.cancel()
        task = Task { [clock] in
            do {
                try await clock.sleep(until: deadline, tolerance: .zero)
                try Task.checkCancellation()
                fire()
            } catch {}
        }
    }
}

@MainActor
struct ReaderSceneSaveModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @State private var saveScene = ReaderSaveSceneState()
    let flush: @MainActor () -> Void
    let onSceneChange: @MainActor (ScenePhase) -> Void
    let onWillResignActive: @MainActor () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: scenePhase) { _, phase in
                if saveScene.shouldFlush(phase == .active ? .sceneBecameActive : .sceneBecameInactive) {
                    flush()
                }
                onSceneChange(phase)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                if saveScene.shouldFlush(.willResignActive) { flush() }
                onWillResignActive()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                _ = saveScene.shouldFlush(.sceneBecameActive)
            }
    }
}

@MainActor
@Observable
final class PageReaderSession {
    private(set) var selection: ReadingSelection
    var notice: String?

    let library: LibrarySession
    private let saveWork = ReaderSaveWork()
    private enum ShownPosition: Equatable, Sendable {
        case unknown
        case page(ReaderPagePosition)
        case chapter(EPUBLocation)
    }

    @ObservationIgnored private var saveLifecycle = ReaderSaveLifecycle<ShownPosition>(shown: .unknown)
    @ObservationIgnored private var hasCurrentSnapshot = false
    @ObservationIgnored private var markedOpened = false
    @ObservationIgnored private var seededProgress = false
    var isActive: Bool { saveLifecycle.isOpen }

    init(selection: ReadingSelection, library: LibrarySession) {
        self.selection = selection
        self.library = library
    }

    var bookID: UUID { selection.id }
    var completedPage: Int? { shownPageIsComplete ? shownPage : nil }

    private var shownPage: Int? {
        if case let .page(page) = saveLifecycle.shown { return page.index }
        return nil
    }

    private var shownPageIsComplete: Bool {
        if case let .page(page) = saveLifecycle.shown { return page.isComplete }
        return false
    }

    private var shownLocation: EPUBLocation? {
        if case let .chapter(location) = saveLifecycle.shown { return location }
        return nil
    }

    func didShowEnd() {
        if isActive { library.readerDidShowEnd(for: bookID) }
    }

    func latestSelection() async throws -> ReadingSelection {
        if !hasCurrentSnapshot {
            let latest = try await library.readerSelection(selection.id, using: selection.fileAccess)
            try Task.checkCancellation()
            selection = latest
            hasCurrentSnapshot = true
        }
        return selection
    }

    func restoredPage(pageCount: Int) -> Int {
        guard pageCount > 0 else { return 0 }
        let page = min(max(selection.progress?.pageIndex ?? 0, 0), pageCount - 1)
        saveLifecycle.show(.page(ReaderPagePosition(index: page, isComplete: selection.progress?.fraction == 1)))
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

    func didConfirmDisplay(page: Int, pageCount: Int) {
        guard isActive, !seededProgress, selection.progress == nil, saveLifecycle.pending == nil,
              page == shownPage else { return }
        seededProgress = true
        scheduleSave(page: page, pageCount: pageCount, showsFinalPage: false)
    }

    func pageDidChange(_ page: Int, pageCount: Int, showsFinalPage: Bool = false) {
        guard isActive, pageCount > 0,
              page != shownPage || (showsFinalPage && !shownPageIsComplete) else { return }
        scheduleSave(page: page, pageCount: pageCount, showsFinalPage: showsFinalPage)
    }

    private func scheduleSave(page: Int, pageCount: Int, showsFinalPage: Bool) {
        guard pageCount > 0 else { return }
        let progress = ReadingProgress(
            bookID: selection.id, pageIndex: page, pageCount: pageCount, showsFinalPage: showsFinalPage
        )
        let position = ReaderPagePosition(progress)
        saveLifecycle.show(.page(ReaderPagePosition(index: page, isComplete: position.isComplete)))
        scheduleProgressFlush(for: progress, at: .page(position))
    }

    @discardableResult
    func flushProgress(background: Bool = true) -> Bool {
        handleSaveEvent(.flush(background: background))
    }

    @discardableResult
    private func handleSaveEvent(
        _ event: ReaderSaveLifecycle<ShownPosition>.Event, reserveFinal: ((ReadingProgress?) -> Void)? = nil
    ) -> Bool {
        let effects = saveLifecycle.handle(event)
        return saveWork.apply(
            effects, library: library, bookID: bookID,
            onEvent: { [weak self] event in self?.handleSaveEvent(event) },
            showNotice: { notice = String(localized: "읽던 위치를 저장하지 못했어요.") },
            reserveFinal: reserveFinal
        )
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
        handleSaveEvent(.close)
    }

    func restoredLocation(chapterCount: Int) -> EPUBLocation {
        let stored = selection.progress?.epubLocation ?? EPUBLocation(chapterIndex: 0, chapterProgress: 0)
        let location = stored.clamped(chapterCount: chapterCount)
        saveLifecycle.show(.chapter(location))
        return location
    }

    func didConfirmDisplay(location: EPUBLocation, chapterCount: Int) {
        guard isActive, !seededProgress, selection.progress == nil, saveLifecycle.pending == nil,
              location.packed == shownLocation?.packed else { return }
        seededProgress = true
        scheduleSave(ReadingProgress(bookID: selection.id, location: location, chapterCount: chapterCount))
    }

    func locationDidChange(_ location: EPUBLocation, chapterCount: Int) {
        guard isActive, chapterCount > 0, location.packed != shownLocation?.packed else { return }
        if let shownLocation, location.chapterIndex != shownLocation.chapterIndex {
            flushProgress()
        }
        saveLifecycle.show(.chapter(location))
        scheduleSave(ReadingProgress(bookID: selection.id, location: location, chapterCount: chapterCount))
    }

    // Reserve the final write before sampling so a reopen cannot overtake it.
    func closeChapterReader(finalLocation: Task<EPUBLocation?, Never>?, chapterCount: Int) {
        let bookID = selection.id
        let shown = shownLocation
        handleSaveEvent(.closeChapter(hasFinalSample: finalLocation != nil)) { known in
            self.library.enqueueFinalReaderProgress(for: bookID) {
                if let location = await finalLocation?.value, chapterCount > 0, location.packed != shown?.packed {
                    return ReadingProgress(bookID: bookID, location: location, chapterCount: chapterCount)
                }
                return known
            }
        }
    }

    private func scheduleSave(_ progress: ReadingProgress) {
        scheduleProgressFlush(for: progress, at: .chapter(progress.epubLocation))
    }

    private func scheduleProgressFlush(for progress: ReadingProgress, at position: ShownPosition) {
        let book = selection.book
        handleSaveEvent(.changed(
            progress, at: position, now: saveWork.now, isForeground: saveWork.isForeground,
            immediately: progress.isFinished(format: book.format, fileSize: book.fileSizeBytes)
        ))
    }

    func addBookmark(location: EPUBLocation, preview: String) {
        let bookmark = Bookmark(bookID: selection.id, location: location, previewText: preview)
        Task {
            do {
                try await library.write(refresh: .bookmarks) { try await $0.addBookmark(bookmark) }
                Self.announceBookmarkAdded()
            } catch { notice = String(localized: "책갈피를 저장하지 못했어요.") }
        }
    }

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

struct PageReaderSpan: Equatable {
    let first: Int
    let last: Int
    let pageCount: Int
}

extension ReaderJumpReturn where Location == Int {
    var pageHistoryLabels: [String] {
        history.map(ReaderScrubberLabel.page)
    }
}

extension ViewerSettings.Text {
    mutating func stepFontSize(_ amount: Double) {
        fontSize = min(max(fontSize + amount, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
    }
}

@MainActor
struct PageReaderControls: View {
    let page: Int
    let pageCount: Int
    let enabled: Bool
    let rightToLeft: Bool
    let palette: ReaderPalette
    let go: (Int) -> Void
    let step: (Int) -> Void
    let stepTarget: (Int) -> Int?
    var scrubbingChanged: (Bool) -> Void = { _ in }
    var span: ((Int) -> PageReaderSpan)? = nil
    var showsSlider = true
    var onTapPosition: (() -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var scrubbing = false
    @State private var scrubPage = 0.0

    private func pages(at position: Int) -> PageReaderSpan {
        span?(position) ?? PageReaderSpan(first: position, last: position, pageCount: pageCount)
    }

    private func positionText(_ position: Int) -> String {
        let covered = pages(at: position)
        let range = covered.first == covered.last ? "\(covered.first + 1)" : "\(covered.first + 1)–\(covered.last + 1)"
        return "\(range) / \(covered.pageCount)"
    }

    private var previousTarget: Int? { stepTarget(-1) }
    private var nextTarget: Int? { stepTarget(1) }

    private func targetPages(_ position: Int) -> String {
        let covered = pages(at: position)
        guard span != nil, covered.first != covered.last else { return "\(covered.first + 1)" }
        return "\(covered.first + 1)–\(covered.last + 1)"
    }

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
            positionSummary(shown: shown, percent: percent)
        }
    }

    private func accessibilityLayout(shown: Int, percent: String) -> some View {
        VStack(spacing: ReadingSpacing.compact) {
            positionSummary(shown: shown, percent: percent)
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
        ReaderScrubberBar(
            value: Binding(
                get: { scrubbing ? scrubPage : Double(page) },
                set: { value in
                    if scrubbing { scrubPage = value } else { go(Int(value.rounded())) }
                }
            ),
            range: 0...Double(pageCount - 1),
            accentColor: palette.accent, trackColor: palette.chromeBorder, hapticsEnabled: false,
            accessibilityStep: 1, barHeight: ReadingSpacing.minTouchTarget,
            previewDetail: { value in
                let covered = pages(at: Int(value.rounded()))
                return ReaderScrubberLabel.pages(covered.first + 1, through: covered.last + 1, total: covered.pageCount)
            },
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
        ReaderScrubberBar.positionReadout(
            onTapPosition: onTapPosition, hidesStaticLabel: showsSlider && pageCount > 1
        ) {
            Text(verbatim: "\(positionText(shown)) · \(percent)")
                .font(ReadingTypography.label.monospacedDigit())
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(Text("\(positionText(shown))쪽, \(percent)"))
        }
        .foregroundStyle(palette.secondary)
        .disabled(onTapPosition != nil && !enabled)
    }

    private var previousIconButton: some View {
        Button { step(-1) } label: {
            Image(systemName: rightToLeft ? "chevron.forward" : "chevron.backward")
        }
        .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
        .foregroundStyle(palette.accent)
        .disabled(!enabled || previousTarget == nil)
        .accessibilityLabel("이전 쪽")
        .accessibilityHint(stepHint(for: previousTarget))
    }

    private var nextIconButton: some View {
        Button { step(1) } label: {
            Image(systemName: rightToLeft ? "chevron.backward" : "chevron.forward")
        }
        .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
        .foregroundStyle(palette.accent)
        .disabled(!enabled || nextTarget == nil)
        .accessibilityLabel("다음 쪽")
        .accessibilityHint(stepHint(for: nextTarget))
    }

    private var previousTextButton: some View {
        Button { step(-1) } label: {
            navigationLabel("이전 쪽")
        }
        .disabled(!enabled || previousTarget == nil)
        .accessibilityHint(stepHint(for: previousTarget))
    }

    private var nextTextButton: some View {
        Button { step(1) } label: {
            navigationLabel("다음 쪽")
        }
        .disabled(!enabled || nextTarget == nil)
        .accessibilityHint(stepHint(for: nextTarget))
    }

    private func stepHint(for target: Int?) -> Text {
        guard let target else { return Text(verbatim: "") }
        return Text("\(targetPages(target))쪽으로 이동해요.")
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

@MainActor
struct BookmarkList: View {
    let library: LibrarySession
    let bookID: UUID
    let jump: (Bookmark) -> Void
    let remove: (UUID) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var bookmarks: [Bookmark] = []
    @State private var pendingDeleteBookmarkID: UUID?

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
                .swipeActions(allowsFullSwipe: false) {
                    Button("삭제") { pendingDeleteBookmarkID = bookmark.id }
                        .tint(.red)
                }
            }
        }
        .confirmationDialog("책갈피", isPresented: Binding(
            get: { pendingDeleteBookmarkID != nil },
            set: { if !$0 { pendingDeleteBookmarkID = nil } }
        ), titleVisibility: .visible, presenting: pendingDeleteBookmarkID) { id in
            Button("삭제", role: .destructive) {
                if bookmarks.contains(where: { $0.id == id }) { remove(id) }
            }
            Button("취소", role: .cancel) {}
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
    func readerSheetChrome(done: @escaping () -> Void) -> some View {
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
                .keyboardShortcut(.cancelAction)
                .foregroundStyle(ReadingColor.accent)
                .padding(.horizontal, ReadingSpacing.gutter)
                .padding(.vertical, ReadingSpacing.tight)
            }
            .background(.bar)
        }
    }
}
