import CoreML
import Foundation
import Observation
import UniformTypeIdentifiers
import Vision

enum OnDemandMLModelKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case panelSegmentation, superResolution

    var id: String { rawValue }

    var title: String {
        switch self {
        case .panelSegmentation: return String(localized: "만화 컷 감지")
        case .superResolution: return String(localized: "만화 AI 선명화")
        }
    }

    var importHint: String {
        switch self {
        case .panelSegmentation:
            return String(localized: "사각형 감지로 컷을 두 개 이상 찾지 못한 쪽에만 써요. 컷 상자(물체 감지)나 컷 마스크(세그멘테이션)를 내는 이미지 입력 모델이 필요해요.")
        case .superResolution:
            return String(localized: "이미지를 받아 정수 배율(2×, 4× 등)로 키운 이미지를 내는 모델이 필요해요. 쪽을 타일로 나눠 돌린 뒤 이음새 없이 합쳐요.")
        }
    }
}

struct OnDemandMLModel: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let kind: OnDemandMLModelKind
    var displayName: String
    let byteCount: Int64
    let importedAt: Date
    var inputName: String?
    var outputName: String?
    var tileWidth: Int?
    var tileHeight: Int?
    var scale: Int?
}

enum OnDemandMLModelError: LocalizedError {
    case unsupportedFile, storageUnavailable, compileFailed, needsImageInput, invalidSuperResolution
    case deleteFailed, manifestWriteFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedFile: return String(localized: "Core ML 모델(.mlmodel, .mlpackage, .mlmodelc)만 가져올 수 있어요.")
        case .storageUnavailable: return String(localized: "모델을 저장할 공간을 준비하지 못했어요. 저장 공간을 확인해 주세요.")
        case .compileFailed: return String(localized: "모델을 이 기기에서 쓸 수 있게 변환하지 못했어요. 파일이 손상되었거나 지원하지 않는 형식이에요.")
        case .needsImageInput: return String(localized: "이미지를 입력으로 받는 모델이 아니에요.")
        case .invalidSuperResolution: return String(localized: "선명화 모델은 고정 크기 이미지를 받아 정수 배율로 키운 이미지를 내야 해요.")
        case .deleteFailed: return String(localized: "삭제하지 못했어요. 다시 시도해 주세요.")
        case .manifestWriteFailed: return String(localized: "저장하지 못했어요. 다시 시도해 주세요.")
        }
    }
}

final class LoadedMLModel: @unchecked Sendable {
    let info: OnDemandMLModel
    private let model: MLModel
    private let lock = NSLock()

    init(info: OnDemandMLModel, model: MLModel) {
        self.info = info
        self.model = model
    }

    nonisolated static func load(_ info: OnDemandMLModel, at url: URL) async throws -> LoadedMLModel {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let model = try await MLModel.load(contentsOf: url, configuration: configuration)
        return LoadedMLModel(info: info, model: model)
    }

    func withExclusiveModel<T>(_ body: (MLModel) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(model)
    }
}

@MainActor
@Observable
final class OnDemandMLModelStore {
    static let shared = OnDemandMLModelStore()

    static let importTypes: [UTType] = {
        var types = ["mlmodel", "mlpackage", "mlmodelc"].compactMap { UTType(filenameExtension: $0) }
        types += [.package, .folder, .item]
        var seen = Set<String>()
        return types.filter { seen.insert($0.identifier).inserted }
    }()

    private(set) var models: [OnDemandMLModel] = []
    private(set) var importingKind: OnDemandMLModelKind?
    var lastError: String?
    @ObservationIgnored private var manifestLoaded = false

    private init() {
        _ = loadManifestIfNeeded()
    }

    var totalBytes: Int64 { models.reduce(0) { $0 + $1.byteCount } }

    func installed(_ kind: OnDemandMLModelKind) -> OnDemandMLModel? {
        models.filter { $0.kind == kind }.max { $0.importedAt < $1.importedAt }
    }

    func hasModel(_ kind: OnDemandMLModelKind) -> Bool { installed(kind) != nil }

    func loadedModel(_ kind: OnDemandMLModelKind) async -> LoadedMLModel? {
        guard let info = installed(kind), let url = try? Self.compiledURL(for: info.id) else { return nil }
        return try? await OnDemandMLModelLoader.shared.model(for: info, at: url)
    }

