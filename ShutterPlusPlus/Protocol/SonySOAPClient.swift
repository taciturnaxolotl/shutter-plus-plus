import Foundation

enum SonyCameraError: LocalizedError {
    case unreachable(String)
    case httpError(Int, String)
    case xmlParseFailed(String)
    case noPhotosAvailable
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .unreachable(let msg):
            return "Camera unreachable: \(msg)"
        case .httpError(let code, let context):
            return "Camera returned HTTP \(code) (\(context))"
        case .xmlParseFailed(let reason):
            return "Could not parse camera response: \(reason)"
        case .noPhotosAvailable:
            return "No photos available on camera."
        case .downloadFailed(let filename):
            return "Failed to download \(filename)."
        }
    }
}

/// Transport abstraction so PTP/IP (wireless RAW + Creators' App bodies) or USB (ImageCaptureCore)
/// can be added later without changing the UI layer.
protocol CameraTransport: Sendable {
    func probe(timeout: TimeInterval) async throws -> CameraDeviceInfo
    func isReachable(info: CameraDeviceInfo) async -> Bool
    func startTransfer(info: CameraDeviceInfo) async
    func endTransfer(info: CameraDeviceInfo) async
    func listPhotos(
        info: CameraDeviceInfo,
        onBatch: @escaping @Sendable (TransferMode, [CameraPhoto]) async -> Void
    ) async throws -> (mode: TransferMode, photos: [CameraPhoto])
    func downloadData(from url: URL) async throws -> Data
}

