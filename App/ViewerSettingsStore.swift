import Foundation
import Observation
import ReaderCore
import UIKit

@MainActor
@Observable
final class ViewerSettingsStore {
    private static let key = "textview.viewer-settings.v1"
    /// Steppers and sliders change settings many times a second; the encoded JSON is written once they settle.
    private static let saveDelay: Duration = .milliseconds(400)

    private let defaults: UserDefaults
    @ObservationIgnored private var storage: ViewerSettings
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Told after settings were written, so iCloud sync can compare them with its journal.
    @ObservationIgnored var onPersist: (() -> Void)?

    /// Assigning an equal value neither notifies observers nor schedules a write.
    var value: ViewerSettings {
        get {
            access(keyPath: \.value)
            return storage
        }
        set {
            guard newValue != storage else { return }
            withMutation(keyPath: \.value) { storage = newValue }
            scheduleSave()
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(ViewerSettings.self, from: data) {
            storage = saved
        } else {
            storage = ViewerSettings()
        }
        // A pending change is written before the app can be suspended or terminated.
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                     UIApplication.willTerminateNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flush() }
            })
        }
    }

    /// Writes a pending change now.
    func flush() {
        _ = flushSaving()
    }

    func applyRestored(_ restored: ViewerSettings) -> Bool {
        saveTask?.cancel()
        saveTask = nil
        if restored != storage {
            withMutation(keyPath: \.value) { storage = restored }
        }
        return persist()
    }

    /// Applies settings fetched from iCloud. Written like a restore, but not reported through
    /// `onPersist`, so an inbound value is never queued back as a local edit.
    func applyCloudValue(_ cloud: ViewerSettings) -> Bool {
        saveTask?.cancel()
        saveTask = nil
        if cloud != storage {
            withMutation(keyPath: \.value) { storage = cloud }
        }
        return persist(notify: false)
    }

    /// A reading preset can carry a font independently of the current selection.
    func clearRemovedFonts(_ names: Set<String>) -> Bool {
        var updated = value
        if let name = updated.text.customFontName, names.contains(name) {
            updated.text.customFontName = nil
        }
        for index in updated.userPresets.indices {
            if let name = updated.userPresets[index].text.customFontName, names.contains(name) {
                updated.userPresets[index].text.customFontName = nil
            }
        }
        guard updated != value else { return flushSaving() }
        value = updated
        return flushSaving()
    }

    private func flushSaving() -> Bool {
        guard let saveTask else { return true }
        saveTask.cancel()
        self.saveTask = nil
        return persist()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.saveDelay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.saveTask = nil
            self.persist()
        }
    }

    @discardableResult
    private func persist(notify: Bool = true) -> Bool {
        if let data = try? JSONEncoder().encode(storage) {
            defaults.set(data, forKey: Self.key)
            if notify { onPersist?() }
            return true
        }
        return false
    }
}
