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

    var isBusy: Bool {
        switch self {
        case .joiningWiFi, .probing, .loadingPhotos:
            return true
        default:
            return false
        }
    }
}

struct PhotoSection: Identifiable, Equatable {
    let id: String
    let title: String
    let photos: [CameraPhoto]
}

@MainActor
final class CameraSessionViewModel: ObservableObject {
    @Published var state: SessionState = .idle
    @Published var photos: [CameraPhoto] = []
    @Published var isLoadingMore: Bool = false
    @Published var selectedIDs: Set<String> = []
    @Published var transferProgress: TransferProgress?
    @Published var statusBanner: String?
    @Published var activeSSID: String?
    @Published var connectingCameraID: UUID?

    let store: CameraStore
    private let wifi = WiFiManager()
    private let saver = PhotoLibrarySaver()
    private var transport: (any CameraTransport)?
    private var connectedInfo: CameraDeviceInfo?

    private var connectTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var idleMonitor: NWPathMonitor?
    private var cancelTransferRequested = false
    private var isAutoProbing = false

    init(store: CameraStore) {
        self.store = store
        startIdleDiscovery()
    }

    deinit {
        connectTask?.cancel()
        heartbeatTask?.cancel()
        pathMonitor?.cancel()
        idleMonitor?.cancel()
    }

    // MARK: - Grouped Sections

    func sections(onlyNew: Bool) -> [PhotoSection] {
        let filtered = onlyNew ? photos.filter { !store.isImported($0) } : photos
        var order: [String] = []
        var titles: [String: String] = [:]
        var buckets: [String: [CameraPhoto]] = [:]

        for photo in filtered {
            let key = photo.dayKey
            if buckets[key] == nil {
                order.append(key)
                titles[key] = photo.displaySectionTitle
                buckets[key] = []
            }
            buckets[key]?.append(photo)
        }

        return order.compactMap { key in
            guard let items = buckets[key], !items.isEmpty else { return nil }
            return PhotoSection(id: key, title: titles[key] ?? key, photos: items)
        }
    }

    // MARK: - Auto-Detection

    /// Silently checks if the phone is already on a Sony camera's Wi-Fi network.
    /// Connects automatically if found; stays quiet if not.
    func autoDetectIfIdle() async {
        guard case .idle = state, !isAutoProbing else { return }
        isAutoProbing = true
        defer { isAutoProbing = false }

        let client = SonySOAPClient()
        guard var info = try? await client.probe(timeout: 1.2) else { return }
        guard case .idle = state else { return }

        if SonyXMLParser.isGenericName(info.friendlyName) {
            let currentSSID = await wifi.currentSSID()
            let matched = store.savedCameras.first(where: { $0.ssid == currentSSID })
                ?? (store.savedCameras.count == 1 ? store.savedCameras.first : nil)
            if let matched {
                info = CameraDeviceInfo(
                    friendlyName: matched.name,
                    modelName: matched.name,
                    host: info.host,
                    port: info.port,
                    contentDirectoryControlPath: info.contentDirectoryControlPath,
                    pushListControlPath: info.pushListControlPath
                )
            }
        }

        self.transport = client
        self.connectedInfo = info
        self.statusBanner = nil
        await refreshPhotos()
    }

    func handleSceneActive() async {
        switch state {
        case .connected(let info, _):
            guard let client = transport, transferProgress == nil else { return }
            let alive = await client.isReachable(info: info)
            if !alive {
                handleUnexpectedDisconnect(reason: "Camera disconnected.")
            }
        case .idle, .error:
            await autoDetectIfIdle()
        default:
            break
        }
    }

