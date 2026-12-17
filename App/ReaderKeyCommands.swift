import ReaderCore
import SwiftUI
import UIKit

extension View {
    @MainActor
    func readerKeyCommands(
        enabled: Bool, focusRevision: Int, direction: ComicReadingDirection = .leftToRight,
        turn: @escaping (Int) -> Bool
    ) -> some View {
        modifier(ReaderKeyCommands(
            enabled: enabled, focusRevision: focusRevision, direction: direction, turn: turn
        ))
    }

    @MainActor
    func readerKeyboardShortcuts(_ shortcuts: ReaderKeyboardShortcuts, avoidsKeyboard: Bool = true) -> some View {
        ReaderShortcutHost(content: self, shortcuts: shortcuts, avoidsKeyboard: avoidsKeyboard)
            .ignoresSafeArea()
    }
}

@MainActor
struct ReaderKeyboardShortcuts {
    var openSearch: (() -> Void)? = nil
    var toggleBookmark: (() -> Void)? = nil
    var openNavigation: (() -> Void)? = nil
    var increaseFont: (() -> Void)? = nil
    var decreaseFont: (() -> Void)? = nil
    var resetFont: (() -> Void)? = nil
    var dismissOverlay: (() -> Void)? = nil

    private typealias Binding = (
        input: String, modifiers: UIKeyModifierFlags, handler: KeyPath<ReaderKeyboardShortcuts, (() -> Void)?>
    )

    private static let bindings: [Binding] = [
        ("f", .command, \.openSearch), ("b", .command, \.toggleBookmark), ("l", .command, \.openNavigation),
        ("=", .command, \.increaseFont), ("+", [.command, .shift], \.increaseFont),
        ("-", .command, \.decreaseFont), ("0", .command, \.resetFont),
        (UIKeyCommand.inputEscape, [], \.dismissOverlay)
    ]

    func commands(action: Selector, textInputActive: Bool) -> [UIKeyCommand] {
        Self.bindings.compactMap { binding in
            guard self[keyPath: binding.handler] != nil,
                  !textInputActive || binding.input == UIKeyCommand.inputEscape else { return nil }
            let command = UIKeyCommand(input: binding.input, modifierFlags: binding.modifiers, action: action)
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }

    func handler(for command: UIKeyCommand) -> (() -> Void)? {
        guard let binding = Self.bindings.first(where: {
            $0.input == command.input && $0.modifiers == command.modifierFlags
        }) else { return nil }
        return self[keyPath: binding.handler]
    }
}

@MainActor
private struct ReaderShortcutHost<Content: View>: UIViewControllerRepresentable {
    let content: Content
    let shortcuts: ReaderKeyboardShortcuts
    let avoidsKeyboard: Bool
    @Environment(\.scenePhase) private var scenePhase

    func makeUIViewController(context: Context) -> ReaderShortcutController {
        let controller = ReaderShortcutController(rootView: AnyView(content.environment(\.self, context.environment)))
        controller.view.backgroundColor = .clear
        controller.safeAreaRegions = safeAreaRegions
        controller.shortcuts = scenePhase == .active ? shortcuts : .init()
        return controller
    }

    func updateUIViewController(_ controller: ReaderShortcutController, context: Context) {
        controller.rootView = AnyView(content.environment(\.self, context.environment))
        if controller.safeAreaRegions != safeAreaRegions { controller.safeAreaRegions = safeAreaRegions }
        controller.shortcuts = scenePhase == .active ? shortcuts : .init()
    }

    private var safeAreaRegions: SafeAreaRegions { avoidsKeyboard ? .all : .container }
}

@MainActor
private final class ReaderShortcutController: UIHostingController<AnyView> {
    var shortcuts = ReaderKeyboardShortcuts()

    override var keyCommands: [UIKeyCommand]? {
        shortcuts.commands(action: #selector(performReaderShortcut(_:)), textInputActive: textInputActive)
            + (super.keyCommands ?? [])
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        guard action == #selector(performReaderShortcut(_:)) else {
            return super.canPerformAction(action, withSender: sender)
        }
        guard let command = sender as? UIKeyCommand else { return false }
        return handler(for: command) != nil
    }

    @objc private func performReaderShortcut(_ command: UIKeyCommand) {
        guard let handler = handler(for: command) else { return }
        handler()
        ReadingInteractionObserver.noteKeyboardInteraction(in: viewIfLoaded?.window)
    }

    private func handler(for command: UIKeyCommand) -> (() -> Void)? {
        guard command.input == UIKeyCommand.inputEscape || !textInputActive else { return nil }
        return shortcuts.handler(for: command)
    }

