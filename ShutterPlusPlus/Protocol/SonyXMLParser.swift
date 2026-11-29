import Foundation

struct UPnPDeviceDescription: Equatable, Sendable {
    let info: CameraDeviceInfo
    let contentDirectoryControlPath: String
    let pushListControlPath: String
}

enum UPnPXMLParser {
    private static let genericNames: Set<String> = [
        "sonymediaserver",
        "sonyimagingdevice",
        "mediaserver",
        "imagingdevice",
        "sonycamera",
        "panasoniccamera",
        "dms"
    ]

    static func isGenericName(_ name: String) -> Bool {
        let collapsed = name.lowercased().filter { $0.isLetter || $0.isNumber }
        return collapsed.isEmpty || genericNames.contains(collapsed)
    }

    static func parseDeviceDescription(
        data: Data,
        vendor: CameraVendor,
        host: String,
        port: Int
    ) -> UPnPDeviceDescription {
        let delegate = DeviceDescParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()

        let resolvedName: String
        if !isGenericName(delegate.friendlyName) {
            resolvedName = delegate.friendlyName
        } else if !isGenericName(delegate.modelName) {
            resolvedName = delegate.modelName
        } else {
            resolvedName = "\(vendor.displayName) Camera"
        }

        let info = CameraDeviceInfo(
            displayName: resolvedName,
            modelName: delegate.modelName.isEmpty ? resolvedName : delegate.modelName,
            vendor: vendor,
            host: host,
            port: port
        )

        return UPnPDeviceDescription(
            info: info,
            contentDirectoryControlPath: normalizeControlPath(
                delegate.contentDirectoryControlURL ?? "/upnp/control/ContentDirectory"
            ),
            pushListControlPath: normalizeControlPath(
                delegate.pushListControlURL ?? "/upnp/control/XPushList"
            )
        )
    }

    static func parseBrowseResponse(
        data: Data,
        mode: TransferMode,
        folderName: String?
    ) throws -> BrowsePage {
        let outerDelegate = BrowseOuterParserDelegate()
        let outerParser = XMLParser(data: data)
        outerParser.delegate = outerDelegate
        guard outerParser.parse() else {
            throw CameraTransportError.xmlParseFailed(
                outerParser.parserError?.localizedDescription ?? "Invalid SOAP XML"
            )
        }

        let innerXML = outerDelegate.resultXML.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !innerXML.isEmpty, let innerData = innerXML.data(using: .utf8) else {
            return BrowsePage(
                containers: [],
                items: [],
                numberReturned: outerDelegate.numberReturned,
                totalMatches: outerDelegate.totalMatches
            )
        }

        let innerDelegate = DIDLLiteParserDelegate(mode: mode, folderName: folderName)
        let innerParser = XMLParser(data: innerData)
        innerParser.delegate = innerDelegate
        guard innerParser.parse() else {
            throw CameraTransportError.xmlParseFailed(
                innerParser.parserError?.localizedDescription ?? "Invalid DIDL-Lite XML"
            )
        }

        return BrowsePage(
            containers: innerDelegate.containers,
            items: innerDelegate.items,
            numberReturned: outerDelegate.numberReturned,
            totalMatches: outerDelegate.totalMatches
        )
    }

    static func classifyVariant(protocolInfo: String?, url: URL) -> ResourceVariant {
        let info = protocolInfo?.uppercased() ?? ""
        // Sony DLNA profiles + Panasonic CAM_* profiles
        if info.contains("CAM_RAW_JPG") { return .original }
        if info.contains("CAM_RAW") || url.pathExtension.uppercased() == "RW2" || url.pathExtension.uppercased() == "RAW" {
            return .raw
        }
        if info.contains("JPEG_TN") || info.contains("CAM_TN") { return .thumbnail }
        if info.contains("JPEG_SM") { return .small }
        if info.contains("CAM_LRGTN") { return .small }
        if info.contains("JPEG_LRG") { return .large }
        if info.contains("JPEG_ORG") || info.contains("CAM_ORG") { return .original }
        return .unknown
    }

    private static func normalizeControlPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"),
           let url = URL(string: trimmed) {
            return url.path
        }
        return trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
    }
}

// MARK: - XMLParser Delegates

