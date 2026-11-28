import Foundation
import Observation
import ReaderCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Keep `.item` available to providers that label their documents as generic data. These
/// declarations identify supported documents when the picker supplies a UTI but no extension.
enum BookDocumentTypes {
    private static let declaredExtensions = [
        "net.daringfireball.markdown": "md",
        "com.local.textview.fb2": "fb2",
        "org.openxmlformats.wordprocessingml.document": "docx",
        "com.local.textview.mobi": "mobi",
        "com.local.textview.azw3": "azw3",
        "com.local.textview.pdb": "pdb",
    ]

    static func preferredExtension(for type: UTType) -> String? {
        declaredExtensions[type.identifier]
    }
}

/// One document-picker request at a time.
///
/// The picker is presented with UIKit from the top-most view controller instead of being nested in
/// a SwiftUI `.sheet`. Nested, the picker dismisses the sheet's hosting controller itself, and with
/// `asCopy: true` (slow providers, LiveContainer's hooked picker) the delegate callback can arrive
/// after the sheet's `onDismiss`: the old flow then treated the pick as a cancel, deleted the copies
/// and added nothing, or lost the callback because the coordinator had already been released.
/// Here the delegate is owned by its session until the request is answered, and picked files are
/// secured in app storage inside the callback itself.
///
/// Every answer carries the ID of the request it belongs to. A pick that arrives after the request
/// already timed out is still delivered under its own ID, so the receiver can tell it from a newer
/// request instead of attaching it to whatever is pending at that moment.
@MainActor
@Observable
final class DocumentPickerPresentation {
    private(set) var requestID: UUID?
    private(set) var storageMode: BookStorageMode = .copied
    @ObservationIgnored fileprivate var shownRequest: UUID?

    var isActive: Bool { requestID != nil }

    /// Starts a request and returns its ID, or nil while another request is still active.
    @discardableResult
    func present(mode: BookStorageMode = .copied) -> UUID? {
        guard !isActive else { return nil }
        let request = UUID()
        storageMode = mode
        requestID = request
        return request
    }

    fileprivate func end(_ request: UUID) {
        guard requestID == request else { return }
        requestID = nil
    }
}

@MainActor
private final class DocumentPickerSession: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private enum Phase { case presenting, shown, timedOut, finished }

    /// UIKit holds the delegate weakly; a session stays here until no answer can arrive any more.
    private static var live: [UUID: DocumentPickerSession] = [:]

    private let request: UUID
    private weak var presentation: DocumentPickerPresentation?
    private let contentTypes: [UTType]
    private let allowsMultipleSelection: Bool
    private let storageMode: BookStorageMode
    private let presenter: @MainActor () -> UIViewController?
    private let onDeliver: (UUID, [DeliveredFile]) -> Void
    private let onCancel: (UUID) -> Void
    private var phase = Phase.presenting
    /// The last picker handed to UIKit; UIKit retains it only if it accepted the presentation.
    private weak var offered: UIDocumentPickerViewController?

    init(
        request: UUID, presentation: DocumentPickerPresentation, contentTypes: [UTType], allowsMultipleSelection: Bool,
        storageMode: BookStorageMode,
        presenter: @escaping @MainActor () -> UIViewController?,
        onDeliver: @escaping (UUID, [DeliveredFile]) -> Void, onCancel: @escaping (UUID) -> Void
    ) {
        self.request = request
        self.presentation = presentation
        self.contentTypes = contentTypes
        self.allowsMultipleSelection = allowsMultipleSelection
        self.storageMode = storageMode
        self.presenter = presenter
        self.onDeliver = onDeliver
        self.onCancel = onCancel
    }

    func start() {
        Self.live[request] = self
        // After SwiftUI finishes the current update pass.
        Task { await self.presentPicker() }
    }

    /// UIKit silently refuses `present` while another controller is presenting or dismissing, and
    /// a refused request would otherwise stay active forever (disabling import). So wait for the
    /// transition to end, confirm the picker really is on screen, retry a bounded number of times,
    /// then unwind this request as cancelled.
    private func presentPicker() async {
        for attempt in 0..<8 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(250)) }
            guard phase == .presenting else { return }
            if let offered, Self.isOnScreen(offered) {
                phase = .shown
                return
            }
            guard let host = presenter(), host.viewIfLoaded?.window != nil, host.transitionCoordinator == nil,
                  !host.isBeingPresented, !host.isBeingDismissed else { continue }
            // asCopy: the system hands over private temporary copies, which need no security scope
            // (LiveContainer forces this anyway and widens the types to item + folder).
            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: contentTypes, asCopy: storageMode == .copied
            )
            picker.allowsMultipleSelection = allowsMultipleSelection
            picker.shouldShowFileExtensions = true
            picker.delegate = self
            if picker.presentationController?.delegate == nil {
                picker.presentationController?.delegate = self
            }
            offered = picker
            host.present(picker, animated: true)
            // A refused presentation leaves `presentingViewController` nil; an accepted one sets it
            // at once, so a short poll confirms the outcome without relying on the completion.
            for _ in 0..<10 {
                guard phase == .presenting else { return }
                if Self.isOnScreen(picker) {
                    phase = .shown
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        guard phase == .presenting else { return }
        finish()
        onCancel(request)
    }

    private static func isOnScreen(_ picker: UIViewController) -> Bool {
        picker.presentingViewController != nil || picker.isBeingPresented
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard phase != .finished else {
            if storageMode == .copied { urls.forEach(FileImportService.discardPickerCopy) }
            return
        }
        let alreadyCancelled = phase == .timedOut
        phase = .finished
        // Secured now, before returning: the picker's temporary copies are not guaranteed to outlive
        // this callback, and LiveContainer redirects them into a folder it manages itself.
        let files = FileImportService.stageDeliveries(urls, origin: .picker, mode: storageMode)
        let request = self.request
        afterDismissal(of: controller) {
            self.finish()
            if !files.isEmpty {
                self.onDeliver(request, files)
            } else if !alreadyCancelled {
                self.onCancel(request)
            }
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        guard phase != .finished else { return }
        let alreadyCancelled = phase == .timedOut
        phase = .finished
        let request = self.request
        afterDismissal(of: controller) {
            self.finish()
            if !alreadyCancelled { self.onCancel(request) }
        }
    }

    /// Interactive or host-driven dismissal without any delegate callback must not leave the
    /// request active forever (that disables "파일 가져오기"). A late pick is still delivered, under
    /// this request's ID, for a bounded time.
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        Task {
            try? await Task.sleep(for: .seconds(2))
            guard self.phase == .shown || self.phase == .presenting else { return }
            self.phase = .timedOut
            self.presentation?.end(self.request)
            self.onCancel(self.request)
            try? await Task.sleep(for: .seconds(60))
            if self.phase == .timedOut { self.finish() }
        }
    }

    private func finish() {
        phase = .finished
        presentation?.end(request)
        Self.live[request] = nil
    }

    /// The picker dismisses itself around its callback; a reader or alert presented before it is
    /// gone would fail, so wait (bounded) until it has left the screen.
    private func afterDismissal(of controller: UIViewController, _ action: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            var attempts = 0
            while attempts < 40, controller.presentingViewController != nil || controller.isBeingDismissed {
                if attempts == 20, !controller.isBeingDismissed { controller.dismiss(animated: true) }
                attempts += 1
                try? await Task.sleep(for: .milliseconds(75))
            }
            action()
        }
    }
}

