import Foundation

struct SavedCamera: Identifiable, Codable, Equatable, Hashable {
    let id: UUID
    var name: String
    var ssid: String
    var password: String
    var host: String
    var port: Int
    var lastConnected: Date?

    init(
        id: UUID = UUID(),
        name: String,
        ssid: String,
        password: String,
        host: String = "192.168.122.1",
        port: Int = 64321,
        lastConnected: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.ssid = ssid
        self.password = password
        self.host = host
        self.port = port
        self.lastConnected = lastConnected
    }
}

struct CameraDeviceInfo: Equatable {
    let friendlyName: String
    let modelName: String
    let host: String
    let port: Int
    let contentDirectoryControlPath: String
    let pushListControlPath: String
}

enum TransferMode: String, Equatable {
    case push = "PushRoot"
    case pull = "PhotoRoot"

    var label: String {
        switch self {
        case .push: return "Camera-Selected"
        case .pull: return "Browse Camera"
        }
    }
}

enum DownloadQuality: String, CaseIterable, Identifiable, Codable {
    case original = "Original"
    case large = "2M / Large"
    case small = "Small"

    var id: String { rawValue }
}

struct CameraPhotoResource: Equatable, Hashable {
    let url: URL
    let sizeBytes: Int?
    let resolution: String?
    let protocolInfo: String?
}

struct CameraPhoto: Identifiable, Equatable, Hashable {
    let id: String
    let title: String
    let folderName: String
    let dateString: String?
    let resources: [CameraPhotoResource]

    var thumbnailURL: URL? {
        if let tn = resources.first(where: { $0.protocolInfo?.contains("JPEG_TN") == true }) {
            return tn.url
        }
        if let sm = resources.first(where: { $0.protocolInfo?.contains("JPEG_SM") == true }) {
            return sm.url
        }
        return resources.first?.url
    }

    var previewURL: URL? {
        if let sm = resources.first(where: { $0.protocolInfo?.contains("JPEG_SM") == true }) {
            return sm.url
        }
        if let lrg = resources.first(where: { $0.protocolInfo?.contains("JPEG_LRG") == true }) {
            return lrg.url
        }
        return bestResource(for: .original)?.url
    }

    func bestResource(for quality: DownloadQuality) -> CameraPhotoResource? {
        switch quality {
        case .small:
            if let sm = resources.first(where: { $0.protocolInfo?.contains("JPEG_SM") == true }) {
                return sm
            }
        case .large:
            if let lrg = resources.first(where: { $0.protocolInfo?.contains("JPEG_LRG") == true }) {
                return lrg
            }
        case .original:
            if let largest = resources
                .filter({ ($0.sizeBytes ?? 0) > 0 })
                .max(by: { ($0.sizeBytes ?? 0) < ($1.sizeBytes ?? 0) }) {
                return largest
            }
            if let lrg = resources.first(where: { $0.protocolInfo?.contains("JPEG_LRG") == true }) {
                return lrg
            }
        }
        return resources.last ?? resources.first
    }

    var estimatedBytes: Int? {
        bestResource(for: .original)?.sizeBytes
    }
}

struct CameraContainer: Equatable {
    let id: String
    let title: String
}

struct BrowsePage: Equatable {
    let containers: [CameraContainer]
    let items: [CameraPhoto]
    let numberReturned: Int
    let totalMatches: Int
}

struct TransferProgress: Equatable {
    var total: Int
    var completed: Int
    var skipped: Int
    var failed: Int
    var currentFilename: String?
    var currentFileProgress: Double

    var overallFraction: Double {
        guard total > 0 else { return 0 }
        let done = Double(completed + skipped + failed)
        return min(1.0, (done + currentFileProgress) / Double(total))
    }
}
