import Foundation

enum CameraVendor: String, Codable, Equatable, Hashable, CaseIterable {
    case sony
    case lumix

    var defaultHost: String {
        switch self {
        case .sony: return "192.168.122.1"
        case .lumix: return "192.168.54.1"
        }
    }

    var defaultPort: Int {
        switch self {
        case .sony: return 64321
        case .lumix: return 80
        }
    }

    var displayName: String {
        switch self {
        case .sony: return "Sony"
        case .lumix: return "Lumix"
        }
    }
}

struct SavedCamera: Identifiable, Codable, Equatable, Hashable {
    let id: UUID
    var name: String
    var ssid: String
    var password: String
    var vendor: CameraVendor
    var host: String
    var port: Int
    var lastConnected: Date?

    init(
        id: UUID = UUID(),
        name: String,
        ssid: String,
        password: String,
        vendor: CameraVendor = .sony,
        host: String? = nil,
        port: Int? = nil,
        lastConnected: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.ssid = ssid
        self.password = password
        self.vendor = vendor
        self.host = host ?? vendor.defaultHost
        self.port = port ?? vendor.defaultPort
        self.lastConnected = lastConnected
    }

    enum CodingKeys: String, CodingKey {
        case id, name, ssid, password, vendor, host, port, lastConnected
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        ssid = try c.decode(String.self, forKey: .ssid)
        password = try c.decodeIfPresent(String.self, forKey: .password) ?? ""
        vendor = try c.decodeIfPresent(CameraVendor.self, forKey: .vendor) ?? .sony
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? vendor.defaultHost
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? vendor.defaultPort
        lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected)
    }
}

struct CameraDeviceInfo: Equatable, Sendable {
    let displayName: String
    let modelName: String
    let vendor: CameraVendor
    let host: String
    let port: Int

    func withDisplayName(_ name: String) -> CameraDeviceInfo {
        CameraDeviceInfo(
            displayName: name,
            modelName: modelName,
            vendor: vendor,
            host: host,
            port: port
        )
    }
}

enum TransferMode: Equatable, Hashable, Sendable {
    case cameraSelected
    case browseAll

    var label: String {
        switch self {
        case .cameraSelected: return "Selected on Camera"
        case .browseAll: return "Camera Roll"
        }
    }
}

enum DownloadQuality: String, CaseIterable, Identifiable, Codable, Sendable {
    case original = "Original"
    case large = "2M / Large"
    case small = "Small"

    var id: String { rawValue }
}

enum ResourceVariant: Equatable, Hashable, Sendable {
    case thumbnail
    case small
    case large
    case original
    case raw
    case unknown
}

struct CameraPhotoResource: Equatable, Hashable, Sendable {
    let url: URL
    let variant: ResourceVariant
    let sizeBytes: Int?
    let resolution: String?
}