private final class DeviceDescParserDelegate: NSObject, XMLParserDelegate {
    var friendlyName = ""
    var modelName = ""
    var contentDirectoryControlURL: String?
    var pushListControlURL: String?

    private var currentText = ""
    private var inService = false
    private var currentServiceType = ""
    private var currentControlURL = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""
        if stripNamespace(elementName) == "service" {
            inService = true
            currentServiceType = ""
            currentControlURL = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = stripNamespace(elementName)
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if inService {
            switch local {
            case "serviceType":
                currentServiceType = trimmed
            case "controlURL":
                currentControlURL = trimmed
            case "service":
                if currentServiceType.contains("ContentDirectory"), !currentControlURL.isEmpty {
                    contentDirectoryControlURL = currentControlURL
                } else if currentServiceType.contains("XPushList"), !currentControlURL.isEmpty {
                    pushListControlURL = currentControlURL
                }
                inService = false
            default:
                break
            }
        } else {
            switch local {
            case "friendlyName":
                if friendlyName.isEmpty { friendlyName = trimmed }
            case "modelName":
                if modelName.isEmpty { modelName = trimmed }
            default:
                break
            }
        }
        currentText = ""
    }
}

private final class BrowseOuterParserDelegate: NSObject, XMLParserDelegate {
    var resultXML = ""
    var numberReturned = 0
    var totalMatches = 0

    private var currentText = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = stripNamespace(elementName)
        switch local {
        case "Result":
            resultXML = currentText
        case "NumberReturned":
            numberReturned = Int(currentText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        case "TotalMatches":
            totalMatches = Int(currentText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        default:
            break
        }
        currentText = ""
    }
}

private final class DIDLLiteParserDelegate: NSObject, XMLParserDelegate {
    let mode: TransferMode
    let folderName: String?
    var containers: [CameraContainer] = []
    var items: [CameraPhoto] = []

    private enum Scope {
        case none
        case container
        case item
    }

    private var scope: Scope = .none
    private var currentText = ""

    private var activeID = ""
    private var activeTitle = ""
    private var activeDateString: String?
    private var activeResources: [CameraPhotoResource] = []
    private var activeResAttributes: [String: String]?

    init(mode: TransferMode, folderName: String?) {
        self.mode = mode
        self.folderName = folderName
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = stripNamespace(elementName)
        currentText = ""

        switch local {
        case "container":
            scope = .container
            activeID = attributeDict["id"] ?? UUID().uuidString
            activeTitle = ""
        case "item":
            scope = .item
            activeID = attributeDict["id"] ?? UUID().uuidString
            activeTitle = ""
            activeDateString = nil
            activeResources = []
        case "res":
            if scope == .item {
                activeResAttributes = attributeDict
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = stripNamespace(elementName)
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        switch scope {
        case .container:
            if local == "title" {
                activeTitle = trimmed
            } else if local == "container" {
                containers.append(CameraContainer(id: activeID, title: activeTitle.isEmpty ? activeID : activeTitle))
                scope = .none
            }
        case .item:
            switch local {
            case "title":
                activeTitle = trimmed
            case "date":
                if !trimmed.isEmpty { activeDateString = trimmed }
            case "res":
                if let attrs = activeResAttributes, let url = URL(string: trimmed) {
                    let variant = UPnPXMLParser.classifyVariant(protocolInfo: attrs["protocolInfo"], url: url)
                    activeResources.append(
                        CameraPhotoResource(
                            url: url,
                            variant: variant,
                            sizeBytes: attrs["size"].flatMap(Int.init),
                            resolution: attrs["resolution"]
                        )
                    )
                }
                activeResAttributes = nil
            case "item":
                if !activeResources.isEmpty {
                    items.append(
                        CameraPhoto(
                            id: activeID,
                            title: activeTitle.isEmpty ? activeID : activeTitle,
                            mode: mode,
                            folderName: folderName,
                            date: PhotoDateFormatter.parseCameraDate(activeDateString),
                            resources: activeResources
                        )
                    )
                }
                scope = .none
            default:
                break
            }
        case .none:
            break
        }
        currentText = ""
    }
}

private func stripNamespace(_ name: String) -> String {
    if let colon = name.lastIndex(of: ":") {
        return String(name[name.index(after: colon)...])
    }
    return name
}
