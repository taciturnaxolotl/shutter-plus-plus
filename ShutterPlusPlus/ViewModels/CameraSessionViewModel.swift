import Combine
import Foundation
import Network
import SwiftUI

struct PhotoSection: Identifiable, Equatable {
    let id: String
    let title: String
    let photos: [CameraPhoto]
}

struct ConnectedSession: Equatable {
    let id: UUID
    let info: CameraDeviceInfo
    let cameraScope: String
    var mode: TransferMode
    var isListing: Bool
}

enum ConnectionPhase: Equatable {
    case idle
    case joiningWiFi(cameraID: UUID?, name: String)
    case probing
    case loadingInitial
}

@MainActor
final class CameraSessionViewModel: ObservableObject {
    @Published private(set) var phase: ConnectionPhase = .idle
    @Published private(set) var activeSession: ConnectedSession?
    @Published private(set) var photos: [CameraPhoto] = []
    @Published private(set) var displayedSections: [PhotoSection] = []
    @Published private(set) var displayedPhotos: [CameraPhoto] = []
    @Published private(set) var newPhotoCount: Int = 0
    @Published var onlyNew: Bool = false {
        didSet { rebuildSections() }
    }
    @Published var selectedIDs: Set<String> = []
    @Published private(set) var transferProgress: TransferProgress?
    @Published var banner: StatusBanner?

    let store: CameraStore
    private let wifi = WiFiManager()
    private let saver = PhotoLibrarySaver()

    private var activeTransport: (any CameraTransport)?
    private var activeSSID: String?
    private var activeAttemptID: UUID?

    private var connectTask: Task<Void, Never>?
    private var listingTask: Task<Void, Never>?
    private var transferTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var pathMonitorSawInitial = false
    private var idleMonitor: NWPathMonitor?
    private var listingSeenIDs: Set<String> = []
    private var listingReceivedFirstBatch = false
    private var isTransferReserved = false
    private var cancelTransferRequested = false
    private var inFlightFractions: [String: Double] = [:]
    private var inFlightBytes: [String: Int64] = [:]
    private var transferMeter = ThroughputMeter()
    private var cancellables: Set<AnyCancellable> = []

    private static let maxConcurrentDownloads = 2

    var isBusyConnecting: Bool {
        phase != .idle
    }

    var isTransferring: Bool {
        isTransferReserved || transferProgress != nil
    }

    var connectingCameraID: UUID? {
        if case .joiningWiFi(let id, _) = phase { return id }
        return nil
    }

    init(store: CameraStore) {
        self.store = store
        // Recompute sections & new count when import history changes (e.g. Clear Import History in Settings).
        store.$importedKeys
            .sink { [weak self] _ in
                self?.rebuildSections()
            }
            .store(in: &cancellables)
        startIdleDiscovery()
    }

    deinit {
        connectTask?.cancel()
        listingTask?.cancel()
        transferTask?.cancel()
        heartbeatTask?.cancel()
        pathMonitor?.cancel()
        idleMonitor?.cancel()
    }

    // MARK: - Section Memoization

    private func rebuildSections() {
        let scope = activeSession?.cameraScope ?? ""
        let mode = activeSession?.mode ?? .browseAll

        var newCount = 0
        var order: [String] = []
        var titles: [String: String] = [:]
        var buckets: [String: [CameraPhoto]] = [:]

        for photo in photos {
            let imported = !scope.isEmpty && store.isImported(photo, cameraScope: scope)
            if !imported { newCount += 1 }
            if onlyNew && imported { continue }

            let key = photo.dayKey
            if buckets[key] == nil {
                order.append(key)
                titles[key] = PhotoDateFormatter.sectionTitle(for: key, fallbackMode: mode)
                buckets[key] = []
            }
            buckets[key]?.append(photo)
        }

        newPhotoCount = newCount
        let built = order.compactMap { key -> PhotoSection? in
            guard let items = buckets[key], !items.isEmpty else { return nil }
            return PhotoSection(id: key, title: titles[key] ?? key, photos: items)
        }
        displayedSections = built
        displayedPhotos = built.flatMap(\.photos)

        // Keep selection consistent with visible photos.
        if !selectedIDs.isEmpty {
            let visibleIDs = Set(displayedPhotos.map(\.id))
            selectedIDs.formIntersection(visibleIDs)
        }
    }

