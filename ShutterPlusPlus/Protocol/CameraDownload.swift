import Foundation
import os

struct DownloadProgress: Sendable {
    let received: Int64
    let expected: Int64?

    var fraction: Double? {
        guard let expected, expected > 0 else { return nil }
        return min(1, Double(received) / Double(expected))
    }
}

typealias DownloadProgressHandler = @Sendable (DownloadProgress) -> Void

enum TransferLog {
    static let logger = Logger(subsystem: "sh.dunkirk.shutter-plus-plus", category: "transfer")
}

extension URLSession {
    /// Fetches a camera file into memory, reporting bytes as they arrive and logging where the time went
    /// (waiting for headers vs. receiving the body) so slow transfers can be diagnosed from Console.
    func cameraDownload(
        from url: URL,
        timeout: TimeInterval,
        onProgress: DownloadProgressHandler?
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout

        let receiver = DownloadReceiver(onProgress: onProgress)
        let task = dataTask(with: request)
        task.delegate = receiver

        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receiver.start(task: task, continuation: continuation)
            }
        } onCancel: {
            task.cancel()
        }

        guard (200..<300).contains(result.statusCode) else {
            throw CameraTransportError.httpError(result.statusCode, url.lastPathComponent)
        }

        let headerMs = result.headerDelay * 1000
        let bodySeconds = max(result.totalDuration - result.headerDelay, 0.001)
        let mbps = Double(result.data.count) / bodySeconds / 1_000_000
        TransferLog.logger.info(
            """
            \(url.lastPathComponent, privacy: .public): \
            \(result.data.count, privacy: .public) B, \
            headers \(Int(headerMs), privacy: .public) ms, \
            total \(Int(result.totalDuration * 1000), privacy: .public) ms, \
            body \(String(format: "%.2f", mbps), privacy: .public) MB/s
            """
        )
        return result.data
    }
}

private struct DownloadResult: Sendable {
    let data: Data
    let statusCode: Int
    let headerDelay: TimeInterval
    let totalDuration: TimeInterval
}

private final class DownloadReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let reportStep: Int64 = 128 * 1024

    private let onProgress: DownloadProgressHandler?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<DownloadResult, Error>?
    private var data = Data()
    private var statusCode = -1
    private var expected: Int64?
    private var lastReported: Int64 = 0
    private var startedAt = Date()
    private var headersAt: Date?

    init(onProgress: DownloadProgressHandler?) {
        self.onProgress = onProgress
    }

    func start(task: URLSessionDataTask, continuation: CheckedContinuation<DownloadResult, Error>) {
        lock.withLock {
            self.continuation = continuation
            startedAt = Date()
        }
        task.resume()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.withLock {
            headersAt = Date()
            statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            if response.expectedContentLength > 0 {
                expected = response.expectedContentLength
                data.reserveCapacity(Int(response.expectedContentLength))
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        let report: DownloadProgress? = lock.withLock {
            data.append(chunk)
            let received = Int64(data.count)
            guard received - lastReported >= Self.reportStep else { return nil }
            lastReported = received
            return DownloadProgress(received: received, expected: expected)
        }
        if let report {
            onProgress?(report)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (cont, result): (CheckedContinuation<DownloadResult, Error>?, Result<DownloadResult, Error>) = lock.withLock {
            let cont = continuation
            continuation = nil
            if let error {
                return (cont, .failure(error))
            }
            let now = Date()
            let result = DownloadResult(
                data: data,
                statusCode: statusCode,
                headerDelay: (headersAt ?? now).timeIntervalSince(startedAt),
                totalDuration: now.timeIntervalSince(startedAt)
            )
            return (cont, .success(result))
        }
        if case .success(let result) = result {
            onProgress?(DownloadProgress(received: Int64(result.data.count), expected: expected))
        }
        cont?.resume(with: result)
    }
}