    func importModel(from url: URL, kind: OnDemandMLModelKind) async {
        guard importingKind == nil, loadManifestIfNeeded() else { return }
        importingKind = kind
        lastError = nil
        defer { importingKind = nil }
        do {
            let model = try await Self.install(from: url, kind: kind)
            let updated = models + [model]
            do {
                try Self.writeManifest(updated)
            } catch {
                try? Self.removeModelDirectory(for: model.id)
                throw error
            }
            models = updated
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? OnDemandMLModelError.compileFailed.errorDescription
        }
    }

    func delete(_ model: OnDemandMLModel) {
        guard loadManifestIfNeeded(), models.contains(where: { $0.id == model.id }) else { return }
        let directory: URL
        let staged: URL?
        do {
            directory = try Self.modelDirectory(for: model.id)
            staged = try Self.stageModelRemoval(from: directory, id: model.id)
        } catch {
            lastError = OnDemandMLModelError.deleteFailed.errorDescription
            return
        }
        let updated = models.filter { $0.id != model.id }
        do {
            try Self.writeManifest(updated)
            models = updated
            lastError = nil
            Task { await OnDemandMLModelLoader.shared.evict(model.id) }
            if let staged { try? FileManager.default.removeItem(at: staged) }
        } catch {
            if let staged { try? FileManager.default.moveItem(at: staged, to: directory) }
            lastError = error.localizedDescription
        }
    }

