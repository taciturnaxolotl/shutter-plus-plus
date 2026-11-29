import Foundation

@MainActor
final class CameraStore: ObservableObject {
    @Published var savedCameras: [SavedCamera] = []
    @Published var preferredQuality: DownloadQuality = .original {
        didSet {
            UserDefaults.standard.set(preferredQuality.rawValue, forKey: Self.qualityKey)
        }
    }
    @Published var autoSavePushMode: Bool = true {
        didSet {
            UserDefaults.standard.set(autoSavePushMode, forKey: Self.autoSaveKey)
        }
    }
    @Published var skipAlreadySaved: Bool = true {
        didSet {
            UserDefaults.standard.set(skipAlreadySaved, forKey: Self.skipSavedKey)
        }
    }

    @Published private(set) var importedKeys: Set<String> = []
    private var importedDirty = false

    private static let camerasKey = "shutterpp.savedCameras.v1"
    private static let importedKey = "shutterpp.importedKeys.v2"
    private static let qualityKey = "shutterpp.quality.v1"
    private static let autoSaveKey = "shutterpp.autoSavePush.v1"
    private static let skipSavedKey = "shutterpp.skipSaved.v1"

    init() {
        load()
    }

    @discardableResult
    func upsertCamera(_ camera: SavedCamera) -> SavedCamera {
        if let idx = savedCameras.firstIndex(where: { $0.ssid == camera.ssid }) {
            // Preserve existing camera UUID and lastConnected on re-scan.
            let existing = savedCameras[idx]
            let merged = SavedCamera(
                id: existing.id,
                name: UPnPXMLParser.isGenericName(camera.name) ? existing.name : camera.name,
                ssid: camera.ssid,
                password: camera.password,
                vendor: camera.vendor,
                host: camera.host,
                port: camera.port,
                lastConnected: camera.lastConnected ?? existing.lastConnected
            )
            savedCameras[idx] = merged
            persistCameras()
            return merged
        } else {
            savedCameras.insert(camera, at: 0)
            persistCameras()
            return camera
        }
    }

    func markConnected(cameraID: UUID, resolvedName: String?) {
        guard let idx = savedCameras.firstIndex(where: { $0.id == cameraID }) else { return }
        savedCameras[idx].lastConnected = Date()
        if UPnPXMLParser.isGenericName(savedCameras[idx].name),
           let resolvedName,
           !UPnPXMLParser.isGenericName(resolvedName) {
            savedCameras[idx].name = resolvedName
        }
        persistCameras()
    }

    func removeCameras(at offsets: IndexSet) {
        let idsToRemove = Set(offsets.compactMap { savedCameras.indices.contains($0) ? savedCameras[$0].id : nil })
        savedCameras.removeAll { idsToRemove.contains($0.id) }
        persistCameras()
    }

    func dedupeKey(for photo: CameraPhoto, cameraScope: String) -> String {
        "\(cameraScope)::\(photo.itemDedupeKey)"
    }

    func isImported(_ photo: CameraPhoto, cameraScope: String) -> Bool {
        importedKeys.contains(dedupeKey(for: photo, cameraScope: cameraScope))
    }

    /// Marks imported in memory; call `flushImportHistory()` at batch boundaries so we avoid O(n^2) UserDefaults writes.
    func markImported(_ photo: CameraPhoto, cameraScope: String) {
        let key = dedupeKey(for: photo, cameraScope: cameraScope)
        if importedKeys.insert(key).inserted {
            importedDirty = true
        }
    }

    func flushImportHistory() {
        guard importedDirty else { return }
        importedDirty = false
        UserDefaults.standard.set(Array(importedKeys), forKey: Self.importedKey)
    }

    func clearImportHistory() {
        importedKeys.removeAll()
        importedDirty = false
        UserDefaults.standard.removeObject(forKey: Self.importedKey)
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: Self.camerasKey),
           var decoded = try? JSONDecoder().decode([SavedCamera].self, from: data) {
            var healed = false
            for idx in decoded.indices where UPnPXMLParser.isGenericName(decoded[idx].name) {
                if let colon = decoded[idx].ssid.firstIndex(of: ":") {
                    let model = String(decoded[idx].ssid[decoded[idx].ssid.index(after: colon)...])
                    if !model.isEmpty {
                        decoded[idx].name = model
                        healed = true
                    }
                }
            }
            savedCameras = decoded
            if healed { persistCameras() }
        }
        if let keys = UserDefaults.standard.stringArray(forKey: Self.importedKey) {
            importedKeys = Set(keys)
        }
        if let rawQuality = UserDefaults.standard.string(forKey: Self.qualityKey),
           let q = DownloadQuality(rawValue: rawQuality) {
            preferredQuality = q
        }
        if UserDefaults.standard.object(forKey: Self.autoSaveKey) != nil {
            autoSavePushMode = UserDefaults.standard.bool(forKey: Self.autoSaveKey)
        }
        if UserDefaults.standard.object(forKey: Self.skipSavedKey) != nil {
            skipAlreadySaved = UserDefaults.standard.bool(forKey: Self.skipSavedKey)
        }
    }

    private func persistCameras() {
        if let data = try? JSONEncoder().encode(savedCameras) {
            UserDefaults.standard.set(data, forKey: Self.camerasKey)
        }
    }
}