    private func startIdleDiscovery() {
        idleMonitor?.cancel()
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                await self?.autoDetectIfIdle()
            }
        }
        monitor.start(queue: DispatchQueue(label: "sh.dunkirk.shutterpp.idle-wifi"))
        idleMonitor = monitor
    }

    // MARK: - Connection Flows

    func connectFromQR(_ rawPayload: String) {
        guard let parsed = CameraQRParser.parse(rawPayload) else {
            state = .error("That QR code isn't from a Sony camera.")
            return
        }
        let camera = SavedCamera(
            name: parsed.modelHint ?? parsed.ssid,
            ssid: parsed.ssid,
            password: parsed.password,
            host: parsed.hostHint ?? "192.168.122.1"
        )
        store.upsertCamera(camera)
        connect(to: camera)
    }

    func connect(to camera: SavedCamera) {
        connectTask?.cancel()
        stopMonitoring()
        connectingCameraID = camera.id
        statusBanner = nil
        state = .joiningWiFi(camera.name)

        connectTask = Task { [weak self] in
            guard let self else { return }
            defer { self.connectingCameraID = nil }

            do {
                try await self.wifi.join(ssid: camera.ssid, password: camera.password)
                try Task.checkCancellation()
                self.activeSSID = camera.ssid
                try await Task.sleep(for: .milliseconds(800))
                try Task.checkCancellation()
                await self.probeAndLoad(host: camera.host, port: camera.port, savedSSID: camera.ssid)
            } catch is CancellationError {
                self.state = .idle
            } catch WiFiJoinError.userDenied {
                self.state = .idle
            } catch {
                self.state = .error("Couldn't join \(camera.name). Make sure Send to Smartphone is open on your camera.")
            }
        }
    }

    func cancelConnect() {
        connectTask?.cancel()
        connectTask = nil
        connectingCameraID = nil
        if let ssid = activeSSID {
            wifi.leave(ssid: ssid)
            activeSSID = nil
        }
        state = .idle
    }

    private func probeAndLoad(host: String, port: Int, savedSSID: String?) async {
        state = .probing
        let client = SonySOAPClient(host: host, port: port)
        self.transport = client

        var deviceInfo: CameraDeviceInfo?

        for attempt in 0..<4 {
            if Task.isCancelled {
                state = .idle
                return
            }
            if let info = try? await client.probe(timeout: 3) {
                deviceInfo = info
                break
            }
            if attempt < 3 {
                try? await Task.sleep(for: .milliseconds(700))
            }
        }

        guard !Task.isCancelled else {
            state = .idle
            return
        }

        guard let info = deviceInfo else {
            if let ssid = savedSSID {
                wifi.leave(ssid: ssid)
                activeSSID = nil
            }
            state = .error("Couldn't reach the camera. Make sure Send to Smartphone is open.")
            return
        }

        var resolvedInfo = info
        if let savedSSID {
            store.markConnected(ssid: savedSSID, friendlyName: info.friendlyName)
            if SonyXMLParser.isGenericName(info.friendlyName),
               let saved = store.savedCameras.first(where: { $0.ssid == savedSSID }) {
                resolvedInfo = CameraDeviceInfo(
                    friendlyName: saved.name,
                    modelName: saved.name,
                    host: info.host,
                    port: info.port,
                    contentDirectoryControlPath: info.contentDirectoryControlPath,
                    pushListControlPath: info.pushListControlPath
                )
            }
        }
        connectedInfo = resolvedInfo

        await refreshPhotos()
    }

    func refreshPhotos() async {
        guard let client = transport, let info = connectedInfo else { return }
        stopMonitoring()
        photos = []
        selectedIDs.removeAll()
        isLoadingMore = true
        state = .loadingPhotos

        do {
            let (mode, listed) = try await client.listPhotos(info: info) { [weak self] batchMode, batch in
                await self?.appendPhotoBatch(batch, info: info, mode: batchMode)
            }

            isLoadingMore = false
            photos = listed
            state = .connected(info, mode)

            if mode == .push && store.autoSavePushMode && !listed.isEmpty {
                await downloadPhotos(listed, endSessionWhenDone: true)
            } else {
                startMonitoring(client: client, info: info)
            }
        } catch {
            isLoadingMore = false
            if isDisconnectError(error) {
                handleUnexpectedDisconnect(reason: "Camera disconnected.")
            } else {
                state = .error("Couldn't load photos from camera.")
            }
        }
    }

    private func appendPhotoBatch(_ batch: [CameraPhoto], info: CameraDeviceInfo, mode: TransferMode) {
        photos.append(contentsOf: batch)
        if case .loadingPhotos = state {
            state = .connected(info, mode)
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

    func toggleSectionSelection(_ section: PhotoSection) {
        let ids = Set(section.photos.map(\.id))
        if ids.isSubset(of: selectedIDs) {
            selectedIDs.subtract(ids)
        } else {
            selectedIDs.formUnion(ids)
        }
    }

    func isSectionFullySelected(_ section: PhotoSection) -> Bool {
        !section.photos.isEmpty && section.photos.allSatisfy { selectedIDs.contains($0.id) }
    }

    func selectAllUnimported() {
        let targets = photos.filter { !store.isImported($0) }
        selectedIDs = Set(targets.map(\.id))
    }

    func clearSelection() {
        selectedIDs.removeAll()
    }

    func cancelTransfer() {
        cancelTransferRequested = true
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

        cancelTransferRequested = false
        await CameraImageLoader.shared.setPaused(true)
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

        var queue: [(photo: CameraPhoto, url: URL)] = []
        for photo in items {
            if skipExisting && store.isImported(photo) {
                progress.skipped += 1
            } else if let resource = photo.bestResource(for: quality) {
                queue.append((photo, resource.url))
            } else {
                progress.failed += 1
            }
        }
        transferProgress = progress

        var pendingSave: Task<Void, Never>?

        for entry in queue {
            if cancelTransferRequested { break }

            progress.currentFilename = entry.photo.title
            progress.currentFileProgress = 0.25
            transferProgress = progress

            do {
                let data = try await client.downloadData(from: entry.url)
                progress.currentFileProgress = 0.85
                transferProgress = progress

                await pendingSave?.value

                let photoToSave = entry.photo
                let saver = self.saver
                pendingSave = Task {
                    do {
                        try await saver.saveJPEG(data, filename: photoToSave.title)
                        await MainActor.run {
                            self.store.markImported(photoToSave)
                            self.selectedIDs.remove(photoToSave.id)
                            self.transferProgress?.completed += 1
                            self.transferProgress?.currentFileProgress = 0
                        }
                    } catch {
                        await MainActor.run {
                            self.transferProgress?.failed += 1
                            self.transferProgress?.currentFileProgress = 0
                        }
                    }
                }
            } catch {
                if isDisconnectError(error) {
                    disconnectedMidTransfer = true
                    break
                }
                progress.failed += 1
                progress.currentFileProgress = 0
                transferProgress = progress
            }
        }

        await pendingSave?.value
        let finalProgress = transferProgress ?? progress
        transferProgress = nil
        await CameraImageLoader.shared.setPaused(false)

        if disconnectedMidTransfer {
            let msg = finalProgress.completed > 0
                ? "Saved \(finalProgress.completed) of \(finalProgress.total) before camera disconnected."
                : "Camera disconnected during transfer."
            handleUnexpectedDisconnect(reason: msg)
            return
        }

        var summaryParts = [
            finalProgress.completed > 0 ? "Saved \(finalProgress.completed)" : nil,
            finalProgress.skipped > 0 ? "\(finalProgress.skipped) already saved" : nil,
            finalProgress.failed > 0 ? "\(finalProgress.failed) failed" : nil
        ].compactMap { $0 }

        if cancelTransferRequested {
            summaryParts.append("cancelled")
        }
        let summary = summaryParts.isEmpty ? "Done." : summaryParts.joined(separator: " · ")

        if endSessionWhenDone && !cancelTransferRequested {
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
                    self.handleUnexpectedDisconnect(reason: "Camera disconnected.")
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
        CameraImageLoader.shared.clearCache()
        connectedInfo = nil
        transport = nil
        photos = []
        isLoadingMore = false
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
