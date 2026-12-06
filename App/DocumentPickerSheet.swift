import Foundation
import Observation
import ReaderCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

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

// A nested picker can dismiss its SwiftUI host before a slow provider or LiveContainer delivers `asCopy`.
@MainActor
@Observable
final class DocumentPickerPresentation {
    private(set) var requestID: UUID?
    private(set) var storageMode: BookStorageMode = .copied
    @ObservationIgnored fileprivate var shownRequest: UUID?

    var isActive: Bool { requestID != nil }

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

    // UIKit holds the delegate weakly even while a provider callback is pending.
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
        Task { await self.presentPicker() }
    }

    // UIKit can silently refuse `present` during another presentation or dismissal.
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
        guard presentation.shownRequest != request else { return }
        presentation.shownRequest = request
        DocumentPickerSession(
            request: request, presentation: presentation, contentTypes: contentTypes,
            allowsMultipleSelection: allowsMultipleSelection, storageMode: presentation.storageMode,
            presenter: { [weak self] in self?.topPresenter() ?? DocumentPickerHostController.keyWindowTop() },
            onDeliver: onDeliver, onCancel: onCancel
        ).start()
    }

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
