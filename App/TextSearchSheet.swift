import DesignSystem
import Foundation
import Observation
import SwiftUI
import TextEngine
import UIKit

struct ReaderSearchHit<Location: Sendable>: Identifiable, Sendable {
    let id: Int
    let location: Location
    let label: String
    let snippet: SearchExcerpt
}

@MainActor
struct SearchExcerptText: View {
    let excerpt: SearchExcerpt
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Text(styled)
            .foregroundStyle(ReadingColor.text)
            .multilineTextAlignment(.leading)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var styled: AttributedString {
        var match = AttributedString(excerpt.match)
        match.font = ReadingTypography.body.bold()
        match.foregroundColor = ReadingColor.accent
        match.backgroundColor = ReadingColor.accent.opacity(0.16)
        return AttributedString(excerpt.before) + match + AttributedString(excerpt.after)
    }
}

struct ReaderSearchResults<Location: Sendable>: Sendable {
    let hits: [ReaderSearchHit<Location>]
    let isTruncated: Bool
}

enum ReaderSelectionSearch {
    static func query(from selection: String) -> String? {
        let term = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(term.count), !term.contains(where: \.isNewline) else { return nil }
        return term
    }
}

enum ReaderSearchTiming {
    // Allow a little more composing time for single characters and very broad searches.
    static func delay(for term: String) -> Duration {
        term.prefix(2).count > 1 ? .milliseconds(130) : .milliseconds(210)
    }
}

@MainActor
@Observable
final class ReaderSearchController<Location: Sendable> {
    typealias Search = @Sendable (String) async throws -> ReaderSearchResults<Location>

    enum State {
        case idle, searching, results(ReaderSearchResults<Location>), failed
    }

    var isTruncated: Bool {
        if case let .results(results) = state { return results.isTruncated }
        return false
    }

    private(set) var query = ""
    // The text field keeps spaces for editing. Selection, highlights and
    // navigation follow the term that actually produced the results.
    private(set) var term = ""
    private(set) var state = State.idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var pending: Request?
    @ObservationIgnored private var waitingForInput = false

    private struct Request {
        let term: String
        let search: Search
        let readyAt: ContinuousClock.Instant
    }

    func reset() {
        pending = nil
        task?.cancel()
        query = ""
        term = ""
        state = .idle
    }

    func update(_ input: String, immediately: Bool = false, search: @escaping Search) {
        let term = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.utf8.elementsEqual(input.utf8) { query = input }
        if term == self.term {
            switch state {
            case .failed: break
            case .searching where immediately && (pending != nil || waitingForInput): break
            default: return
            }
        } else {
            self.term = term
        }
        task?.cancel()
        guard !term.isEmpty else {
            pending = nil
            state = .idle
            return
        }
        state = .searching
        let delay = immediately ? Duration.zero : ReaderSearchTiming.delay(for: term)
        pending = Request(term: term, search: search, readyAt: ContinuousClock().now.advanced(by: delay))
        startPendingSearch()
    }

    private func startPendingSearch() {
        guard task == nil, let request = pending else { return }
        pending = nil
        waitingForInput = true
        task = Task { [weak self] in
            defer {
                self?.waitingForInput = false
                self?.task = nil
                self?.startPendingSearch()
            }
            do {
                let clock = ContinuousClock()
                if clock.now < request.readyAt { try await clock.sleep(until: request.readyAt, tolerance: nil) }
                try Task.checkCancellation()
                self?.waitingForInput = false
                let results = try await request.search(request.term)
                try Task.checkCancellation()
                self?.state = .results(results)
            } catch {
                guard !Task.isCancelled else { return }
                self?.state = .failed
            }
        }
    }
}