@MainActor
private final class DocumentPickerHostController: UIViewController {
    func show(
        _ request: UUID, presentation: DocumentPickerPresentation, contentTypes: [UTType],
        allowsMultipleSelection: Bool, onDeliver: @escaping (UUID, [DeliveredFile]) -> Void,
        onCancel: @escaping (UUID) -> Void
    ) {
        // Kept on the presentation so a recreated host never presents the same request twice.
        guard presentation.shownRequest != request else { return }
        presentation.shownRequest = request
        DocumentPickerSession(
            request: request, presentation: presentation, contentTypes: contentTypes,
            allowsMultipleSelection: allowsMultipleSelection, storageMode: presentation.storageMode,
            presenter: { [weak self] in self?.topPresenter() ?? DocumentPickerHostController.keyWindowTop() },
            onDeliver: onDeliver, onCancel: onCancel
        ).start()
    }

    /// The top-most presented controller, even one still being dismissed, so the session waits for
    /// that transition instead of presenting underneath or on top of it.
    private func topPresenter() -> UIViewController? {
        guard let root = viewIfLoaded?.window?.rootViewController else { return nil }
        return Self.top(from: root)
    }

    private static func keyWindowTop() -> UIViewController? {
        let root = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .rootViewController
        return root.map(top(from:))
    }

    private static func top(from root: UIViewController) -> UIViewController {
        var top = root
        while let next = top.presentedViewController {
            top = next
        }
        return top
    }
}

@MainActor
private struct DocumentPickerHost: UIViewControllerRepresentable {
    let presentation: DocumentPickerPresentation
    let request: UUID?
    let contentTypes: [UTType]
    let allowsMultipleSelection: Bool
    let onDeliver: (UUID, [DeliveredFile]) -> Void
    let onCancel: (UUID) -> Void

    func makeUIViewController(context: Context) -> DocumentPickerHostController {
        DocumentPickerHostController()
    }

    func updateUIViewController(_ host: DocumentPickerHostController, context: Context) {
        guard let request else { return }
        host.show(
            request, presentation: presentation, contentTypes: contentTypes,
            allowsMultipleSelection: allowsMultipleSelection, onDeliver: onDeliver, onCancel: onCancel
        )
    }
}

extension View {
    /// Picked files arrive secured in app storage, tagged with the request (from `present()`) they
    /// answer; a late answer may name a request that already ended. Pass each file to
    /// `FileImportService.importDelivered` or `discardDelivery`. `onCancel` gets the request ID too.
    @MainActor
    func documentPickerSheet(
        _ presentation: DocumentPickerPresentation, contentTypes: [UTType], allowsMultipleSelection: Bool,
        onDeliver: @escaping (UUID, [DeliveredFile]) -> Void, onCancel: @escaping (UUID) -> Void = { _ in }
    ) -> some View {
        background {
            DocumentPickerHost(
                presentation: presentation, request: presentation.requestID, contentTypes: contentTypes,
                allowsMultipleSelection: allowsMultipleSelection, onDeliver: onDeliver, onCancel: onCancel
            )
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
    }
}