struct CameraPhoto: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let title: String
    let mode: TransferMode
    let folderName: String?
    let date: Date?
    let resources: [CameraPhotoResource]

    // Precomputed at parse time so SwiftUI scrolling never rescans resources or formats keys.
    let thumbnailURL: URL?
    let previewURL: URL?
    let estimatedBytes: Int?
    let resolutionLabel: String?
    let dayKey: String
    let itemDedupeKey: String

    init(
        id: String,
        title: String,
        mode: TransferMode,
        folderName: String?,
        date: Date?,
        resources: [CameraPhotoResource]
    ) {
        self.id = id
        self.title = title
        self.mode = mode
        self.folderName = folderName
        self.date = date
        self.resources = resources

        self.thumbnailURL = Self.pickThumbnail(from: resources)
        self.previewURL = Self.pickPreview(from: resources)
        let original = Self.pickResource(for: .original, from: resources)
        self.estimatedBytes = original?.sizeBytes
        self.resolutionLabel = original?.resolution
        self.dayKey = Self.computeDayKey(date: date, folderName: folderName, mode: mode)
        self.itemDedupeKey = "\(folderName ?? "")/\(title)/\(original?.sizeBytes ?? 0)"
    }

    func bestResource(for quality: DownloadQuality) -> CameraPhotoResource? {
        Self.pickResource(for: quality, from: resources)
    }

    var rawResource: CameraPhotoResource? {
        resources.first { $0.variant == .raw }
    }

    private static func pickThumbnail(from resources: [CameraPhotoResource]) -> URL? {
        resources.first(where: { $0.variant == .thumbnail })?.url
            ?? resources.first(where: { $0.variant == .small })?.url
            ?? resources.first?.url
    }

    private static func pickPreview(from resources: [CameraPhotoResource]) -> URL? {
        resources.first(where: { $0.variant == .small })?.url
            ?? resources.first(where: { $0.variant == .large })?.url
            ?? pickResource(for: .original, from: resources)?.url
    }

    private static func pickResource(
        for quality: DownloadQuality,
        from resources: [CameraPhotoResource]
    ) -> CameraPhotoResource? {
        switch quality {
        case .small:
            return resources.first(where: { $0.variant == .small })
                ?? resources.first(where: { $0.variant == .large })
                ?? resources.first(where: { $0.variant == .original })
                ?? resources.last
        case .large:
            return resources.first(where: { $0.variant == .large })
                ?? resources.first(where: { $0.variant == .original })
                ?? resources.last
        case .original:
            // Never let a thumbnail win even if it is the only resource with a `size` attribute.
            let nonThumbs = resources.filter { $0.variant != .thumbnail && $0.variant != .raw }
            if let explicitOrig = nonThumbs.first(where: { $0.variant == .original }) {
                return explicitOrig
            }
            if let largest = nonThumbs
                .filter({ ($0.sizeBytes ?? 0) > 0 })
                .max(by: { ($0.sizeBytes ?? 0) < ($1.sizeBytes ?? 0) }) {
                return largest
            }
            if let large = nonThumbs.first(where: { $0.variant == .large }) {
                return large
            }
            return nonThumbs.last ?? resources.last
        }
    }

    private static func computeDayKey(date: Date?, folderName: String?, mode: TransferMode) -> String {
        if let date {
            let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
            if let y = comps.year, let m = comps.month, let d = comps.day {
                return String(format: "%04d-%02d-%02d", y, m, d)
            }
        }
        if let folderName, !folderName.isEmpty {
            return folderName
        }
        return mode.label
    }
}

struct CameraContainer: Equatable, Sendable {
    let id: String
    let title: String
}

struct BrowsePage: Equatable, Sendable {
    let containers: [CameraContainer]
    let items: [CameraPhoto]
    let numberReturned: Int
    let totalMatches: Int
}

struct TransferProgress: Equatable, Sendable {
    var total: Int
    var completed: Int
    var skipped: Int
    var failed: Int
    var currentFilename: String?
    /// Summed fractional progress of files still downloading or saving (0...concurrency).
    var inFlightProgress: Double
    var bytesPerSecond: Double?

    var finishedCount: Int {
        completed + skipped + failed
    }

    var overallFraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, (Double(finishedCount) + inFlightProgress) / Double(total))
    }
}

/// Rolling transfer rate over the last few seconds, so the readout tracks the link rather than the whole session.
struct ThroughputMeter {
    private static let window: TimeInterval = 3
    private var samples: [(at: Date, bytes: Int64)] = []

    mutating func add(_ bytes: Int64, at now: Date = Date()) {
        samples.append((now, bytes))
        samples.removeAll { now.timeIntervalSince($0.at) > Self.window }
    }

    var bytesPerSecond: Double? {
        guard let first = samples.first, let last = samples.last else { return nil }
        let span = last.at.timeIntervalSince(first.at)
        guard span >= 0.5 else { return nil }
        let bytes = samples.dropFirst().reduce(Int64(0)) { $0 + $1.bytes }
        return Double(bytes) / span
    }
}

struct StatusBanner: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case success
        case info
        case warning
        case failure
    }

    let kind: Kind
    let text: String
}

enum PhotoDateFormatter {
    private static let dayKeyLock = NSLock()
    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let displayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    static func sectionTitle(for dayKey: String, fallbackMode: TransferMode) -> String {
        dayKeyLock.lock()
        defer { dayKeyLock.unlock() }
        if let date = dayKeyFormatter.date(from: dayKey) {
            if Calendar.current.isDateInToday(date) { return "Today" }
            if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
            return displayFormatter.string(from: date)
        }
        return dayKey.isEmpty ? fallbackMode.label : dayKey
    }

    static func parseCameraDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: trimmed) { return d }

        iso.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        if let d = iso.date(from: trimmed) { return d }

        dayKeyLock.lock()
        defer { dayKeyLock.unlock() }
        return dayKeyFormatter.date(from: String(trimmed.prefix(10)))
    }
}
