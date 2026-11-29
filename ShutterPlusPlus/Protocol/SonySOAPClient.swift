import Foundation

enum CameraTransportError: LocalizedError {
    case unreachable(String)
    case httpError(Int, String)
    case xmlParseFailed(String)
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .unreachable(let msg):
            return "Camera unreachable: \(msg)"
        case .httpError(let code, let context):
            return "Camera returned HTTP \(code) (\(context))"
        case .xmlParseFailed(let reason):
            return "Could not parse camera response: \(reason)"
        case .rejected(let reason):
            return reason
        }
    }
}

/// Vendor-neutral transport contract implemented by Sony UPnP/SOAP, Lumix CGI+UPnP,
/// and future PTP/IP or USB transports.
protocol CameraTransport: Sendable {
    func probe(timeout: TimeInterval) async throws -> CameraDeviceInfo
    func isAlive(info: CameraDeviceInfo) async -> Bool
    func beginTransfer(info: CameraDeviceInfo) async
    func finishTransfer(info: CameraDeviceInfo, success: Bool) async
    func streamPhotos(
        info: CameraDeviceInfo,
        onBatch: @escaping @Sendable (TransferMode, [CameraPhoto]) async -> Void
    ) async throws -> TransferMode
    func downloadData(from url: URL) async throws -> Data
    func close() async
}

