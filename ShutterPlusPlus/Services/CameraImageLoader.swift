import Foundation
import ImageIO
import SwiftUI
import UIKit

enum ImageSizeBucket: Int, Hashable, Sendable {
    case gridCompact = 260
    case gridStandard = 360
    case preview = 1800

    var maxPixelSize: CGFloat { CGFloat(rawValue) }
}

/// Session-isolated, bounded-concurrency, size-bucketed image loader tuned for embedded camera HTTP servers.
final class CameraImageLoader: @unchecked Sendable {
    static let shared = CameraImageLoader()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 450
        c.totalCostLimit = 90 * 1024 * 1024
        return c
    }()

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 3
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        config.waitsForConnectivity = false
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    private let gate = ConcurrencyGate(limit: 3)
    private let registry = ImageTaskRegistry()

    func cachedImage(for url: URL, bucket: ImageSizeBucket) -> UIImage? {
        cache.object(forKey: cacheKey(url: url, bucket: bucket))
    }

    func resetForNewSession() async {
        await registry.resetGeneration()
        cache.removeAllObjects()
    }

    func setPaused(_ paused: Bool) async {
        await gate.setPaused(paused)
    }

    func image(for url: URL, bucket: ImageSizeBucket) async -> UIImage? {
        let keyString = cacheKeyString(url: url, bucket: bucket)
        if let hit = cache.object(forKey: keyString as NSString) {
            return hit
        }

        let gen = await registry.currentGeneration()
        let requestKey = ImageRequestKey(generation: gen, url: url, bucket: bucket)
        let subscriberID = UUID()

        let producer = await registry.subscribe(key: requestKey, subscriberID: subscriberID) { [weak self] in
            guard let self else { return nil }
            return await self.gate.withPermit {
                if Task.isCancelled { return nil }

                var request = URLRequest(url: url)
                request.timeoutInterval = 10

                do {
                    let (data, response) = try await self.session.data(for: request)
                    guard let http = response as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode),
                          !Task.isCancelled else {
                        return nil
                    }

                    let decoded = Self.decodeImage(data: data, maxPixelSize: bucket.maxPixelSize)
                    guard let decoded, await self.registry.isCurrent(generation: gen) else {
                        return nil
                    }

                    let cost = Int(decoded.size.width * decoded.size.height * decoded.scale * decoded.scale * 4)
                    self.cache.setObject(decoded, forKey: keyString as NSString, cost: cost)
                    return decoded
                } catch {
                    return nil
                }
            }
        }

        return await withTaskCancellationHandler {
            let value = await producer.value
            await registry.unsubscribe(key: requestKey, subscriberID: subscriberID)
            return value
        } onCancel: {
            Task {
                await registry.unsubscribe(key: requestKey, subscriberID: subscriberID)
            }
        }
    }

    private func cacheKey(url: URL, bucket: ImageSizeBucket) -> NSString {
        cacheKeyString(url: url, bucket: bucket) as NSString
    }

    private func cacheKeyString(url: URL, bucket: ImageSizeBucket) -> String {
        "\(url.absoluteString)@\(bucket.rawValue)"
    }

    private static func decodeImage(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return UIImage(cgImage: cgImage)
            }
        }
        guard let image = UIImage(data: data) else { return nil }
        return image.preparingForDisplay() ?? image
    }
}

private struct ImageRequestKey: Hashable, Sendable {
    let generation: Int
    let url: URL
    let bucket: ImageSizeBucket
}

private actor ImageTaskRegistry {
    private struct Entry {
        let token: UUID
        let task: Task<UIImage?, Never>
        var subscribers: Set<UUID>
    }

    private var generation = 0
    private var entries: [ImageRequestKey: Entry] = [:]

    func currentGeneration() -> Int {
        generation
    }

    func isCurrent(generation g: Int) -> Bool {
        generation == g
    }

    func resetGeneration() {
        generation += 1
        for entry in entries.values {
            entry.task.cancel()
        }
        entries.removeAll()
    }

    func subscribe(
        key: ImageRequestKey,
        subscriberID: UUID,
        create: @escaping @Sendable () async -> UIImage?
    ) -> Task<UIImage?, Never> {
        if var existing = entries[key], !existing.task.isCancelled {
            existing.subscribers.insert(subscriberID)
            entries[key] = existing
            return existing.task
        }

        let token = UUID()
        let task = Task {
            let result = await create()
            self.finish(key: key, token: token)
            return result
        }
        entries[key] = Entry(token: token, task: task, subscribers: [subscriberID])
        return task
    }

    func unsubscribe(key: ImageRequestKey, subscriberID: UUID) {
        guard var entry = entries[key] else { return }
        entry.subscribers.remove(subscriberID)
        if entry.subscribers.isEmpty {
            entry.task.cancel()
            entries.removeValue(forKey: key)
        } else {
            entries[key] = entry
        }
    }

    private func finish(key: ImageRequestKey, token: UUID) {
        if entries[key]?.token == token {
            entries.removeValue(forKey: key)
        }
    }
}

private actor ConcurrencyGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let limit: Int
    private var active = 0
    private var isPaused = false
    private var waiters: [Waiter] = []

    init(limit: Int) {
        self.limit = limit
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
        if !paused {
            drain()
        }
    }

    func withPermit<T: Sendable>(_ work: @Sendable () async -> T?) async -> T? {
        guard await acquire() else { return nil }
        defer { release() }
        return await work()
    }

    private func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if !isPaused && active < limit {
            active += 1
            return true
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else if !isPaused && active < limit {
                    active += 1
                    continuation.resume(returning: true)
                } else {
                    waiters.append(Waiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = waiters.remove(at: idx)
        removed.continuation.resume(returning: false)
    }

    private func release() {
        active = max(0, active - 1)
        drain()
    }

    private func drain() {
        while !isPaused && active < limit && !waiters.isEmpty {
            active += 1
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
        }
    }
}
