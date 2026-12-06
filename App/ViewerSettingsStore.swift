import Foundation
import Observation
import ReaderCore
import UIKit

@MainActor
@Observable
final class ViewerSettingsStore {
    private static let key = "textview.viewer-settings.v1"
    private static let saveDelay: Duration = .milliseconds(400)

    private let defaults: UserDefaults
    @ObservationIgnored private var resolution: ViewerSettingsResolution
    @ObservationIgnored private var effective: ViewerSettings
    @ObservationIgnored private var defaultsDirty = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored var onPersist: (() -> Void)?

    @ObservationIgnored private var savedLayers: [String: ViewerSettingsOverride] = [:]
    @ObservationIgnored private var pendingLayerKeys = Set<String>()
    @ObservationIgnored private var layerRevisions: [String: UInt64] = [:]
    @ObservationIgnored private var layerWriter: ((String, Data?) async throws -> Void)?
    @ObservationIgnored private var layerWrites: Task<Void, Never>?
    private static let pendingLayersKey = "textview.viewer-settings.pending-layers.v1"
    private(set) var layersAvailable = false
    private(set) var activeBookID: UUID?
    private(set) var activeGroupScope: ViewerSettingsScope?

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

    var defaultValue: ViewerSettings {
        access(keyPath: \.value)
        return resolution.defaults
    }

    var activeEditLevel: EditLevel {
        access(keyPath: \.value)
        return EditLevel(resolution.editedScope)
    }

    var activeLevelHasChanges: Bool {
        access(keyPath: \.value)
        return resolution.layers.last.map { !$0.override.isEmpty } ?? false
    }

    func wideningRemovals(to level: EditLevel) -> WideningRemovals? {
        let removed = resolution.layers.filter { EditLevel($0.scope) > level }
        let removals = WideningRemovals(
            book: removed.contains { EditLevel($0.scope) == .book },
            group: removed.contains { EditLevel($0.scope) == .group }
        )
        guard removals.group || removed.contains(where: { !$0.override.isEmpty }) else { return nil }
        return removals
    }

    struct WideningRemovals: Equatable {
        let book: Bool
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
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                     UIApplication.willTerminateNotification, UIApplication.didBecomeActiveNotification,
                     UIApplication.protectedDataDidBecomeAvailableNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flush() }
            })
        }
    }

    func flush() {
        _ = flushSaving()
    }

    func applyRestored(_ restored: ViewerSettings) -> Bool {
        replaceDefaults(with: restored)
        return persist()
    }

    func applyCloudValue(_ cloud: ViewerSettings) -> Bool {
        replaceDefaults(with: cloud)
        return persist(notify: false)
    }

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

    // A write already in flight must not clear edits moved by reconciliation.
    private func applyFollowed(
        _ followed: (layers: [String: ViewerSettingsOverride], pending: Set<String>), from before: Set<String>
    ) {
        pendingLayerKeys.subtract(before.subtracting(followed.pending))
        for key in followed.pending.subtracting(before) { markLayerPending(key) }
    }

    var uncommittedLayers: [String: ViewerSettingsOverride?] {
        Dictionary(uniqueKeysWithValues: pendingLayerKeys.map { ($0, savedLayers[$0]) })
    }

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

    func beginReading(book: Book) {
        activeBookID = book.id
        activeGroupScope = ViewerSettingsScope.middle(seriesTitle: book.seriesTitle, folderID: book.folderID)
        rebuildLayers()
    }

    func endReading(bookID: UUID) {
        guard activeBookID == bookID else { return }
        flush()
        activeBookID = nil
        activeGroupScope = nil
        rebuildLayers()
    }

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

    func resetActiveLevel() {
        guard let last = resolution.layers.indices.last, !resolution.layers[last].override.isEmpty else { return }
        let previous = resolution
        resolution.layers[last].override = ViewerSettingsOverride()
        syncLayers(from: previous)
    }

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

    private func publishEffective() {
        let shown = resolution.effective
        withMutation(keyPath: \.value) { effective = shown }
    }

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

    private func drainLayerWrites() async {
        let encoder = JSONEncoder()
        while let writer = layerWriter, !pendingLayerKeys.isEmpty {
            for key in pendingLayerKeys.sorted() {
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

    // Window and view `preferredColorScheme` overrides do not reach scene traits.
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