    private func loadManifestIfNeeded() -> Bool {
        guard !manifestLoaded else { return true }
        do {
            models = try Self.readManifest()
            manifestLoaded = true
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    nonisolated static func rootDirectory() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        var directory = support.appendingPathComponent("MLModels", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return directory
    }

    private nonisolated static func modelDirectory(for id: UUID) throws -> URL {
        try rootDirectory().appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private nonisolated static func stageModelRemoval(from directory: URL, id: UUID) throws -> URL? {
        guard try LibraryPaths.itemExists(directory) else { return nil }
        let staged = directory.deletingLastPathComponent()
            .appendingPathComponent(".\(id.uuidString).deleting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.moveItem(at: directory, to: staged)
        return staged
    }

    private nonisolated static func removeModelDirectory(for id: UUID) throws {
        let directory = try modelDirectory(for: id)
        do {
            try FileManager.default.removeItem(at: directory)
        } catch let error as NSError where isMissingFile(error) {
            if try LibraryPaths.itemExists(directory) { throw error }
        }
    }

    nonisolated static func compiledURL(for id: UUID) throws -> URL {
        try modelDirectory(for: id).appendingPathComponent("Model.mlmodelc", isDirectory: true)
    }

    private nonisolated static func manifestURL() throws -> URL {
        try rootDirectory().appendingPathComponent("models.json")
    }

    private nonisolated static func readManifest() throws -> [OnDemandMLModel] {
        let url = try manifestURL()
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as NSError where isMissingFile(error) {
            return []
        }
        let models: [OnDemandMLModel]
        do {
            models = try JSONDecoder().decode([OnDemandMLModel].self, from: data)
        } catch is DecodingError {
            try quarantineCorruptManifest(at: url)
            return []
        }
        return try models.filter { model in
            try LibraryPaths.itemExists(compiledURL(for: model.id))
        }
    }

    private nonisolated static func quarantineCorruptManifest(at url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let backup = directory.appendingPathComponent("models.json.corrupt")
        let staged = directory.appendingPathComponent("models.json.corrupt-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: url, to: staged)
        _ = try? FileManager.default.replaceItemAt(backup, withItemAt: staged)
    }

    private nonisolated static func isMissingFile(_ error: NSError) -> Bool {
        LibraryPaths.isMissing(error) ||
            (error.domain == NSPOSIXErrorDomain && error.code == Int(POSIXErrorCode.ENOENT.rawValue))
    }

    private nonisolated static func writeManifest(_ models: [OnDemandMLModel]) throws {
        do {
            try JSONEncoder().encode(models).write(to: manifestURL(), options: .atomic)
        } catch {
            throw OnDemandMLModelError.manifestWriteFailed
        }
    }

    private nonisolated static func install(from source: URL, kind: OnDemandMLModelKind) async throws -> OnDemandMLModel {
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        let fileExtension = source.pathExtension.lowercased()
        guard ["mlmodel", "mlpackage", "mlmodelc"].contains(fileExtension) else { throw OnDemandMLModelError.unsupportedFile }
        let id = UUID()
        let files = FileManager.default
        let directory: URL
        do {
            directory = try modelDirectory(for: id)
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw OnDemandMLModelError.storageUnavailable
        }
        do {
            let destination = try compiledURL(for: id)
            if fileExtension == "mlmodelc" {
                try files.copyItem(at: source, to: destination)
            } else {
                // Compile from a private copy: the picked file's access ends when this returns.
                let staged = directory.appendingPathComponent("Source.\(fileExtension)")
                try files.copyItem(at: source, to: staged)
                defer { try? files.removeItem(at: staged) }
                let compiled: URL
                do { compiled = try await MLModel.compileModel(at: staged) } catch { throw OnDemandMLModelError.compileFailed }
                try files.moveItem(at: compiled, to: destination)
            }
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .all
            let model: MLModel
            do { model = try await MLModel.load(contentsOf: destination, configuration: configuration) } catch {
                throw OnDemandMLModelError.compileFailed
            }
            var info = OnDemandMLModel(
                id: id, kind: kind, displayName: source.deletingPathExtension().lastPathComponent,
                byteCount: directorySize(destination), importedAt: Date()
            )
            try describe(model, kind: kind, into: &info)
            return info
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }
    }

    private nonisolated static func describe(_ model: MLModel, kind: OnDemandMLModelKind, into info: inout OnDemandMLModel) throws {
        let description = model.modelDescription
        let imageInputs = description.inputDescriptionsByName.filter { $0.value.type == .image }
        guard let input = imageInputs.min(by: { $0.key < $1.key }) else { throw OnDemandMLModelError.needsImageInput }
        if kind == .panelSegmentation {
            let hasSpatialOutput = description.outputDescriptionsByName.values.contains {
                $0.type == .image || $0.type == .multiArray
            }
            guard hasSpatialOutput else { throw OnDemandMLModelError.compileFailed }
            do { _ = try VNCoreMLModel(for: model) } catch { throw OnDemandMLModelError.compileFailed }
            return
        }
        guard imageInputs.count == 1, description.inputDescriptionsByName.count == 1,
              let inputConstraint = input.value.imageConstraint,
              let output = description.outputDescriptionsByName.filter({ $0.value.type == .image }).min(by: { $0.key < $1.key }),
              let outputConstraint = output.value.imageConstraint,
              inputConstraint.pixelsWide >= 32, inputConstraint.pixelsHigh >= 32,
              outputConstraint.pixelsWide % inputConstraint.pixelsWide == 0,
              outputConstraint.pixelsHigh % inputConstraint.pixelsHigh == 0 else {
            throw OnDemandMLModelError.invalidSuperResolution
        }
        let scale = outputConstraint.pixelsWide / inputConstraint.pixelsWide
        guard scale >= 2, scale <= 8, outputConstraint.pixelsHigh / inputConstraint.pixelsHigh == scale else {
            throw OnDemandMLModelError.invalidSuperResolution
        }
        info.inputName = input.key
        info.outputName = output.key
        info.tileWidth = inputConstraint.pixelsWide
        info.tileHeight = inputConstraint.pixelsHigh
        info.scale = scale
    }

    nonisolated static func directorySize(_ url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}

actor OnDemandMLModelLoader {
    static let shared = OnDemandMLModelLoader()

    private var loaded: [OnDemandMLModelKind: LoadedMLModel] = [:]
    private var evictionGeneration: UInt64 = 0

    func model(for info: OnDemandMLModel, at url: URL) async throws -> LoadedMLModel {
        if let cached = loaded[info.kind], cached.info.id == info.id { return cached }
        let generation = evictionGeneration
        let result = try await LoadedMLModel.load(info, at: url)
        if evictionGeneration == generation {
            loaded[info.kind] = result
        }
        return result
    }

    func evict(_ id: UUID) {
        evictionGeneration &+= 1
        loaded = loaded.filter { $0.value.info.id != id }
    }

    func evictAll() {
        evictionGeneration &+= 1
        loaded.removeAll()
    }
}
