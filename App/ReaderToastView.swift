import Combine
import DesignSystem
import Foundation
import SwiftUI
import UIKit

@MainActor
final class ReaderToastController: ObservableObject {
    struct Toast {
        let message: String
        let systemImage: String?
    }

    @Published private(set) var toast: Toast?
    private var hideTask: Task<Void, Never>?

    func show(_ message: String, systemImage: String? = nil, duration: TimeInterval = 1.6) {
        hideTask?.cancel()
        toast = Toast(message: message, systemImage: systemImage)
        UIAccessibility.post(notification: .announcement, argument: message)
        let delay = duration.isFinite && duration >= 0 && duration < Double(Int64.max) ? duration : 1.6
        hideTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}

@MainActor
struct ReaderToastOverlay: View {
    @ObservedObject var controller: ReaderToastController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            if let toast = controller.toast {
                HStack(spacing: ReadingSpacing.compact) {
                    if let image = toast.systemImage { Image(systemName: image) }
                    Text(verbatim: toast.message)
                        .multilineTextAlignment(.center)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, ReadingSpacing.gutter)
                .padding(.vertical, ReadingSpacing.item)
                .background(.regularMaterial, in: Capsule())
                .padding(ReadingSpacing.gutter)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: controller.toast != nil)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
