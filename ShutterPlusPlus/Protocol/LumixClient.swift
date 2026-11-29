import Foundation

/// Panasonic Lumix Wi-Fi transport (Image App / Lumix Sync era: G7, G85, GX85, GH5, GH6, G9, S5/II, S9, LX100, TZ/ZS).
/// Uses `cam.cgi` on port 80 for auth/playback/keep-alive and UPnP ContentDirectory#Browse on port 60606 for media listing.
actor LumixClient: CameraTransport {
    static let defaultHost = "192.168.54.1"
    static let defaultControlPort = 80
    static let defaultUPnPPort = 60606

    private let host: String
    private let controlPort: Int
    private let upnpPort: Int
    private let clientUUID: String
    private let session: URLSession

    init(
        host: String = defaultHost,
        controlPort: Int = defaultControlPort,
        upnpPort: Int = defaultUPnPPort
    ) {
        self.host = host
        self.controlPort = controlPort
        self.upnpPort = upnpPort
        self.clientUUID = Self.stableClientUUID()

        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 2 // Lumix KDM server dislikes high parallelism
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
        // Request access via cam.cgi; if the camera responds with `ok_under_research`,
        // keep polling so the user has time to tap Accept on the camera screen (even during auto-detect).
        let maxAttempts = 10
        var lastModel = "Lumix Camera"

        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let requestTimeout = attempt == 0 ? timeout : 3.0
            let text = try await camCGI(
                query: "mode=accctrl&type=req_acc&value=\(clientUUID)&value2=shutter++",
                timeout: requestTimeout
            )
            let parsed = Self.parseAccessReply(text)
            if let model = parsed.modelName, !model.isEmpty {
                lastModel = model
            }

            switch parsed.status {
            case .ok:
                _ = try? await camCGI(query: "mode=camcmd&value=playmode", timeout: 4)
                return CameraDeviceInfo(
                    displayName: lastModel,
                    modelName: lastModel,
                    vendor: .lumix,
                    host: host,
                    port: controlPort
                )
            case .waitingApproval:
                if attempt + 1 < maxAttempts {
                    try await Task.sleep(for: .seconds(1))
                    continue
                }
                throw CameraTransportError.rejected("Tap Accept on your Lumix camera screen to allow connection.")
            case .alreadyConnected:
                throw CameraTransportError.rejected("Another device is already connected to this Lumix camera.")
            case .rejected:
                throw CameraTransportError.rejected("Connection was rejected by the camera.")
            }
        }

        throw CameraTransportError.unreachable("No Lumix camera responded")
    }

    func isAlive(info: CameraDeviceInfo) async -> Bool {
        // `getstate` doubles as Lumix's required keep-alive ping.
        guard let reply = try? await camCGI(query: "mode=getstate", timeout: 2.5) else {
            return false
        }
        return reply.contains("<result>ok</result>") || reply.hasPrefix("ok")
    }

    func beginTransfer(info: CameraDeviceInfo) async {
        _ = try? await camCGI(query: "mode=camcmd&value=playmode", timeout: 4)
    }

    func finishTransfer(info: CameraDeviceInfo, success: Bool) async {
        // Lumix has no X_TransferEnd equivalent; nothing to send.
    }

    func streamPhotos(
        info: CameraDeviceInfo,
        onBatch: @escaping @Sendable (TransferMode, [CameraPhoto]) async -> Void
    ) async throws -> TransferMode {
        _ = try? await camCGI(query: "mode=camcmd&value=playmode", timeout: 4)

        var startingIndex = 0
        let pageSize = 50

        while true {
            try Task.checkCancellation()
            let page = try await browseUPnP(startingIndex: startingIndex, requestedCount: pageSize)
            if !page.items.isEmpty {
                let ordered = Array(page.items.reversed())
                await onBatch(.browseAll, ordered)
            }

            let nextIndex = startingIndex + page.numberReturned
            if page.numberReturned == 0 || page.numberReturned < pageSize {
                break
            }
            if page.totalMatches > 0 && nextIndex >= page.totalMatches {
                break
            }
            startingIndex = nextIndex
        }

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

    // MARK: - Protocol Helpers

    enum AccessStatus: Equatable {
        case ok
        case waitingApproval
        case alreadyConnected
        case rejected
    }

    struct AccessReply: Equatable {
        let status: AccessStatus
        let modelName: String?
    }

    static func parseAccessReply(_ raw: String) -> AccessReply {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let head = (parts.first ?? "").lowercased()

        let model: String?
        if parts.count >= 2, !parts[1].isEmpty {
            model = parts[1]
        } else {
            model = nil
        }

        if head == "ok" || trimmed.contains("<result>ok</result>") {
            return AccessReply(status: .ok, modelName: model)
        }
        if head.contains("under_research") {
            return AccessReply(status: .waitingApproval, modelName: model)
        }
        if head.contains("already_connected") {
            return AccessReply(status: .alreadyConnected, modelName: model)
        }
        return AccessReply(status: .rejected, modelName: model)
    }

    private func camCGI(query: String, timeout: TimeInterval) async throws -> String {
        guard let url = URL(string: "http://\(host):\(controlPort)/cam.cgi?\(query)") else {
            throw CameraTransportError.unreachable("Invalid Lumix URL")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw CameraTransportError.httpError(code, "cam.cgi")
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func browseUPnP(startingIndex: Int, requestedCount: Int) async throws -> BrowsePage {
        guard let url = URL(string: "http://\(host):\(upnpPort)/Server0/CDS_control") else {
            throw CameraTransportError.unreachable("Invalid Lumix UPnP URL")
        }

        // Including <pana:X_FromCP>LumixLink2.0</pana:X_FromCP> unlocks full originals and RW2 RAWs.
        let body = """
        <?xml version="1.0" encoding="utf-8"?>\
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">\
        <s:Body>\
        <u:Browse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1" xmlns:pana="urn:schemas-panasonic-com:pana">\
        <ObjectID>0</ObjectID>\
        <BrowseFlag>BrowseDirectChildren</BrowseFlag>\
        <Filter>*</Filter>\
        <StartingIndex>\(startingIndex)</StartingIndex>\
        <RequestedCount>\(requestedCount)</RequestedCount>\
        <SortCriteria></SortCriteria>\
        <pana:X_FromCP>LumixLink2.0</pana:X_FromCP>\
        </u:Browse>\
        </s:Body></s:Envelope>
        """

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("\"urn:schemas-upnp-org:service:ContentDirectory:1#Browse\"", forHTTPHeaderField: "SOAPACTION")
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.httpBody = body.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw CameraTransportError.httpError(code, "CDS_control")
        }
        return try UPnPXMLParser.parseBrowseResponse(data: data, mode: .browseAll, folderName: nil)
    }

    private static func stableClientUUID() -> String {
        let key = "shutterpp.lumix.clientUUID.v1"
        if let existing = UserDefaults.standard.string(forKey: key) {
            return existing
        }
        let created = "4D454930-0100-1000-8001-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        UserDefaults.standard.set(created, forKey: key)
        return created
    }
}