    func isImported(_ photo: CameraPhoto) -> Bool {
        guard let scope = activeSession?.cameraScope else { return false }
        return store.isImported(photo, cameraScope: scope)
    }

    // MARK: - Auto-Detection & Lifecycle

    func autoDetectIfIdle() {
        guard activeSession == nil, phase == .idle, connectTask == nil else { return }

        let attemptID = UUID()
        activeAttemptID = attemptID

        connectTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeAttemptID == attemptID {
                    self.connectTask = nil
                    self.activeAttemptID = nil
                }
            }

            // Probe Sony and Lumix default endpoints concurrently; take the first camera that responds.
            let discovered: (any CameraTransport, CameraDeviceInfo)? = await withTaskGroup(
                of: (any CameraTransport, CameraDeviceInfo)?.self
            ) { group in
                group.addTask {
                    let sony = SonySOAPClient()
                    if let info = try? await sony.probe(timeout: 1.2) {
                        return (sony, info)
                    }
                    await sony.close()
                    return nil
                }
                group.addTask {
                    let lumix = LumixClient()
                    if let info = try? await lumix.probe(timeout: 1.2) {
                        return (lumix, info)
                    }
                    await lumix.close()
                    return nil
                }

                for await candidate in group {
                    if let candidate {
                        group.cancelAll()
                        return candidate
                    }
                }
                return nil
            }

            guard let (client, info) = discovered else { return }
            guard !Task.isCancelled, self.activeAttemptID == attemptID, self.activeSession == nil else {
                await client.close()
                return
            }

