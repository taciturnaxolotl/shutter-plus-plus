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

    private static let camerasKey = "shutterpp.savedCameras.v1"
    private static let importedKey = "shutterpp.importedKeys.v1"
    private static let qualityKey = "shutterpp.quality.v1"
    private static let autoSaveKey = "shutterpp.autoSavePush.v1"
    private static let skipSavedKey = "shutterpp.skipSaved.v1"

    init() {
        load()
    }

    func upsertCamera(_ camera: SavedCamera) {
        if let idx = savedCameras.firstIndex(where: { $0.ssid == camera.ssid }) {
            var updated = camera
            updated.lastConnected = camera.lastConnected ?? savedCameras[idx].lastConnected
            savedCameras[idx] = updated
        } else {
            savedCameras.insert(camera, at: 0)
        }
        persistCameras()
    }

    func markConnected(ssid: String, friendlyName: String? = nil) {
        guard let idx = savedCameras.firstIndex(where: { $0.ssid == ssid }) else { return }
        savedCameras[idx].lastConnected = Date()
        // Only adopt the UPnP name if we don't already have a real camera name.
        if SonyXMLParser.isGenericName(savedCameras[idx].name),
           let friendlyName,
           !SonyXMLParser.isGenericName(friendlyName) {
            savedCameras[idx].name = friendlyName
        }
        persistCameras()
    }

    func removeCamera(_ camera: SavedCamera) {
        savedCameras.removeAll { $0.id == camera.id }
        persistCameras()
    }

    func dedupeKey(for photo: CameraPhoto) -> String {
        "\(photo.folderName)/\(photo.title)/\(photo.estimatedBytes ?? 0)"
    }

    func isImported(_ photo: CameraPhoto) -> Bool {
        importedKeys.contains(dedupeKey(for: photo))
    }

    func markImported(_ photo: CameraPhoto) {
        importedKeys.insert(dedupeKey(for: photo))
        UserDefaults.standard.set(Array(importedKeys), forKey: Self.importedKey)
    }

    func clearImportHistory() {
        importedKeys.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.importedKey)
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: Self.camerasKey),
           var decoded = try? JSONDecoder().decode([SavedCamera].self, from: data) {
            // Heal any saved cameras previously overwritten with generic UPnP names like "SonyMediaServer".
            var healed = false
            for idx in decoded.indices where SonyXMLParser.isGenericName(decoded[idx].name) {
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
