import Foundation
import Network
import SwiftUI

enum SessionState: Equatable {
    case idle
    case joiningWiFi(String)
    case probing
    case loadingPhotos
    case connected(CameraDeviceInfo, TransferMode)
    case error(String)
}

@MainActor
final class CameraSessionViewModel: ObservableObject {
    @Published var state: SessionState = .idle
    @Published var photos: [CameraPhoto] = []
    @Published var selectedIDs: Set<String> = []
    @Published var transferProgress: TransferProgress?
    @Published var statusBanner: String?
    @Published var activeSSID: String?

    let store: CameraStore
    private let wifi = WiFiManager()
    private let saver = PhotoLibrarySaver()
    private var transport: (any CameraTransport)?
    private var connectedInfo: CameraDeviceInfo?

    private var heartbeatTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?

    init(store: CameraStore) {
        self.store = store
    }

    deinit {
        heartbeatTask?.cancel()
        pathMonitor?.cancel()
    }

    // MARK: - Connection Flows

    func connectFromQR(_ rawPayload: String) async {
        guard let parsed = CameraQRParser.parse(rawPayload) else {
            state = .error("QR code didn't look like a Sony camera Wi-Fi code.")
            return
        }
        let camera = SavedCamera(
            name: parsed.modelHint ?? parsed.ssid,
            ssid: parsed.ssid,
            password: parsed.password,
            host: parsed.hostHint ?? "192.168.122.1"
        )
        store.upsertCamera(camera)
        await connect(to: camera)
    }