@MainActor
struct ReaderSearchSheet<Location: Sendable>: View {
    let controller: ReaderSearchController<Location>
    var keepResultsOnSelect = false
    var onSelectMatchIndex: ((Int) -> Void)? = nil
    var selectedIndex: Int? = nil
    var documentPages: String? = nil
    var recordsHistory = false
    var initialQuery: String? = nil
    var pageLabel: ((Location) -> String?)? = nil
    let search: ReaderSearchController<Location>.Search
    let pick: (Location) -> Void
    @ObservedObject private var history = ReaderSearchHistoryStore.shared
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: ReadingSpacing.compact) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("검색어", text: Binding(
                    get: { controller.query },
                    set: { controller.update($0, search: search) }
                ))
                .textFieldStyle(.plain)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($fieldFocused)
                .onSubmit {
                    if recordsHistory { history.record(controller.query) }
                    controller.update(controller.query, immediately: true, search: search)
                    fieldFocused = false
                }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .accessibilityLabel("본문 검색어")
                .accessibilityHint("찾을 낱말을 입력하면 자동으로 검색해요.")
                if !controller.query.isEmpty {
                    Button {
                        controller.reset()
                        fieldFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: ReadingSpacing.minTouchTarget, height: ReadingSpacing.minTouchTarget)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("검색어 지우기")
                }
            }
            .padding(.leading, ReadingSpacing.item)
            .padding(.trailing, controller.query.isEmpty ? ReadingSpacing.item : 0)
            .background(Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(fieldFocused ? 0.6 : 0), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, ReadingSpacing.gutter)
            .padding(.vertical, ReadingSpacing.compact)
            if recordsHistory && controller.query.isEmpty && !history.entries.isEmpty {
                ReaderSearchHistoryChips(
                    entries: history.entries,
                    onSelect: { query in
                        history.record(query)
                        controller.update(query, immediately: true, search: search)
                        fieldFocused = false
                    },
                    onRemove: history.remove,
                    onClear: history.clear
                )
                .padding(.horizontal, ReadingSpacing.item)
                .padding(.bottom, ReadingSpacing.tight)
            }
            Divider()
            results
        }
        .navigationTitle("본문 검색")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if let initialQuery {
                if recordsHistory { history.record(initialQuery) }
                controller.update(initialQuery, immediately: true, search: search)
                return
            }
            await Task.yield()
            if !Task.isCancelled && controller.query.isEmpty { fieldFocused = true }
        }
        .onDisappear {
            if !keepResultsOnSelect { controller.reset() }
            else if case .searching = controller.state { controller.reset() }
        }
    }

    @ViewBuilder
    private var results: some View {
        switch controller.state {
        case .idle:
            ContentUnavailableView(
                "검색어를 입력해 주세요",
                systemImage: "magnifyingglass",
                description: Text("본문에서 찾을 낱말을 입력하면 결과가 표시돼요.")
            )
        case .searching:
            summary(count: nil, truncated: false)
            Spacer(minLength: 0)
        case .results(let results):
            summary(count: results.hits.count, truncated: results.isTruncated)
            if results.hits.isEmpty {
                ContentUnavailableView(
                    "검색 결과가 없어요",
                    systemImage: "magnifyingglass",
                    description: Text("다른 검색어로 다시 찾아보세요.")
                )
            } else {
                ScrollViewReader { proxy in
                    List(results.hits.indices, id: \.self) { index in
                        resultRow(results.hits[index], at: index)
                    }
                    .listStyle(.plain)
                    .scrollDismissesKeyboard(.interactively)
                    .onAppear {
                        if let selectedIndex, results.hits.indices.contains(selectedIndex) {
                            proxy.scrollTo(selectedIndex, anchor: .center)
                        }
                    }
                }
            }
        case .failed:
            ReaderSearchFailureView {
                controller.update(controller.query, immediately: true, search: search)
            }
        }
    }

    private func summary(count: Int?, truncated: Bool) -> some View {
        ReaderSearchSummary(count: count, truncated: truncated, documentPages: documentPages)
            .padding(.horizontal, ReadingSpacing.gutter)
            .padding(.vertical, ReadingSpacing.compact)
    }

    private func resultRow(_ hit: ReaderSearchHit<Location>, at index: Int) -> some View {
        let selected = selectedIndex == index
        let labels = [pageLabel?(hit.location), hit.label].compactMap { $0 }
        return Button {
            if recordsHistory { history.record(controller.query) }
            onSelectMatchIndex?(index)
            if !keepResultsOnSelect { controller.reset() }
            pick(hit.location)
        } label: {
            ReaderSearchResultLabel(location: labels.joined(separator: " · "), excerpt: hit.snippet, selected: selected)
                .padding(.horizontal, ReadingSpacing.gutter)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint("눌러서 해당 위치로 이동해요.")
        .listRowBackground(selected ? Color.accentColor.opacity(0.08) : Color.clear)
        .listRowInsets(EdgeInsets(top: ReadingSpacing.item, leading: 0, bottom: ReadingSpacing.item, trailing: 0))
    }
}

@MainActor
struct ReaderSearchFailureView: View {
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("본문을 검색하지 못했어요", systemImage: "exclamationmark.magnifyingglass")
        } description: {
            Text("잠시 뒤 다시 시도해 주세요.")
        } actions: {
            Button(action: retry) {
                Text("다시 시도")
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
            .buttonStyle(.borderedProminent)
        }
    }
}

@MainActor
struct TextSearchSheet: View {
    let controller: ReaderSearchController<Range<UInt64>>
    let fileURL: URL
    let encoding: TextEncodingKind?
    var keepResultsOnSelect = false
    var onSelectMatchIndex: ((Int) -> Void)? = nil
    var selectedIndex: Int? = nil
    var documentPages: String? = nil
    var recordsHistory = true
    var initialQuery: String? = nil
    var pageLabel: ((UInt64) -> String?)? = nil
    let pick: (UInt64) -> Void
    @State private var session = TextSearchSession()

    var body: some View {
        let reusable = recordsHistory ? session : nil
        let url = fileURL
        let encoding = encoding
        let limit = TextSearchEngine.defaultMaxResults
        ReaderSearchSheet(
            controller: controller,
            keepResultsOnSelect: keepResultsOnSelect, onSelectMatchIndex: onSelectMatchIndex,
            selectedIndex: selectedIndex, documentPages: documentPages,
            recordsHistory: recordsHistory, initialQuery: initialQuery, pageLabel: { pageLabel?($0.lowerBound) }
        ) { query in
            // A capped scan can stop before trailing non-matching text. Only an
            // additional hit proves there are more than 500 results to show.
            let results: TextSearchResult
            if let reusable {
                results = try await reusable.search(fileURL: url, query: query, encodingOverride: encoding, maxResults: limit + 1)
            } else {
                results = try await TextSearchEngine.search(
                    fileURL: url, query: query, encodingOverride: encoding, maxResults: limit + 1
                )
            }
            return ReaderSearchResults(hits: results.matches.prefix(limit).enumerated().map { index, match in
                ReaderSearchHit(id: index, location: match.byteRange, label: String(localized: "\(match.lineNumber)번째 줄"),
                                snippet: SearchExcerpt(match.snippet, match: match.matchRange))
            }, isTruncated: results.matches.count > limit)
        } pick: { pick($0.lowerBound) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            Task { await reusable?.clear() }
        }
        .onDisappear { Task { await reusable?.clear() } }
    }
}
