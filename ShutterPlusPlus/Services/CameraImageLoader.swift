import Foundation
import ImageIO
import SwiftUI
import UIKit

/// Bounded-concurrency, in-memory cached image loader tuned for Sony's embedded camera HTTP server.
/// Limits simultaneous requests so the camera's Wi-Fi stack never chokes, decodes off the main thread,
/// and pauses thumbnail fetches while full-res transfers are active.
final class CameraImageLoader: @unchecked Sendable {
    static let shared = CameraImageLoader()

    private let cache: NSCache<NSURL, UIImage> = {
        let c = NSCache<NSURL, UIImage>()
        c.countLimit = 400
        c.totalCostLimit = 80 * 1024 * 1024 // ~80 MB decoded thumbnails/previews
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
    private let inFlight = InFlightRegistry()

    func cachedImage(for url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    func setPaused(_ paused: Bool) async {
        await gate.setPaused(paused)
    }

    func clearCache() {
        cache.removeAllObjects()
    }

    func image(for url: URL, targetPixelSize: CGFloat? = nil) async -> UIImage? {
        let key = url as NSURL
        if let hit = cache.object(forKey: key) {
            return hit
        }

        // Deduplicate concurrent requests for the same URL.
        let task = await inFlight.task(for: url) { [weak self] in
            guard let self else { return nil }
            await self.gate.acquire()
            defer { Task { await self.gate.release() } }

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

                let decoded = Self.decodeImage(data: data, maxPixelSize: targetPixelSize)
                if let decoded {
                    let cost = Int(decoded.size.width * decoded.size.height * decoded.scale * decoded.scale * 4)
                    self.cache.setObject(decoded, forKey: key, cost: cost)
                }
                return decoded
            } catch {
                return nil
            }
        }

        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func decodeImage(data: Data, maxPixelSize: CGFloat?) -> UIImage? {
        if let maxPixelSize, let source = CGImageSourceCreateWithData(data as CFData, nil) {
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

private actor ConcurrencyGate {
    private let limit: Int
    private var active = 0
    private var isPaused = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = limit
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
        if !paused {
            drain()
        }
    }

    func acquire() async {
        if !isPaused && active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func release() {
        active = max(0, active - 1)
        drain()
    }

    private func drain() {
        while !isPaused && active < limit && !waiters.isEmpty {
            active += 1
            let next = waiters.removeFirst()
            next.resume()
        }
    }
}

private actor InFlightRegistry {
    private var tasks: [URL: Task<UIImage?, Never>] = [:]

    func task(for url: URL, create: @escaping @Sendable () async -> UIImage?) -> Task<UIImage?, Never> {
        if let existing = tasks[url], !existing.isCancelled {
            return existing
        }
        let t = Task {
            let result = await create()
            self.remove(url: url)
            return result
        }
        tasks[url] = t
        return t
    }

    private func remove(url: URL) {
        tasks[url] = nil
    }
}

/// Fast cached image view that cancels in-flight network work when scrolled off-screen.
struct CameraAsyncImage: View {
    let url: URL?
    let targetPixelSize: CGFloat?
    let contentMode: ContentMode

    @State private var uiImage: UIImage?
    @State private var failed = false

    init(url: URL?, targetPixelSize: CGFloat? = 320, contentMode: ContentMode = .fill) {
        self.url = url
        self.targetPixelSize = targetPixelSize
        self.contentMode = contentMode
        if let url, let cached = CameraImageLoader.shared.cachedImage(for: url) {
            _uiImage = State(initialValue: cached)
        }
    }

    var body: some View {
        Group {
            if let uiImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else if failed {
                Color(.secondarySystemBackground)
                    .overlay(
                        Image(systemName: "photo")
                            .foregroundStyle(.tertiary)
                    )
            } else {
                Color(.secondarySystemBackground)
            }
        }
        .task(id: url) {
            guard let url else {
                failed = true
                return
            }
            if let cached = CameraImageLoader.shared.cachedImage(for: url) {
                uiImage = cached
                return
            }
            failed = false
            let loaded = await CameraImageLoader.shared.image(for: url, targetPixelSize: targetPixelSize)
            if !Task.isCancelled {
                if let loaded {
                    uiImage = loaded
                } else {
                    failed = true
                }
            }
        }
    }
}
