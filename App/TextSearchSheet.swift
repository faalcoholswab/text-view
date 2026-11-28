import DesignSystem
import Foundation
import Observation
import SwiftUI
import TextEngine

struct ReaderSearchHit<Location: Sendable>: Identifiable, Sendable {
    let id: Int
    let location: Location
    let label: String
    let snippet: String
}

struct ReaderSearchResults<Location: Sendable>: Sendable {
    let hits: [ReaderSearchHit<Location>]
    let isTruncated: Bool
}

@MainActor
@Observable
final class ReaderSearchController<Location: Sendable> {
    typealias Search = @Sendable (String) async throws -> ReaderSearchResults<Location>

    enum State {
        case idle, searching, results(ReaderSearchResults<Location>), failed
    }

    private(set) var query = ""
    private(set) var state = State.idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var pending: Request?

    private struct Request {
        let term: String
        let search: Search
        let readyAt: ContinuousClock.Instant
    }

    func reset() {
        pending = nil
        task?.cancel()
        query = ""
        state = .idle
    }

    func update(_ input: String, search: @escaping Search) {
        guard input != query else { return }
        task?.cancel()
        query = input
        let term = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else {
            pending = nil
            state = .idle
            return
        }
        state = .searching
        pending = Request(term: term, search: search, readyAt: ContinuousClock().now.advanced(by: .milliseconds(250)))
        startPendingSearch()
    }

    private func startPendingSearch() {
        // Cancellation may not interrupt synchronous PDFKit extraction; retain the task until it exits.
        guard task == nil, let request = pending else { return }
        pending = nil
        task = Task { [weak self] in
            defer {
                self?.task = nil
                self?.startPendingSearch()
            }
            do {
                try await ContinuousClock().sleep(until: request.readyAt, tolerance: nil)
                try Task.checkCancellation()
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
    let limit: Int
    let search: ReaderSearchController<Location>.Search
    let pick: (Location) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            TextField("검색어", text: Binding(
                get: { controller.query },
                set: { controller.update($0, search: search) }
            ))
            .textFieldStyle(.roundedBorder)
            .submitLabel(.search)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .focused($fieldFocused)
            .onSubmit { fieldFocused = false }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            .padding(.horizontal, ReadingSpacing.item)
            .padding(.vertical, ReadingSpacing.tight)
            .accessibilityLabel("본문 검색어")
            .accessibilityHint("찾을 낱말을 입력하면 자동으로 검색해요.")
            Divider()
            results
        }
        .navigationTitle("본문 검색")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await Task.yield()
            if !Task.isCancelled { fieldFocused = true }
        }
        .onDisappear { controller.reset() }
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
            ProgressView("검색하는 중…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("본문을 검색하는 중이에요")
        case .results(let results):
            if results.hits.isEmpty {
                ContentUnavailableView(
                    "검색 결과가 없어요",
                    systemImage: "magnifyingglass",
                    description: Text("다른 검색어로 다시 찾아보세요.")
                )
            } else {
                if results.isTruncated {
                    Text("검색 결과가 많아 처음 \(limit)개만 표시해요.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, ReadingSpacing.item)
                        .padding(.vertical, ReadingSpacing.tight * 2)
                }
                List(results.hits) { hit in
                    Button {
                        controller.reset()
                        pick(hit.location)
                    } label: {
                        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                            Text(hit.label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(hit.snippet)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, minHeight: ReadingSpacing.minTouchTarget, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityHint("눌러서 해당 위치로 이동해요.")
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.interactively)
            }
        case .failed:
            ContentUnavailableView(
                "본문을 검색하지 못했어요",
                systemImage: "exclamationmark.magnifyingglass",
                description: Text("잠시 뒤 다시 시도해 주세요.")
            )
        }
    }
}

@MainActor
struct TextSearchSheet: View {
    let controller: ReaderSearchController<UInt64>
    let fileURL: URL
    let encoding: TextEncodingKind?
    let pick: (UInt64) -> Void

    var body: some View {
        let url = fileURL
        let encoding = encoding
        ReaderSearchSheet(controller: controller, limit: TextSearchEngine.defaultMaxResults) { query in
            let results = try await TextSearchEngine.search(fileURL: url, query: query, encodingOverride: encoding)
            return ReaderSearchResults(hits: results.matches.enumerated().map { index, match in
                ReaderSearchHit(id: index, location: match.byteOffset, label: String(localized: "\(match.lineNumber)번째 줄"), snippet: match.snippet)
            }, isTruncated: results.isTruncated)
        } pick: { pick($0) }
    }
}