            let scope = "\(info.vendor.rawValue):\(info.host):\(info.modelName)"
            await self.adoptSession(client: client, info: info, cameraScope: scope, ssid: nil)
        }
    }

    func handleSceneActive() async {
        if let session = activeSession, let client = activeTransport {
            guard !isTransferring else { return }
            let sessionID = session.id
            let alive = await client.isAlive(info: session.info)
            guard activeSession?.id == sessionID else { return }
            if !alive {
                await teardownSession(banner: StatusBanner(kind: .info, text: "Camera disconnected."), notifyCamera: false)
            }
        } else {
            autoDetectIfIdle()
        }
    }

    private func startIdleDiscovery() {
        idleMonitor?.cancel()
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                self?.autoDetectIfIdle()
            }
        }
        monitor.start(queue: DispatchQueue(label: "sh.dunkirk.shutterpp.idle-wifi"))
        idleMonitor = monitor
    }

    // MARK: - Explicit Connection Flows

    func connect(parsedQR: ParsedCameraQR) {
        let camera = SavedCamera(
            name: parsedQR.modelHint ?? parsedQR.ssid,
            ssid: parsedQR.ssid,
            password: parsedQR.password,
            vendor: parsedQR.vendor,
            host: parsedQR.hostHint ?? parsedQR.vendor.defaultHost,
            port: parsedQR.vendor.defaultPort
        )
        addAndConnect(camera)
    }

    func addAndConnect(_ camera: SavedCamera) {
        let saved = store.upsertCamera(camera)
        connect(to: saved)
    }

    func connect(to camera: SavedCamera) {
        cancelConnect()

        let attemptID = UUID()
        activeAttemptID = attemptID
        banner = nil
        phase = .joiningWiFi(cameraID: camera.id, name: camera.name)

        connectTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeAttemptID == attemptID {
                    self.connectTask = nil
                    self.activeAttemptID = nil
                }
            }

            do {
                try await self.wifi.join(ssid: camera.ssid, password: camera.password, attemptID: attemptID)
                try Task.checkCancellation()
                guard self.activeAttemptID == attemptID else {
                    await self.wifi.leave(ssid: camera.ssid, attemptID: attemptID)
                    return
                }

                try await Task.sleep(for: .milliseconds(800))
                try Task.checkCancellation()
                guard self.activeAttemptID == attemptID else { return }

                self.phase = .probing
                let client = Self.makeTransport(for: camera)
                var probedInfo: CameraDeviceInfo?

                for attempt in 0..<4 {
                    try Task.checkCancellation()
                    if let info = try? await client.probe(timeout: 3) {
                        probedInfo = info
                        break
                    }
                    if attempt < 3 {
                        try await Task.sleep(for: .milliseconds(700))
                    }
                }

                try Task.checkCancellation()
                guard self.activeAttemptID == attemptID else {
                    await client.close()
                    return
                }

                guard let rawInfo = probedInfo else {
                    await client.close()
                    await self.wifi.leave(ssid: camera.ssid, attemptID: attemptID)
                    self.phase = .idle
                    self.banner = StatusBanner(
                        kind: .failure,
                        text: "Couldn't reach \(camera.name). Make sure Send to Smartphone is open."
                    )
                    return
                }

                self.store.markConnected(cameraID: camera.id, resolvedName: rawInfo.displayName)
                let resolvedInfo = UPnPXMLParser.isGenericName(rawInfo.displayName)
                    ? rawInfo.withDisplayName(camera.name)
                    : rawInfo

                await self.adoptSession(
                    client: client,
                    info: resolvedInfo,
                    cameraScope: camera.id.uuidString,
                    ssid: camera.ssid
                )
            } catch is CancellationError {
                if self.activeAttemptID == attemptID {
                    self.phase = .idle
                }
            } catch WiFiJoinError.userDenied {
                if self.activeAttemptID == attemptID {
                    self.phase = .idle
                }
            } catch {
                if self.activeAttemptID == attemptID {
                    await self.wifi.leave(ssid: camera.ssid, attemptID: attemptID)
                    self.phase = .idle
                    self.banner = StatusBanner(
                        kind: .failure,
                        text: "Couldn't join \(camera.name). Make sure Send to Smartphone is open."
                    )
                }
            }
        }
    }

    func cancelConnect() {
        let oldAttempt = activeAttemptID
        activeAttemptID = nil
        connectTask?.cancel()
        connectTask = nil
        if let ssid = activeSSID, activeSession == nil {
            activeSSID = nil
            Task { await wifi.leave(ssid: ssid, attemptID: oldAttempt) }
        }
        phase = .idle
    }

    private func adoptSession(
        client: any CameraTransport,
        info: CameraDeviceInfo,
        cameraScope: String,
        ssid: String?
    ) async {
        await CameraImageLoader.shared.resetForNewSession(diskScope: cameraScope)

        let session = ConnectedSession(
            id: UUID(),
            info: info,
            cameraScope: cameraScope,
            mode: .browseAll,
            isListing: true
        )
        activeTransport = client
        activeSSID = ssid
        activeSession = session
        phase = .idle
        banner = nil

        // Always monitor the session for its full lifetime.
        startMonitoring(sessionID: session.id, client: client, info: info)
        startListing(for: session.id, allowAutoSave: true)
    }

    func refreshPhotos() {
        guard let session = activeSession, !isTransferring else { return }
        startListing(for: session.id, allowAutoSave: false)
    }

    private func startListing(for sessionID: UUID, allowAutoSave: Bool) {
        listingTask?.cancel()

        guard let client = activeTransport,
              var session = activeSession,
              session.id == sessionID else { return }

        session.isListing = true
        activeSession = session
        listingSeenIDs.removeAll()
        listingReceivedFirstBatch = false

        listingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let mode = try await client.streamPhotos(info: session.info) { [weak self] batchMode, batch in
                    await self?.handleListingBatch(batch, mode: batchMode, sessionID: sessionID)
                }

                guard !Task.isCancelled, self.activeSession?.id == sessionID else { return }
                if !self.listingReceivedFirstBatch {
                    self.photos = []
                    self.selectedIDs.removeAll()
                }
                self.activeSession?.mode = mode
                self.activeSession?.isListing = false
                self.rebuildSections()

                if allowAutoSave && mode == .cameraSelected && self.store.autoSavePushMode && !self.photos.isEmpty {
                    await self.downloadPhotos(self.photos, forceOverwrite: false, endSessionWhenDone: true)
                }
            } catch is CancellationError {
                if self.activeSession?.id == sessionID {
                    self.activeSession?.isListing = false
                }
            } catch {
                guard self.activeSession?.id == sessionID else { return }
                self.activeSession?.isListing = false
                if self.isDisconnectError(error) {
                    await self.teardownSession(
                        banner: StatusBanner(kind: .info, text: "Camera disconnected."),
                        notifyCamera: false
                    )
                } else {
                    self.banner = StatusBanner(kind: .failure, text: "Couldn't load photos from camera.")
                }
            }
        }
    }

    private func handleListingBatch(_ batch: [CameraPhoto], mode: TransferMode, sessionID: UUID) {
        guard activeSession?.id == sessionID else { return }
        if !listingReceivedFirstBatch {
            listingReceivedFirstBatch = true
            photos = []
            selectedIDs.removeAll()
            activeSession?.mode = mode
        }
        let unique = batch.filter { listingSeenIDs.insert($0.id).inserted }
        if !unique.isEmpty {
            photos.append(contentsOf: unique)
            rebuildSections()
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
        guard let scope = activeSession?.cameraScope else { return }
        let targets = displayedPhotos.filter { !store.isImported($0, cameraScope: scope) }
        selectedIDs = Set(targets.map(\.id))
    }

    func clearSelection() {
        selectedIDs.removeAll()
    }

    func cancelTransfer() {
        cancelTransferRequested = true
        transferTask?.cancel()
    }

    func downloadSelected() {
        let targets = displayedPhotos.filter { selectedIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        startTransferTask(items: targets, forceOverwrite: false, endSessionWhenDone: false)
    }

    func downloadVisible() {
        guard !displayedPhotos.isEmpty else { return }
        startTransferTask(items: displayedPhotos, forceOverwrite: false, endSessionWhenDone: false)
    }

    func downloadSingle(_ photo: CameraPhoto, forceOverwrite: Bool = true) {
        startTransferTask(items: [photo], forceOverwrite: forceOverwrite, endSessionWhenDone: false)
    }

    private func startTransferTask(items: [CameraPhoto], forceOverwrite: Bool, endSessionWhenDone: Bool) {
        guard !isTransferReserved, activeSession != nil else { return }
        transferTask = Task { [weak self] in
            await self?.downloadPhotos(items, forceOverwrite: forceOverwrite, endSessionWhenDone: endSessionWhenDone)
        }
    }

    /// Byte-level progress from an in-flight download; late callbacks for finished files are ignored.
    private func reportFileProgress(sessionID: UUID, photoID: String, received: Int64, fraction: Double) {
        guard activeSession?.id == sessionID,
              var progress = transferProgress,
              let previousBytes = inFlightBytes[photoID] else { return }
        inFlightBytes[photoID] = received
        inFlightFractions[photoID] = fraction
        transferMeter.add(max(0, received - previousBytes))
        progress.inFlightProgress = inFlightFractions.values.reduce(0, +)
        progress.bytesPerSecond = transferMeter.bytesPerSecond
        transferProgress = progress
    }

    func downloadPhotos(_ items: [CameraPhoto], forceOverwrite: Bool, endSessionWhenDone: Bool) async {
        guard !isTransferReserved,
              let session = activeSession,
              let client = activeTransport else { return }

        // Synchronously reserve transfer before the first await so double-taps cannot race.
        isTransferReserved = true
        cancelTransferRequested = false
        let sessionID = session.id

        defer {
            isTransferReserved = false
            transferTask = nil
            store.flushImportHistory()
        }

        do {
            try await saver.requestAccess()
        } catch {
            banner = StatusBanner(kind: .failure, text: error.localizedDescription)
            return
        }

        guard activeSession?.id == sessionID else { return }

        await CameraImageLoader.shared.setThrottled(true)
        defer { Task { await CameraImageLoader.shared.setThrottled(false) } }

        await client.beginTransfer(info: session.info)

        var acc = TransferProgress(
            total: items.count,
            completed: 0,
            skipped: 0,
            failed: 0,
            currentFilename: nil,
            inFlightProgress: 0,
            bytesPerSecond: nil
        )

        let quality = store.preferredQuality
        let skipExisting = store.skipAlreadySaved && !forceOverwrite

        var work: [(photo: CameraPhoto, url: URL)] = []
        for photo in items {
            if skipExisting && store.isImported(photo, cameraScope: session.cameraScope) {
                acc.skipped += 1
            } else if let resource = photo.bestResource(for: quality) {
                work.append((photo, resource.url))
            } else {
                acc.failed += 1
            }
        }

        inFlightFractions = [:]
        inFlightBytes = [:]
        transferMeter = ThroughputMeter()
        transferProgress = acc

        func publish() {
            acc.inFlightProgress = inFlightFractions.values.reduce(0, +)
            acc.bytesPerSecond = transferMeter.bytesPerSecond
            if activeSession?.id == sessionID {
                transferProgress = acc
            }
        }

        // Start with parallel downloads; if the camera chokes on a second connection, retry and go serial.
        var concurrency = Self.maxConcurrentDownloads
        var retried: Set<String> = []
        var disconnectedMidTransfer = false
        var transferredBytes = 0
        let startedAt = Date()
        let saver = self.saver

        await withTaskGroup(of: (photo: CameraPhoto, url: URL, result: Result<Int, Error>).self) { group in
            var next = 0
            var running = 0

            while true {
                while running < concurrency, next < work.count,
                      !cancelTransferRequested, !Task.isCancelled,
                      !disconnectedMidTransfer, activeSession?.id == sessionID {
                    let entry = work[next]
                    next += 1
                    running += 1
                    inFlightFractions[entry.photo.id] = 0
                    inFlightBytes[entry.photo.id] = 0
                    acc.currentFilename = entry.photo.title
                    publish()

                    group.addTask { [weak self] in
                        do {
                            let data = try await client.downloadData(from: entry.url) { progress in
                                Task { @MainActor in
                                    self?.reportFileProgress(
                                        sessionID: sessionID,
                                        photoID: entry.photo.id,
                                        received: progress.received,
                                        fraction: (progress.fraction ?? 0) * 0.9
                                    )
                                }
                            }
                            try await saver.saveJPEG(data, filename: entry.photo.title)
                            return (entry.photo, entry.url, .success(data.count))
                        } catch {
                            return (entry.photo, entry.url, .failure(error))
                        }
                    }
                }

                if running == 0 { break }
                guard let finished = await group.next() else { break }
                running -= 1
                inFlightFractions.removeValue(forKey: finished.photo.id)
                inFlightBytes.removeValue(forKey: finished.photo.id)

                switch finished.result {
                case .success(let byteCount):
                    store.markImported(finished.photo, cameraScope: session.cameraScope)
                    selectedIDs.remove(finished.photo.id)
                    acc.completed += 1
                    transferredBytes += byteCount
                case .failure(let error):
                    if error is CancellationError || (error as? URLError)?.code == .cancelled {
                        break
                    }
                    if error is PhotoSaveError {
                        acc.failed += 1
                        break
                    }
                    if isDisconnectError(error), !(await client.isAlive(info: session.info)) {
                        disconnectedMidTransfer = true
                        group.cancelAll()
                        break
                    }
                    if concurrency > 1, !retried.contains(finished.photo.id) {
                        TransferLog.logger.notice(
                            "\(finished.photo.title, privacy: .public) failed with parallel downloads (\(error.localizedDescription, privacy: .public)); retrying serially"
                        )
                        concurrency = 1
                        retried.insert(finished.photo.id)
                        work.append((finished.photo, finished.url))
                        break
                    }
                    acc.failed += 1
                }
                publish()
            }
        }

        let elapsed = Date().timeIntervalSince(startedAt)
        if transferredBytes > 0 {
            let megabytes = Double(transferredBytes) / 1_000_000
            TransferLog.logger.info(
                """
                transfer done: \(acc.completed, privacy: .public) files, \
                \(String(format: "%.1f", megabytes), privacy: .public) MB in \
                \(String(format: "%.1f", elapsed), privacy: .public) s, \
                \(String(format: "%.2f", megabytes / max(elapsed, 0.001)), privacy: .public) MB/s, \
                concurrency \(concurrency, privacy: .public)
                """
            )
        }

        inFlightFractions = [:]
        inFlightBytes = [:]
        store.flushImportHistory()
        rebuildSections()

        guard activeSession?.id == sessionID else {
            transferProgress = nil
            return
        }

        transferProgress = nil

        if disconnectedMidTransfer {
            let msg = acc.completed > 0
                ? "Saved \(acc.completed) of \(acc.total) before camera disconnected."
                : "Camera disconnected during transfer."
            await teardownSession(
                banner: StatusBanner(kind: acc.completed > 0 ? .warning : .info, text: msg),
                notifyCamera: false
            )
            return
        }

        var summaryParts = [
            acc.completed > 0 ? "Saved \(acc.completed)" : nil,
            acc.skipped > 0 ? "\(acc.skipped) already saved" : nil,
            acc.failed > 0 ? "\(acc.failed) failed" : nil
        ].compactMap { $0 }

        if cancelTransferRequested {
            summaryParts.append("cancelled")
        }

        let kind: StatusBanner.Kind
        if acc.failed > 0 && acc.completed == 0 {
            kind = .failure
        } else if acc.failed > 0 || cancelTransferRequested {
            kind = .warning
        } else {
            kind = .success
        }

        let summary = StatusBanner(
            kind: kind,
            text: summaryParts.isEmpty ? "Done." : summaryParts.joined(separator: " · ")
        )

        // Only auto-end the Push session if we didn't cancel and didn't fail every item.
        if endSessionWhenDone && !cancelTransferRequested && (acc.failed == 0 || acc.completed > 0) {
            await teardownSession(banner: summary, notifyCamera: true)
        } else {
            banner = summary
        }
    }

    func disconnect() {
        Task {
            await teardownSession(banner: nil, notifyCamera: true)
        }
    }

    // MARK: - Monitoring & Teardown

    private func startMonitoring(sessionID: UUID, client: any CameraTransport, info: CameraDeviceInfo) {
        stopMonitoring()

        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        pathMonitorSawInitial = false
        monitor.pathUpdateHandler = { [weak self] path in
            let isSatisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self, self.activeSession?.id == sessionID else { return }
                if !self.pathMonitorSawInitial {
                    self.pathMonitorSawInitial = true
                    return
                }
                guard !isSatisfied else { return }
                let alive = await client.isAlive(info: info)
                guard self.activeSession?.id == sessionID, !alive else { return }
                await self.teardownSession(
                    banner: StatusBanner(kind: .info, text: "Camera disconnected."),
                    notifyCamera: false
                )
            }
        }
        monitor.start(queue: DispatchQueue(label: "sh.dunkirk.shutterpp.wifi-monitor"))
        pathMonitor = monitor

        heartbeatTask = Task { [weak self] in
            var consecutiveMisses = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self, self.activeSession?.id == sessionID else { break }

                if self.isTransferring || self.activeSession?.isListing == true {
                    consecutiveMisses = 0
                    continue
                }

                let alive = await client.isAlive(info: info)
                guard !Task.isCancelled, self.activeSession?.id == sessionID else { break }

                if alive {
                    consecutiveMisses = 0
                } else {
                    consecutiveMisses += 1
                    if consecutiveMisses >= 2 {
                        await self.teardownSession(
                            banner: StatusBanner(kind: .info, text: "Camera disconnected."),
                            notifyCamera: false
                        )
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

    private func teardownSession(banner newBanner: StatusBanner?, notifyCamera: Bool) async {
        stopMonitoring()
        listingTask?.cancel()
        listingTask = nil
        cancelTransferRequested = true
        transferTask?.cancel()
        transferTask = nil

        let client = activeTransport
        let info = activeSession?.info
        let ssid = activeSSID

        // Clear UI state immediately so user isn't stuck waiting on a dead socket.
        activeSession = nil
        activeTransport = nil
        activeSSID = nil
        photos = []
        displayedSections = []
        displayedPhotos = []
        newPhotoCount = 0
        selectedIDs = []
        transferProgress = nil
        isTransferReserved = false
        phase = .idle
        banner = newBanner

        await CameraImageLoader.shared.resetForNewSession()

        // Send X_TransferEnd *before* releasing Wi-Fi so the camera actually receives it.
        if notifyCamera, let client, let info {
            await client.finishTransfer(info: info, success: true)
        }
        if let client {
            await client.close()
        }
        if let ssid {
            await wifi.leave(ssid: ssid)
        }
    }

    private static func makeTransport(for camera: SavedCamera) -> any CameraTransport {
        switch camera.vendor {
        case .sony:
            return SonySOAPClient(host: camera.host, port: camera.port)
        case .lumix:
            return LumixClient(host: camera.host, controlPort: camera.port)
        }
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
        if case CameraTransportError.unreachable = error {
            return true
        }
        return false
    }
}
