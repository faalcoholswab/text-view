import Foundation
import ImageIO
import ReaderCore
import RemoteKit
import UIKit

@MainActor
final class RemoteThumbnailLoader {
    private static let loads = RemoteWorkLimiter(limit: 4)
    private static let maxBytes = 2 * 1024 * 1024
    private let cache = NSCache<NSString, UIImage>()
    private struct Pending {
        let token: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<UIImage?, Never>]
    }
    private var pending: [String: Pending] = [:]

    init() {
        cache.countLimit = 96
        cache.totalCostLimit = 8 * 1024 * 1024
    }

    func image(for item: RemoteItem, server: RemoteServer, library: any RemoteLibrary,
               allowsExternalCovers: Bool) async -> UIImage? {
        guard !Task.isCancelled, item.id.serverID == server.id, let url = item.thumbnailURL else { return nil }
        let key = [server.id.uuidString, server.endpoint.absoluteString, server.credentialID?.uuidString ?? "",
                   url.absoluteString, String(allowsExternalCovers)].joined(separator: "\n")
        if let image = cache.object(forKey: key as NSString) { return image }
        let waiter = UUID()
        let image: UIImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else if let cached = cache.object(forKey: key as NSString) {
                    continuation.resume(returning: cached)
                } else if pending[key] != nil {
                    pending[key]?.waiters[waiter] = continuation
                } else {
                    let token = UUID()
                    let task = Task {
                        let decoded = await Self.fetch(item, server: server, library: library,
                                                       allowsExternalCovers: allowsExternalCovers)
                        finish(key, token: token, decoded: decoded)
                    }
                    pending[key] = Pending(token: token, task: task, waiters: [waiter: continuation])
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(key, waiter: waiter) }
        }
        return Task.isCancelled ? nil : image
    }

    private func finish(_ key: String, token: UUID, decoded: CGImage?) {
        guard let load = pending[key], load.token == token else { return }
        pending[key] = nil
        let image = decoded.map { UIImage(cgImage: $0) }
        if let decoded, let image {
            cache.setObject(image, forKey: key as NSString, cost: decoded.bytesPerRow * decoded.height)
        }
        for waiter in load.waiters.values { waiter.resume(returning: image) }
    }

    private func cancel(_ key: String, waiter: UUID) {
        guard var load = pending[key], let waiting = load.waiters.removeValue(forKey: waiter) else { return }
        if load.waiters.isEmpty {
            pending[key] = nil
            load.task.cancel()
        } else {
            pending[key] = load
        }
        waiting.resume(returning: nil)
    }

    private static func fetch(_ item: RemoteItem, server: RemoteServer, library: any RemoteLibrary,
                              allowsExternalCovers: Bool) async -> CGImage? {
        do {
            let permit = try await Self.loads.acquire()
            defer { withExtendedLifetime(permit) {} }
            try Task.checkCancellation()
            let data: Data
            switch server.kind {
            case .opds:
                guard let client = library as? OPDSClient else { return nil }
                data = try await client.thumbnail(
                    for: item, on: server, maxBytes: Self.maxBytes, allowsExternalCovers: allowsExternalCovers
                )
            case .komga:
                guard let client = library as? KomgaClient else { return nil }
                data = try await client.thumbnail(for: item, on: server, maxBytes: Self.maxBytes)
            case .kavita:
                guard let client = library as? KavitaClient else { return nil }
                data = try await client.thumbnail(for: item, on: server, maxBytes: Self.maxBytes)
            case .webDAV, .smb:
                return nil
            }
            try Task.checkCancellation()
            let worker = Task.detached(priority: .utility) {
                Task.isCancelled ? nil : Self.downsample(data)
            }
            return await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
        } catch {
            return nil
        }
    }

    private nonisolated static func downsample(_ data: Data) -> CGImage? {
        autoreleasepool {
            let maxPixels = 180
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
                  CGImageSourceGetCount(source) > 0,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
                  let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
                  width > 0, height > 0, width <= 8192, height <= 8192,
                  width * height <= 12_000_000, !Task.isCancelled else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  image.width <= maxPixels, image.height <= maxPixels else { return nil }
            return image
        }
    }
}