    private var textInputActive: Bool {
        viewIfLoaded?.window?.readerFirstResponder?.isReaderTextInput == true
    }
}

@MainActor
final class ReaderNativeKeyFocus {
    weak var surface: UIView?

    var ownsKeys: Bool { surface?.readerFirstResponder != nil }
}

@MainActor
struct ReaderNativePageKeys {
    let enabled: () -> Bool
    let canTurn: (Int) -> Bool
    let turn: (Int) -> Bool
    var rightToLeft: () -> Bool = { false }
    private let focusOwner = FocusOwner()

    private final class FocusOwner {
        weak var view: UIView?
    }

    private static let bindings: [(input: String, modifiers: UIKeyModifierFlags, step: Int)] = [
        (UIKeyCommand.inputLeftArrow, [], -1), (UIKeyCommand.inputRightArrow, [], 1),
        (UIKeyCommand.inputPageUp, [], -1), (UIKeyCommand.inputPageDown, [], 1),
        (" ", [], 1), (" ", .shift, -1)
    ]

    func ownsInput(in view: UIView) -> Bool {
        guard enabled(), let responder = view.readerFirstResponder,
              !responder.isReaderTextInput, !(responder is UIKeyInput) else { return false }
        focusOwner.view = view
        return true
    }

    func commands(action: Selector) -> [UIKeyCommand] {
        Self.bindings.filter { canTurn(effectiveStep(input: $0.input, step: $0.step)) }.map { binding in
            let command = UIKeyCommand(input: binding.input, modifierFlags: binding.modifiers, action: action)
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }

    func allows(_ sender: Any?) -> Bool {
        guard let command = sender as? UIKeyCommand else { return true }
        return step(for: command).map(canTurn) ?? false
    }

    func perform(_ command: UIKeyCommand) {
        if let step = step(for: command), turn(step) {
            ReadingInteractionObserver.noteKeyboardInteraction(in: focusOwner.view?.window)
        }
    }

    private func step(for command: UIKeyCommand) -> Int? {
        guard let binding = Self.bindings.first(where: {
            command.input == $0.input && command.modifierFlags == $0.modifiers
        }) else { return nil }
        return effectiveStep(input: binding.input, step: binding.step)
    }

    private func effectiveStep(input: String, step: Int) -> Int {
        let isArrow = input == UIKeyCommand.inputLeftArrow || input == UIKeyCommand.inputRightArrow
        return isArrow && rightToLeft() ? -step : step
    }
}

private extension UIView {
    var isReaderTextInput: Bool {
        if self is UITextField || self is UISearchBar { return true }
        if let textView = self as? UITextView, textView.isEditable { return true }
        return superview?.isReaderTextInput ?? false
    }

    var readerFirstResponder: UIView? {
        for child in subviews {
            if let responder = child.readerFirstResponder { return responder }
        }
        return isFirstResponder ? self : nil
    }
}

@MainActor
private struct ReaderKeyCommands: ViewModifier {
    let enabled: Bool
    let focusRevision: Int
    let direction: ComicReadingDirection
    let turn: (Int) -> Bool

    @Environment(\.scenePhase) private var scenePhase
    @Environment(ReadingStatsStore.self) private var readingStats: ReadingStatsStore?
    @FocusState private var readerFocused: Bool

    private struct FocusRequest: Equatable {
        let enabled: Bool
        let revision: Int
    }

    func body(content: Content) -> some View {
        content
            .focusable(enabled)
            .focused($readerFocused)
            .focusEffectDisabled()
            .onKeyPress(
                keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .pageUp, .pageDown, .space],
                phases: .down
            ) { press in
                guard enabled, readerFocused, scenePhase == .active, let step = step(for: press) else {
                    return .ignored
                }
                guard turn(step) else { return .ignored }
                readingStats?.noteInteraction()
                return .handled
            }
            .task(id: FocusRequest(enabled: enabled, revision: focusRevision)) {
                await Task.yield()
                if !Task.isCancelled { readerFocused = enabled }
            }
    }

    private func step(for press: KeyPress) -> Int? {
        guard press.modifiers.intersection([.command, .control, .option]).isEmpty else { return nil }
        if press.key == .space { return press.modifiers.contains(.shift) ? -1 : 1 }
        guard !press.modifiers.contains(.shift) else { return nil }
        switch press.key {
        case .pageUp: return -1
        case .pageDown: return 1
        case .leftArrow where direction != .vertical: return direction == .rightToLeft ? 1 : -1
        case .rightArrow where direction != .vertical: return direction == .rightToLeft ? -1 : 1
        case .upArrow where direction == .vertical: return -1
        case .downArrow where direction == .vertical: return 1
        default: return nil
        }
    }
}
