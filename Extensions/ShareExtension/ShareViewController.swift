import Foundation
import Observation
import ReaderCore
import SwiftUI
import UIKit

@MainActor
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let model = ShareScreenModel(context: extensionContext)
        let host = UIHostingController(rootView: ShareScreen(model: model))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
    }
}

@MainActor
@Observable
private final class ShareScreenModel {
    enum State {
        case ready, saving, finished(String)
    }

    private(set) var state: State = .ready
    private weak var context: NSExtensionContext?
    private let writer: ShareInboxWriter?
    private var retryProviders: [NSItemProvider] = []
    private var total = 0
    private var saved = 0
    private var permanentError: String?

    var canRetry: Bool { !retryProviders.isEmpty }

    init(context: NSExtensionContext?) {
        self.context = context
        writer = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: SharedEcosystemStore.appGroupIdentifier)
            .map { ShareInboxWriter(container: $0) }
        if writer == nil {
            state = .finished(String(localized: "공유 저장소를 열 수 없어요. 이 설치에서는 공유 확장을 사용할 수 없어요. Text View의 서재에서 ‘파일 가져오기’를 이용해 주세요."))
        }
    }

    func save() async {
        guard case .ready = state, let writer else { return }
        let inputs = (context?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        guard !inputs.isEmpty, inputs.count <= SharedInboxFormat.maximumItems else {
            state = .finished(String(localized: "공유할 파일이나 링크를 한 번에 8개까지 선택해 주세요."))
            return
        }
        total = inputs.count
        await stage(inputs, using: writer)
    }

    func retry() async {
        guard case .finished = state, canRetry, let writer else { return }
        await stage(retryProviders, using: writer)
    }

    private func stage(_ inputs: [NSItemProvider], using writer: ShareInboxWriter) async {
        state = .saving
        retryProviders = []
        var retryError: String?
        for provider in inputs {
            do {
                try await writer.stage(provider)
                saved += 1
            } catch {
                let message = (error as? ShareInboxWriter.Failure)?.message ?? String(localized: "공유 항목을 저장하지 못했어요.")
                if Self.isRetryable(error) {
                    retryProviders.append(provider)
                    if retryError == nil { retryError = message }
                } else if permanentError == nil {
                    permanentError = message
                }
            }
        }
        let firstError = retryError ?? permanentError
        let nextStep = String(localized: "Text View를 열면 서재에 추가돼요.")
        if saved == total {
            state = .finished(String(localized: "\(saved)개를 보냈어요. \(nextStep)"))
        } else if saved > 0 {
            state = .finished(String(localized: "\(saved)개를 보냈어요. \(nextStep)\n나머지 \(total - saved)개: \(firstError ?? "")"))
        } else {
            state = .finished(firstError ?? String(localized: "공유할 항목을 찾지 못했어요."))
        }
    }

    private static func isRetryable(_ error: Error) -> Bool {
        if let failure = error as? ShareInboxWriter.Failure {
            switch failure {
            case .fileTooLarge, .unsupported: return false
            case .inboxFull, .busy, .storage: return true
            }
        }
        if let code = (error as? CocoaError)?.code, code == .fileWriteOutOfSpace || code == .fileLocking {
            return true
        }
        let underlyingError = (error as NSError).userInfo[NSUnderlyingErrorKey]
        switch ((error as? POSIXError) ?? (underlyingError as? POSIXError))?.code {
        case .ENOSPC, .EDQUOT, .EBUSY, .EAGAIN, .EINTR, .EIO, .EMFILE, .ENFILE: return true
        default: return false
        }
    }

    func finish() { context?.completeRequest(returningItems: nil) }
}

private struct ShareScreen: View {
    let model: ShareScreenModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("Text View로 보내기", systemImage: "books.vertical")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                switch model.state {
                case .ready:
                    Text("선택한 책이나 웹 링크를 Text View의 서재로 보내요.")
                    Button("보내기") { Task { await model.save() } }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    Button("취소", role: .cancel) { model.finish() }
                        .controlSize(.large)
                case .saving:
                    ProgressView("공유 항목을 저장하고 있어요…")
                case let .finished(message):
                    Text(message).fixedSize(horizontal: false, vertical: true)
                    if model.canRetry {
                        Button("실패한 항목 다시 시도") { Task { await model.retry() } }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    }
                    Button("닫기") { model.finish() }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
    }
}