actor SonySOAPClient: CameraTransport {
    static let candidateHosts = ["192.168.122.1", "10.0.0.1"]
    static let defaultPort = 64321

    private struct ControlPaths {
        let contentDirectory: String
        let pushList: String
    }

    private let preferredHost: String
    private let preferredPort: Int
    private let session: URLSession
    private var controlPathsByEndpoint: [String: ControlPaths] = [:]

    init(host: String = "192.168.122.1", port: Int = 64321) {
        self.preferredHost = host
        self.preferredPort = port

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    deinit {
        session.invalidateAndCancel()
    }

    func close() async {
        session.invalidateAndCancel()
    }

    func probe(timeout: TimeInterval = 4) async throws -> CameraDeviceInfo {
        var endpoints: [(String, Int)] = [(preferredHost, preferredPort)]
        for host in Self.candidateHosts {
            let pair = (host, Self.defaultPort)
            if !endpoints.contains(where: { $0.0 == pair.0 && $0.1 == pair.1 }) {
                endpoints.append(pair)
            }
        }

        var lastError: Error = CameraTransportError.unreachable("No camera responded")

        for (host, port) in endpoints {
            try Task.checkCancellation()
            guard let url = URL(string: "http://\(host):\(port)/DmsDescPush.xml") else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = timeout
            do {
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    let desc = UPnPXMLParser.parseDeviceDescription(
                        data: data,
                        vendor: .sony,
                        host: host,
                        port: port
                    )
                    controlPathsByEndpoint["\(host):\(port)"] = ControlPaths(
                        contentDirectory: desc.contentDirectoryControlPath,
                        pushList: desc.pushListControlPath
                    )
                    return desc.info
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }

        throw CameraTransportError.unreachable(lastError.localizedDescription)
    }

    func isAlive(info: CameraDeviceInfo) async -> Bool {
        guard let url = URL(string: "http://\(info.host):\(info.port)/DmsDescPush.xml") else {
            return false
        }
        var request = URLRequest(url: url)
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

    func beginTransfer(info: CameraDeviceInfo) async {
        let paths = controlPaths(for: info)
        let body = soapEnvelope(
            action: "X_TransferStart",
            namespace: "urn:schemas-sony-com:service:XPushList:1",
            inner: ""
        )
        _ = try? await postSOAP(
            host: info.host,
            port: info.port,
            path: paths.pushList,
            action: "urn:schemas-sony-com:service:XPushList:1#X_TransferStart",
            body: body,
            timeout: 4
        )
    }

    func finishTransfer(info: CameraDeviceInfo, success: Bool) async {
        let paths = controlPaths(for: info)
        let errCode = success ? 0 : 1
        let body = soapEnvelope(
            action: "X_TransferEnd",
            namespace: "urn:schemas-sony-com:service:XPushList:1",
            inner: "<ErrCode>\(errCode)</ErrCode>"
        )
        _ = try? await postSOAP(
            host: info.host,
            port: info.port,
            path: paths.pushList,
            action: "urn:schemas-sony-com:service:XPushList:1#X_TransferEnd",
            body: body,
            timeout: 2
        )
    }

    func streamPhotos(
        info: CameraDeviceInfo,
        onBatch: @escaping @Sendable (TransferMode, [CameraPhoto]) async -> Void
    ) async throws -> TransferMode {
        // Try PushRoot ("Select on This Device") first; fall back to PhotoRoot ("Select on Smartphone").
        do {
            let count = try await walkTree(
                info: info,
                objectID: "PushRoot",
                folderName: nil,
                mode: .cameraSelected,
                onBatch: onBatch
            )
            if count > 0 {
                return .cameraSelected
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Camera rejects PushRoot with HTTP 500 when in "Select on Smartphone" mode.
        }

        _ = try await walkTree(
            info: info,
            objectID: "PhotoRoot",
            folderName: nil,
            mode: .browseAll,
            onBatch: onBatch
        )
        return .browseAll
    }

    func downloadData(from url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 45
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw CameraTransportError.httpError(code, url.lastPathComponent)
        }
        return data
    }

    // MARK: - Private

    private func controlPaths(for info: CameraDeviceInfo) -> ControlPaths {
        controlPathsByEndpoint["\(info.host):\(info.port)"]
            ?? ControlPaths(
                contentDirectory: "/upnp/control/ContentDirectory",
                pushList: "/upnp/control/XPushList"
            )
    }

    private func walkTree(
        info: CameraDeviceInfo,
        objectID: String,
        folderName: String?,
        mode: TransferMode,
        onBatch: @escaping @Sendable (TransferMode, [CameraPhoto]) async -> Void
    ) async throws -> Int {
        var totalEmitted = 0
        var containers: [CameraContainer] = []
        var startingIndex = 0
        let pageSize = 100

        while true {
            try Task.checkCancellation()
            let page = try await browse(
                info: info,
                objectID: objectID,
                folderName: folderName,
                mode: mode,
                startingIndex: startingIndex,
                requestedCount: pageSize
            )
            containers.append(contentsOf: page.containers)
            if !page.items.isEmpty {
                let ordered = Array(page.items.reversed())
                totalEmitted += ordered.count
                await onBatch(mode, ordered)
            }

            // UPnP allows TotalMatches == 0 to mean "unknown"; stop only on short/empty page
            // or when a known positive TotalMatches is reached.
            let nextIndex = startingIndex + page.numberReturned
            if page.numberReturned == 0 || page.numberReturned < pageSize {
                break
            }
            if page.totalMatches > 0 && nextIndex >= page.totalMatches {
                break
            }
            startingIndex = nextIndex
        }

        // Visit newest containers first using numeric-aware comparison (handles 1000MSDCF > 999MSDCF).
        let orderedContainers = containers.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedDescending
        }

        for container in orderedContainers {
            try Task.checkCancellation()
            totalEmitted += try await walkTree(
                info: info,
                objectID: container.id,
                folderName: container.title,
                mode: mode,
                onBatch: onBatch
            )
        }

        return totalEmitted
    }

    private func browse(
        info: CameraDeviceInfo,
        objectID: String,
        folderName: String?,
        mode: TransferMode,
        startingIndex: Int,
        requestedCount: Int
    ) async throws -> BrowsePage {
        let paths = controlPaths(for: info)
        let inner = """
        <ObjectID>\(objectID)</ObjectID>\
        <BrowseFlag>BrowseDirectChildren</BrowseFlag>\
        <Filter>*</Filter>\
        <StartingIndex>\(startingIndex)</StartingIndex>\
        <RequestedCount>\(requestedCount)</RequestedCount>\
        <SortCriteria></SortCriteria>
        """
        let body = soapEnvelope(
            action: "Browse",
            namespace: "urn:schemas-upnp-org:service:ContentDirectory:1",
            inner: inner
        )
        let data = try await postSOAP(
            host: info.host,
            port: info.port,
            path: paths.contentDirectory,
            action: "urn:schemas-upnp-org:service:ContentDirectory:1#Browse",
            body: body
        )
        return try UPnPXMLParser.parseBrowseResponse(data: data, mode: mode, folderName: folderName)
    }

    private func soapEnvelope(action: String, namespace: String, inner: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>\
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">\
        <s:Body><u:\(action) xmlns:u="\(namespace)">\(inner)</u:\(action)></s:Body></s:Envelope>
        """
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
            throw CameraTransportError.unreachable("Malformed URL for \(host):\(port)\(path)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("\"\(action)\"", forHTTPHeaderField: "SOAPACTION")
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.httpBody = body.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CameraTransportError.unreachable("Invalid HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw CameraTransportError.httpError(http.statusCode, action)
        }
        return data
    }
}
