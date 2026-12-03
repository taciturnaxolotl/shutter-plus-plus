import CryptoKit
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

    private let gate = ConcurrencyGate(limit: 3, throttledLimit: 1)
    private let registry = ImageTaskRegistry()
    private let disk = ThumbnailDiskCache()

    func cachedImage(for url: URL, bucket: ImageSizeBucket) -> UIImage? {
        cache.object(forKey: cacheKey(url: url, bucket: bucket))
    }

    /// `diskScope` namespaces persisted thumbnails per camera so file names can't collide across bodies.
    func resetForNewSession(diskScope: String? = nil) async {
        await registry.resetGeneration()
        cache.removeAllObjects()
        await disk.setScope(diskScope)
    }

    /// While a transfer runs, thumbnails still load but one at a time so full-size downloads keep the bandwidth.
    func setThrottled(_ throttled: Bool) async {
        await gate.setThrottled(throttled)
    }

    /// Pass `diskKey` (a stable per-photo identifier) to persist the fetched bytes across sessions.
    func image(for url: URL, bucket: ImageSizeBucket, diskKey: String? = nil) async -> UIImage? {
        let keyString = cacheKeyString(url: url, bucket: bucket)
        if let hit = cache.object(forKey: keyString as NSString) {
            return hit
        }

        if let diskKey, let data = await disk.data(for: diskKey),
           let decoded = Self.decodeImage(data: data, maxPixelSize: bucket.maxPixelSize) {
            store(decoded, key: keyString)
            return decoded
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

                    if let diskKey {
                        await self.disk.store(data, for: diskKey)
                    }
                    self.store(decoded, key: keyString)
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

    private func store(_ image: UIImage, key: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        cache.setObject(image, forKey: key as NSString, cost: cost)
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

/// Raw thumbnail bytes in Caches, so reconnecting to a slow camera doesn't refetch every tile.
private actor ThumbnailDiskCache {
    private static let byteLimit = 200 * 1024 * 1024

    private let directory: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = caches.appendingPathComponent("CameraThumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private var scope: String?
    private var didPrune = false

    func setScope(_ scope: String?) {
        self.scope = scope
        if scope != nil && !didPrune {
            didPrune = true
            prune()
        }
    }

    func data(for key: String) -> Data? {
        guard let file = fileURL(for: key) else { return nil }
        return try? Data(contentsOf: file)
    }

    func store(_ data: Data, for key: String) {
        guard let file = fileURL(for: key) else { return }
        try? data.write(to: file, options: .atomic)
    }

    private func fileURL(for key: String) -> URL? {
        guard let directory, let scope else { return nil }
        let digest = SHA256.hash(data: Data("\(scope)::\(key)".utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }

    /// Drop the oldest files once the cache grows past its budget.
    private func prune() {
        guard let directory else { return }
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys
        ) else { return }

        var entries = files.compactMap { url -> (url: URL, size: Int, date: Date)? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > Self.byteLimit else { return }

        entries.sort { $0.date < $1.date }
        for entry in entries where total > Self.byteLimit {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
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

    private let normalLimit: Int
    private let throttledLimit: Int
    private var isThrottled = false
    private var active = 0
    private var waiters: [Waiter] = []

    private var limit: Int { isThrottled ? throttledLimit : normalLimit }

    init(limit: Int, throttledLimit: Int) {
        self.normalLimit = limit
        self.throttledLimit = throttledLimit
    }

    func setThrottled(_ throttled: Bool) {
        isThrottled = throttled
        drain()
    }

    func withPermit<T: Sendable>(_ work: @Sendable () async -> T?) async -> T? {
        guard await acquire() else { return nil }
        defer { release() }
        return await work()
    }

    private func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if active < limit {
            active += 1
            return true
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else if active < limit {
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
        while active < limit && !waiters.isEmpty {
            active += 1
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
        }
    }
}
