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
    /// The app default plus, while a book is open, its own layer.
    @ObservationIgnored private var resolution: ViewerSettingsResolution
    /// `resolution.effective`, kept because readers read it many times per frame.
    @ObservationIgnored private var effective: ViewerSettings
    @ObservationIgnored private var defaultsDirty = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Told after settings were written, so iCloud sync can compare them with its journal.
    @ObservationIgnored var onPersist: (() -> Void)?

    /// Saved per-scope layers by `ViewerSettingsScope.storageKey`; an empty layer means the book was
    /// switched to its own settings without changing any yet.
    @ObservationIgnored private var savedLayers: [String: ViewerSettingsOverride] = [:]
    /// Layers changed since the library store last committed them; also journaled in `defaults`
    /// (`pendingLayersKey`) so a change survives termination before its write commits.
    @ObservationIgnored private var pendingLayerKeys = Set<String>()
    /// Bumped on every change, so a write only clears the change it carried.
    @ObservationIgnored private var layerRevisions: [String: UInt64] = [:]
    @ObservationIgnored private var layerWriter: ((String, Data?) async throws -> Void)?
    @ObservationIgnored private var layerWrites: Task<Void, Never>?
    private static let pendingLayersKey = "textview.viewer-settings.pending-layers.v1"
    /// Per-book settings need the library store; they stay off until it opened.
    private(set) var layersAvailable = false
    /// The book whose reader is open, if any.
    private(set) var activeBookID: UUID?
    /// The open book's series, or without one its folder; nil when it has neither.
    private(set) var activeGroupScope: ViewerSettingsScope?

    /// Where edits of look and layout fields land for the open book.
    enum EditLevel: Int, Comparable {
        case allBooks, group, book

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

        init(_ scope: ViewerSettingsScope?) {
            switch scope {
            case nil: self = .allBooks
            case .series?, .folder?: self = .group
            case .book?: self = .book
            }
        }
    }

    /// What readers show: the app default with the open book's series (or folder) layer and its own
    /// layer applied. Edits of look and layout fields go to the narrowest of those layers (the app
    /// default when there is none); every other field goes to the app default. Assigning an equal
    /// value neither notifies nor writes.
    var value: ViewerSettings {
        get {
            access(keyPath: \.value)
            return effective
        }
        set {
            guard newValue != effective else { return }
            let previous = resolution
            resolution.apply(newValue)
            syncLayers(from: previous)
        }
    }

    /// The app default, as saved, backed up and synced, whatever book is open.
    var defaultValue: ViewerSettings {
        access(keyPath: \.value)
        return resolution.defaults
    }

    var activeEditLevel: EditLevel {
        access(keyPath: \.value)
        return EditLevel(resolution.editedScope)
    }

    /// The layer edits land in sets at least one field.
    var activeLevelHasChanges: Bool {
        access(keyPath: \.value)
        return resolution.layers.last.map { !$0.override.isEmpty } ?? false
    }

    /// The layers moving to `level` would remove, when that needs the user's choice: one sets
    /// fields, or it is the series or folder layer, which other books share. Nil otherwise.
    func wideningRemovals(to level: EditLevel) -> WideningRemovals? {
        let removed = resolution.layers.filter { EditLevel($0.scope) > level }
        let removals = WideningRemovals(
            book: removed.contains { EditLevel($0.scope) == .book },
            group: removed.contains { EditLevel($0.scope) == .group }
        )
        guard removals.group || removed.contains(where: { !$0.override.isEmpty }) else { return nil }
        return removals
    }

    /// Which of the open book's layers a widening removes.
    struct WideningRemovals: Equatable {
        let book: Bool
        /// The series or folder layer, shared with the other books in it.
        let group: Bool
    }

    var canKeepActiveBookSettings: Bool { layersAvailable && activeBookID != nil }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored: ViewerSettings
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(ViewerSettings.self, from: data) {
            stored = saved
        } else {
            stored = ViewerSettings()
        }
        resolution = ViewerSettingsResolution(defaults: stored)
        effective = stored
        // A pending change is written before the app can be suspended or terminated; a layer write
        // that failed (store locked or full) is tried again on activation and unlock.
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                     UIApplication.willTerminateNotification, UIApplication.didBecomeActiveNotification,
                     UIApplication.protectedDataDidBecomeAvailableNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flush() }
            })
        }
    }

    /// Writes a pending change now.
    func flush() {
        _ = flushSaving()
    }

    /// Replaces the app default; the open book's own settings stay.
    func applyRestored(_ restored: ViewerSettings) -> Bool {
        replaceDefaults(with: restored)
        return persist()
    }

    /// Applies settings fetched from iCloud. Written like a restore, but not reported through
    /// `onPersist`, so an inbound value is never queued back as a local edit.
    func applyCloudValue(_ cloud: ViewerSettings) -> Bool {
        replaceDefaults(with: cloud)
        return persist(notify: false)
    }

    /// A reading preset or a book's own settings can carry a font independently of the current selection.
    func clearRemovedFonts(_ names: Set<String>) -> Bool {
        func cleared(_ settings: ViewerSettings) -> ViewerSettings {
            var updated = settings
            if let name = updated.text.customFontName, names.contains(name) {
                updated.text.customFontName = nil
            }
            for index in updated.userPresets.indices {
                if let name = updated.userPresets[index].text.customFontName, names.contains(name) {
                    updated.userPresets[index].text.customFontName = nil
                }
            }
            return updated
        }
        let defaultsAfter = cleared(resolution.defaults)
        if defaultsAfter != resolution.defaults {
            resolution.defaults = defaultsAfter
            defaultsDirty = true
        }
        for (key, layer) in savedLayers {
            let shown = layer.applied(to: defaultsAfter)
            let fixed = cleared(shown)
            guard fixed != shown else { continue }
            savedLayers[key] = layer.merging(ViewerSettingsOverride(capturing: fixed, over: shown))
            markLayerPending(key)
        }
        rebuildLayers()
        return flushSaving()
    }

    // MARK: Per-book settings

    /// Supplies the saved layers once the library store opened (again after a restore or a
    /// reconcile that moved or removed layers), and where changes are written. Changes not yet
    /// committed, journaled or in memory, win over the store, after following `reconciled`.
    func attachLayers(
        _ saved: [String: Data], reconciled: ViewerSettingsLayerReconciliation,
        writer: @escaping (String, Data?) async throws -> Void
    ) {
        let decoder = JSONDecoder()
        let committed = saved.compactMapValues { try? decoder.decode(ViewerSettingsOverride.self, from: $0) }
        let journal = defaults.data(forKey: Self.pendingLayersKey)
            .flatMap { try? decoder.decode([String: ViewerSettingsOverride?].self, from: $0) } ?? [:]
        let changes = ViewerSettingsLayerChanges.uncommitted(journal: journal, inMemory: uncommittedLayers)
        for key in changes.keys where !pendingLayerKeys.contains(key) { markLayerPending(key) }
        let uncommitted = ViewerSettingsLayerChanges.merged(committed: [:], uncommitted: changes)
        // Only the uncommitted part follows the plan; the committed rows already did.
        let followed = ViewerSettingsLayerChanges.following(
            reconciled.plan, liveKeys: reconciled.liveKeys, layers: uncommitted, pending: Set(changes.keys)
        )
        applyFollowed(followed, from: Set(changes.keys))
        savedLayers = committed
        for key in pendingLayerKeys { savedLayers[key] = followed.layers[key] }
        layerWriter = writer
        layersAvailable = true
        rebuildLayers()
        persistLayers()
    }

    /// Applies a reconcile that moved and removed nothing to the uncommitted changes, so one for a
    /// scope no longer in use stops being retried.
    func follow(_ reconciled: ViewerSettingsLayerReconciliation) {
        let before = pendingLayerKeys
        let followed = ViewerSettingsLayerChanges.following(
            reconciled.plan, liveKeys: reconciled.liveKeys, layers: savedLayers, pending: before
        )
        guard followed.pending != before else { return }
        applyFollowed(followed, from: before)
        savedLayers = followed.layers
        rebuildLayers()
        writeLayerJournal()
    }

    /// Pending keys after `followed`: each key that took a change over is marked again, so a write
    /// already running for the old key cannot clear it.
    private func applyFollowed(
        _ followed: (layers: [String: ViewerSettingsOverride], pending: Set<String>), from before: Set<String>
    ) {
        pendingLayerKeys.subtract(before.subtracting(followed.pending))
        for key in followed.pending.subtracting(before) { markLayerPending(key) }
    }

    /// Layer changes the library store has not committed yet; a nil value is a removal. A backup lays
    /// these over the store's rows.
    var uncommittedLayers: [String: ViewerSettingsOverride?] {
        Dictionary(uniqueKeysWithValues: pendingLayerKeys.map { ($0, savedLayers[$0]) })
    }

    /// Deleted books lose their layers, in memory and (by a removal write) in the store.
    func forgetBooks(_ ids: Set<UUID>) {
        var changed = false
        for id in ids {
            let key = ViewerSettingsScope.book(id).storageKey
            guard savedLayers[key] != nil || pendingLayerKeys.contains(key) else { continue }
            savedLayers[key] = nil
            markLayerPending(key)
            changed = true
        }
        guard changed else { return }
        rebuildLayers()
        persistLayers()
    }

    /// A reader opened `book`; its series (or folder) layer and its own layer apply from now on.
    func beginReading(book: Book) {
        activeBookID = book.id
        activeGroupScope = ViewerSettingsScope.middle(seriesTitle: book.seriesTitle, folderID: book.folderID)
        rebuildLayers()
    }

    /// The reader of `bookID` closed; the app default applies again.
    func endReading(bookID: UUID) {
        guard activeBookID == bookID else { return }
        flush()
        activeBookID = nil
        activeGroupScope = nil
        rebuildLayers()
    }

    /// Makes `level` the one edits land in. Narrowing adds an empty layer; widening removes the
    /// narrower layers, moving their fields into the new level when `keepingChanges`. A series or
    /// folder layer is shared by every book in it.
    func setActiveEditLevel(_ level: EditLevel, keepingChanges: Bool) {
        guard layersAvailable, let id = activeBookID, level != activeEditLevel else { return }
        let group = activeGroupScope
        if level == .group && group == nil { return }
        let previous = resolution
        if level == .group, let group, !resolution.layers.contains(where: { $0.scope == group }) {
            resolution.layers.insert(.init(scope: group, override: ViewerSettingsOverride()), at: 0)
        }
        while let last = resolution.layers.last, EditLevel(last.scope) > level {
            resolution.removeEditedLayer(keepingChanges: keepingChanges)
        }
        if level == .book, !resolution.layers.contains(where: { $0.scope == .book(id) }) {
            resolution.layers.append(.init(scope: .book(id), override: ViewerSettingsOverride()))
        }
        syncLayers(from: previous)
    }

    /// The layer edits land in keeps existing but sets no field, so the layers below show again.
    func resetActiveLevel() {
        guard let last = resolution.layers.indices.last, !resolution.layers[last].override.isEmpty else { return }
        let previous = resolution
        resolution.layers[last].override = ViewerSettingsOverride()
        syncLayers(from: previous)
    }

    /// Makes what the open book shows the app default for every book.
    func saveActiveLevelAsDefaults() {
        guard resolution.editedScope != nil else { return }
        let previous = resolution
        resolution.promoteEditedLayerToDefaults()
        syncLayers(from: previous)
    }

    private func markLayerPending(_ key: String) {
        pendingLayerKeys.insert(key)
        layerRevisions[key, default: 0] &+= 1
    }

    /// The open book's layers, broadest first: its series or folder layer, then its own.
    private func rebuildLayers() {
        var layers: [ViewerSettingsResolution.Layer] = []
        if let id = activeBookID, layersAvailable {
            let scopes = (activeGroupScope.map { [$0] } ?? []) + [ViewerSettingsScope.book(id)]
            for scope in scopes {
                if let layer = savedLayers[scope.storageKey] { layers.append(.init(scope: scope, override: layer)) }
            }
        }
        resolution.layers = layers
        publishEffective()
    }

    /// Records what changed in `resolution` since `previous`: the default, and each added, changed
    /// or removed layer.
    private func syncLayers(from previous: ViewerSettingsResolution) {
        if resolution.defaults != previous.defaults { defaultsDirty = true }
        let before = Dictionary(previous.layers.map { ($0.scope.storageKey, $0.override) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(resolution.layers.map { ($0.scope.storageKey, $0.override) }, uniquingKeysWith: { first, _ in first })
        for key in before.keys where after[key] == nil {
            savedLayers[key] = nil
            markLayerPending(key)
        }
        for (key, layer) in after where before[key] != layer {
            savedLayers[key] = layer
            markLayerPending(key)
        }
        publishEffective()
        scheduleSave()
    }

    private func replaceDefaults(with settings: ViewerSettings) {
        persistLayers()
        saveTask?.cancel()
        saveTask = nil
        resolution.defaults = settings
        publishEffective()
    }

    /// Also notifies when only the scope changed, so scope controls refresh.
    private func publishEffective() {
        let shown = resolution.effective
        withMutation(keyPath: \.value) { effective = shown }
    }

    // MARK: Saving

    private func flushSaving() -> Bool {
        saveTask?.cancel()
        saveTask = nil
        persistLayers()
        return defaultsDirty ? persist() : true
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.saveDelay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.saveTask = nil
            self.persistLayers()
            if self.defaultsDirty { self.persist() }
        }
    }

    @discardableResult
    private func persist(notify: Bool = true) -> Bool {
        if let data = try? JSONEncoder().encode(resolution.defaults) {
            defaults.set(data, forKey: Self.key)
            defaultsDirty = false
            if notify { onPersist?() }
            return true
        }
        return false
    }

    /// Journals the pending layers now, then writes them to the library store under a background
    /// assertion; a missing layer removes the saved record. One drain runs at a time and picks up
    /// changes made while it runs.
    private func persistLayers() {
        guard layerWriter != nil, !pendingLayerKeys.isEmpty else { return }
        writeLayerJournal()
        guard layerWrites == nil else { return }
        let assertion = ReaderBackgroundSave()
        layerWrites = Task { [weak self] in
            await self?.drainLayerWrites()
            self?.layerWrites = nil
            assertion.end()
        }
    }

    /// Stops at the first failed write; what it did not commit stays pending and journaled.
    private func drainLayerWrites() async {
        let encoder = JSONEncoder()
        while let writer = layerWriter, !pendingLayerKeys.isEmpty {
            for key in pendingLayerKeys.sorted() {
                // A reconcile during an earlier write may have moved or dropped this change.
                guard pendingLayerKeys.contains(key) else { continue }
                let revision = layerRevisions[key]
                var data: Data?
                if let layer = savedLayers[key] {
                    guard let encoded = try? encoder.encode(layer) else {
                        writeLayerJournal()
                        return
                    }
                    data = encoded
                }
                do { try await writer(key, data) } catch {
                    // Drop the keys this pass already committed, or a replay would restore them over newer rows.
                    writeLayerJournal()
                    return
                }
                if layerRevisions[key] == revision { pendingLayerKeys.remove(key) }
            }
            writeLayerJournal()
        }
    }

    private func writeLayerJournal() {
        guard !pendingLayerKeys.isEmpty else {
            defaults.removeObject(forKey: Self.pendingLayersKey)
            return
        }
        if let data = try? JSONEncoder().encode(uncommittedLayers) {
            defaults.set(data, forKey: Self.pendingLayersKey)
        }
    }
}

/// Whether the system (not this app's own screen mode or a reader's colors) is in dark mode. Reading
/// it inside a view body redraws that view when the system switches.
@MainActor
@Observable
final class SystemAppearance {
    static let shared = SystemAppearance()

    private(set) var isDark: Bool
    @ObservationIgnored private var observedScenes = Set<ObjectIdentifier>()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        isDark = UITraitCollection.current.userInterfaceStyle == .dark
        for name in [UIScene.willConnectNotification, UIScene.didActivateNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        refresh()
    }

    /// Scene traits come from the system; window and view overrides (`preferredColorScheme`) don't reach them.
    private func refresh() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes where observedScenes.insert(ObjectIdentifier(scene)).inserted {
            scene.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (_: UIWindowScene, _: UITraitCollection) in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let dark = (scene?.traitCollection ?? UITraitCollection.current).userInterfaceStyle == .dark
        if dark != isDark { isDark = dark }
    }
}