actor SonySOAPClient: CameraTransport {
    static let candidateHosts = ["192.168.122.1", "10.0.0.1"]
    static let defaultPort = 64321

    private let preferredHost: String
    private let preferredPort: Int
    private let session: URLSession

    init(host: String = "192.168.122.1", port: Int = 64321) {
        self.preferredHost = host
        self.preferredPort = port

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    func probe(timeout: TimeInterval = 4) async throws -> CameraDeviceInfo {
        var hostsToTry = [preferredHost]
        for fallback in Self.candidateHosts where !hostsToTry.contains(fallback) {
            hostsToTry.append(fallback)
        }

        var lastError: Error = SonyCameraError.unreachable("No camera responded")

        for host in hostsToTry {
            try Task.checkCancellation()
            guard let url = URL(string: "http://\(host):\(preferredPort)/DmsDescPush.xml") else {
                continue
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = timeout
            do {
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    return SonyXMLParser.parseDeviceDescription(data: data, host: host, port: preferredPort)
                }
            } catch {
                lastError = error
            }
        }

        throw SonyCameraError.unreachable(lastError.localizedDescription)
    }

    func isReachable(info: CameraDeviceInfo) async -> Bool {
        guard let url = URL(string: "http://\(info.host):\(info.port)/DmsDescPush.xml") else {
            return false
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 2.5
        do {
            let (_, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse {
                return (200..<300).contains(http.statusCode)
            }
            return false
        } catch {
            return false
        }
    }

    func startTransfer(info: CameraDeviceInfo) async {
        let body = """
        <?xml version="1.0" encoding="UTF-8"?>\
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">\
        <s:Body><u:X_TransferStart xmlns:u="urn:schemas-sony-com:service:XPushList:1"></u:X_TransferStart></s:Body>\
        </s:Envelope>
        """
        _ = try? await postSOAP(
            host: info.host,
            port: info.port,
            path: info.pushListControlPath,
            action: "urn:schemas-sony-com:service:XPushList:1#X_TransferStart",
            body: body,
            timeout: 4
        )
    }

    func endTransfer(info: CameraDeviceInfo) async {
        let body = """
        <?xml version="1.0" encoding="UTF-8"?>\
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">\
        <s:Body><u:X_TransferEnd xmlns:u="urn:schemas-sony-com:service:XPushList:1"><ErrCode>0</ErrCode></u:X_TransferEnd></s:Body>\
        </s:Envelope>
        """
        _ = try? await postSOAP(
            host: info.host,
            port: info.port,
            path: info.pushListControlPath,
            action: "urn:schemas-sony-com:service:XPushList:1#X_TransferEnd",
            body: body,
            timeout: 2
        )
    }

    func listPhotos(
        info: CameraDeviceInfo,
        onBatch: @escaping @Sendable (TransferMode, [CameraPhoto]) async -> Void
    ) async throws -> (mode: TransferMode, photos: [CameraPhoto]) {
        // First try PushRoot ("Select on This Device" on the camera).
        do {
            let pushPhotos = try await collectRecursive(
                info: info,
                objectID: TransferMode.push.rawValue,
                folderName: TransferMode.push.rawValue,
                mode: .push,
                newestFirst: true,
                onBatch: onBatch
            )
            if !pushPhotos.isEmpty {
                return (.push, pushPhotos)
            }
        } catch {
            // Fall through to PhotoRoot ("Select on Smartphone").
        }

        let pullPhotos = try await collectRecursive(
            info: info,
            objectID: TransferMode.pull.rawValue,
            folderName: TransferMode.pull.rawValue,
            mode: .pull,
            newestFirst: true,
            onBatch: onBatch
        )
        return (.pull, pullPhotos)
    }

    func downloadData(from url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 45
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw SonyCameraError.httpError(code, url.lastPathComponent)
        }
        return data
    }

    // MARK: - Private SOAP Helpers

    private func collectRecursive(
        info: CameraDeviceInfo,
        objectID: String,
        folderName: String,
        mode: TransferMode,
        newestFirst: Bool,
        onBatch: @escaping @Sendable (TransferMode, [CameraPhoto]) async -> Void
    ) async throws -> [CameraPhoto] {
        var collected: [CameraPhoto] = []
        var containersToVisit: [CameraContainer] = []
        var startingIndex = 0
        let pageSize = 100

        while true {
            try Task.checkCancellation()
            let page = try await browse(
                info: info,
                objectID: objectID,
                folderName: folderName,
                startingIndex: startingIndex,
                requestedCount: pageSize
            )
            containersToVisit.append(contentsOf: page.containers)
            if !page.items.isEmpty {
                let ordered = newestFirst ? Array(page.items.reversed()) : page.items
                collected.append(contentsOf: ordered)
                await onBatch(mode, ordered)
            }

            let nextIndex = startingIndex + page.numberReturned
            if page.numberReturned == 0 || nextIndex >= page.totalMatches {
                break
            }
            startingIndex = nextIndex
        }

        // Visit newest date folders first so the latest shots appear immediately.
        let orderedContainers = newestFirst
            ? containersToVisit.sorted { $0.title > $1.title }
            : containersToVisit

        for container in orderedContainers {
            try Task.checkCancellation()
            let childPhotos = try await collectRecursive(
                info: info,
                objectID: container.id,
                folderName: container.title,
                mode: mode,
                newestFirst: newestFirst,
                onBatch: onBatch
            )
            collected.append(contentsOf: childPhotos)
        }

        return collected
    }

    private func browse(
        info: CameraDeviceInfo,
        objectID: String,
        folderName: String,
        startingIndex: Int,
        requestedCount: Int
    ) async throws -> BrowsePage {
        let escapedID = xmlEscape(objectID)
        let body = """
        <?xml version="1.0"?>\
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">\
        <s:Body><u:Browse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">\
        <ObjectID>\(escapedID)</ObjectID>\
        <BrowseFlag>BrowseDirectChildren</BrowseFlag>\
        <Filter>*</Filter>\
        <StartingIndex>\(startingIndex)</StartingIndex>\
        <RequestedCount>\(requestedCount)</RequestedCount>\
        <SortCriteria></SortCriteria>\
        </u:Browse></s:Body></s:Envelope>
        """

        let data = try await postSOAP(
            host: info.host,
            port: info.port,
            path: info.contentDirectoryControlPath,
            action: "urn:schemas-upnp-org:service:ContentDirectory:1#Browse",
            body: body
        )
        return try SonyXMLParser.parseBrowseResponse(data: data, folderName: folderName)
    }

    private func postSOAP(
        host: String,
        port: Int,
        path: String,
        action: String,
        body: String,
        timeout: TimeInterval = 10
    ) async throws -> Data {
        guard let url = URL(string: "http://\(host):\(port)\(path)") else {
            throw SonyCameraError.unreachable("Malformed URL for \(host):\(port)\(path)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("\"\(action)\"", forHTTPHeaderField: "SOAPACTION")
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.httpBody = body.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SonyCameraError.unreachable("Invalid HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw SonyCameraError.httpError(http.statusCode, action)
        }
        return data
    }

    private func xmlEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