    func connect(to camera: SavedCamera) async {
        stopMonitoring()
        state = .joiningWiFi(camera.ssid)
        statusBanner = nil

        do {
            try await wifi.join(ssid: camera.ssid, password: camera.password)
            activeSSID = camera.ssid
            // Give iOS routing a moment to bind to the camera's local interface.
            try await Task.sleep(for: .milliseconds(900))
            await probeAndLoad(host: camera.host, port: camera.port, savedSSID: camera.ssid)
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    func connectDirectly(host: String = "192.168.122.1", port: Int = 64321) async {
        stopMonitoring()
        statusBanner = nil
        await probeAndLoad(host: host, port: port, savedSSID: nil)
    }

    private func probeAndLoad(host: String, port: Int, savedSSID: String?) async {
        state = .probing
        let client = SonySOAPClient(host: host, port: port)
        self.transport = client

        // Retry probe briefly while Wi-Fi finishes DHCP.
        var deviceInfo: CameraDeviceInfo?
        var lastError: Error?

        for attempt in 0..<4 {
            do {
                deviceInfo = try await client.probe()
                break
            } catch {
                lastError = error
                if attempt < 3 {
                    try? await Task.sleep(for: .milliseconds(750))
                }
            }
        }

        guard let info = deviceInfo else {
            if let ssid = savedSSID {
                wifi.leave(ssid: ssid)
                activeSSID = nil
            }
            state = .error(
                lastError?.localizedDescription
                    ?? "Couldn't reach camera. Make sure Send to Smartphone is open on the camera."
            )
            return
        }

        connectedInfo = info
        if let savedSSID {
            store.markConnected(ssid: savedSSID, friendlyName: info.friendlyName)
        }

        await refreshPhotos()
    }

    func refreshPhotos() async {
        guard let client = transport, let info = connectedInfo else { return }
        stopMonitoring()
        state = .loadingPhotos

        do {
            let (mode, listed) = try await client.listPhotos(info: info)
            photos = listed
            selectedIDs.removeAll()
            state = .connected(info, mode)

            if mode == .push && store.autoSavePushMode && !listed.isEmpty {
                await downloadPhotos(listed, endSessionWhenDone: true)
            } else {
                startMonitoring(client: client, info: info)
            }
        } catch {
            if isDisconnectError(error) {
                handleUnexpectedDisconnect(reason: "Camera disconnected.")
            } else {
                state = .error(error.localizedDescription)
            }
        }
    }

    func verifyConnectionOnForeground() async {
        guard case .connected(let info, _) = state,
              let client = transport,
              transferProgress == nil else { return }

        let alive = await client.isReachable(info: info)
        if !alive {
            handleUnexpectedDisconnect(reason: "Camera disconnected.")
        }
    }

    // MARK: - Selection & Transfer

    func toggleSelection(_ photo: CameraPhoto) {
        if selectedIDs.contains(photo.id) {
            selectedIDs.remove(photo.id)
        } else {
            selectedIDs.insert(photo.id)
        }
    }

    func selectAllUnimported() {
        let targets = photos.filter { !store.isImported($0) }
        selectedIDs = Set(targets.map(\.id))
    }

    func clearSelection() {
        selectedIDs.removeAll()
    }

    func downloadSelected() async {
        let targets = photos.filter { selectedIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        await downloadPhotos(targets, endSessionWhenDone: false)
    }

    func downloadAll() async {
        guard !photos.isEmpty else { return }
        await downloadPhotos(photos, endSessionWhenDone: false)
    }

    func downloadSingle(_ photo: CameraPhoto) async {
        await downloadPhotos([photo], endSessionWhenDone: false)
    }

    func downloadPhotos(_ items: [CameraPhoto], endSessionWhenDone: Bool) async {
        guard let client = transport, let info = connectedInfo else { return }
        guard transferProgress == nil else { return }

        do {
            try await saver.requestAccess()
        } catch {
            statusBanner = error.localizedDescription
            return
        }

        await client.startTransfer(info: info)

        var progress = TransferProgress(
            total: items.count,
            completed: 0,
            skipped: 0,
            failed: 0,
            currentFilename: nil,
            currentFileProgress: 0
        )
        transferProgress = progress

        let quality = store.preferredQuality
        let skipExisting = store.skipAlreadySaved
        var disconnectedMidTransfer = false

        for photo in items {
            if skipExisting && store.isImported(photo) {
                progress.skipped += 1
                transferProgress = progress
                continue
            }

            guard let resource = photo.bestResource(for: quality) else {
                progress.failed += 1
                transferProgress = progress
                continue
            }

            progress.currentFilename = photo.title
            progress.currentFileProgress = 0.25
            transferProgress = progress

            do {
                let data = try await client.downloadData(from: resource.url)
                progress.currentFileProgress = 0.85
                transferProgress = progress

                try await saver.saveJPEG(data, filename: photo.title)
                store.markImported(photo)
                selectedIDs.remove(photo.id)
                progress.completed += 1
            } catch {
                if isDisconnectError(error) {
                    disconnectedMidTransfer = true
                    break
                }
                progress.failed += 1
            }

            progress.currentFileProgress = 0
            transferProgress = progress
        }

        transferProgress = nil

        if disconnectedMidTransfer {
            let msg = progress.completed > 0
                ? "Saved \(progress.completed) of \(progress.total) before camera disconnected."
                : "Camera disconnected during transfer."
            handleUnexpectedDisconnect(reason: msg)
            return
        }

        let summaryParts = [
            progress.completed > 0 ? "Saved \(progress.completed)" : nil,
            progress.skipped > 0 ? "skipped \(progress.skipped)" : nil,
            progress.failed > 0 ? "\(progress.failed) failed" : nil
        ].compactMap { $0 }
        let summary = summaryParts.isEmpty ? "Done." : summaryParts.joined(separator: " · ")

        if endSessionWhenDone {
            // In Push mode, X_TransferEnd tells the camera to exit Send to Smartphone and shut down its Wi-Fi AP.
            // Tear down our session cleanly so iOS rejoins normal Wi-Fi / cellular immediately.
            await client.endTransfer(info: info)
            teardownSession(banner: summary)
        } else {
            statusBanner = summary
        }
    }

    func disconnect() async {
        let client = transport
        let info = connectedInfo
        teardownSession(banner: nil)
        if let client, let info {
            await client.endTransfer(info: info)
        }
    }

    // MARK: - Connection Monitoring & Teardown

    private func startMonitoring(client: any CameraTransport, info: CameraDeviceInfo) {
        stopMonitoring()

        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor.pathUpdateHandler = { [weak self] path in
            if path.status != .satisfied {
                Task { @MainActor [weak self] in
                    guard let self, case .connected = self.state else { return }
                    self.handleUnexpectedDisconnect(reason: "Wi-Fi connection to camera lost.")
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "sh.dunkirk.shutterpp.wifi-monitor"))
        pathMonitor = monitor

        heartbeatTask = Task { [weak self] in
            var consecutiveMisses = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { break }
                guard case .connected = self.state else { break }

                // Don't compete with active image downloads.
                if self.transferProgress != nil {
                    consecutiveMisses = 0
                    continue
                }

                let alive = await client.isReachable(info: info)
                if alive {
                    consecutiveMisses = 0
                } else {
                    consecutiveMisses += 1
                    if consecutiveMisses >= 2 {
                        self.handleUnexpectedDisconnect(reason: "Camera disconnected.")
                        break
                    }
                }
            }
        }
    }

    private func stopMonitoring() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func handleUnexpectedDisconnect(reason: String) {
        teardownSession(banner: reason)
    }

    private func teardownSession(banner: String?) {
        stopMonitoring()
        if let ssid = activeSSID {
            wifi.leave(ssid: ssid)
            activeSSID = nil
        }
        connectedInfo = nil
        transport = nil
        photos = []
        selectedIDs = []
        transferProgress = nil
        statusBanner = banner
        state = .idle
    }

    private func isDisconnectError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet,
                 .networkConnectionLost,
                 .cannotConnectToHost,
                 .cannotFindHost,
                 .timedOut,
                 .dataNotAllowed:
                return true
            default:
                return false
            }
        }
        if case SonyCameraError.unreachable = error {
            return true
        }
        return false
    }
}
