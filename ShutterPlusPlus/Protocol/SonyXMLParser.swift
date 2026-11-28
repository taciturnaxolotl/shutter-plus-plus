import Foundation

enum SonyXMLParser {
    // MARK: - Device Description (DmsDescPush.xml)

    static func parseDeviceDescription(data: Data, host: String, port: Int) -> CameraDeviceInfo {
        let delegate = DeviceDescParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()

        let resolvedName: String
        if !delegate.friendlyName.isEmpty && !isGenericName(delegate.friendlyName) {
            resolvedName = delegate.friendlyName
        } else if !delegate.modelName.isEmpty && !isGenericName(delegate.modelName) {
            resolvedName = delegate.modelName
        } else {
            resolvedName = "Sony Camera"
        }

        return CameraDeviceInfo(
            friendlyName: resolvedName,
            modelName: delegate.modelName.isEmpty ? resolvedName : delegate.modelName,
            host: host,
            port: port,
            contentDirectoryControlPath: normalizeControlPath(
                delegate.contentDirectoryControlURL ?? "/upnp/control/ContentDirectory"
            ),
            pushListControlPath: normalizeControlPath(
                delegate.pushListControlURL ?? "/upnp/control/XPushList"
            )
        )
    }

    static func isGenericName(_ name: String) -> Bool {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty
            || normalized.contains("mediaserver")
            || normalized.contains("media server")
            || normalized.contains("imaging device")
            || normalized == "sony camera"
            || normalized == "dms"
    }

    private static func normalizeControlPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"),
           let url = URL(string: trimmed) {
            return url.path
        }
        return trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
    }

    // MARK: - ContentDirectory#Browse Response

    static func parseBrowseResponse(data: Data, folderName: String) throws -> BrowsePage {
        let outerDelegate = BrowseOuterParserDelegate()
        let outerParser = XMLParser(data: data)
        outerParser.delegate = outerDelegate
        guard outerParser.parse() else {
            throw SonyCameraError.xmlParseFailed(outerParser.parserError?.localizedDescription ?? "Invalid SOAP XML")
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

        let innerDelegate = DIDLLiteParserDelegate(folderName: folderName)
        let innerParser = XMLParser(data: innerData)
        innerParser.delegate = innerDelegate
        guard innerParser.parse() else {
            throw SonyCameraError.xmlParseFailed(innerParser.parserError?.localizedDescription ?? "Invalid DIDL-Lite XML")
        }

        return BrowsePage(
            containers: innerDelegate.containers,
            items: innerDelegate.items,
            numberReturned: outerDelegate.numberReturned,
            totalMatches: outerDelegate.totalMatches
        )
    }
}

// MARK: - XMLParser Delegates

private final class DeviceDescParserDelegate: NSObject, XMLParserDelegate {
    var friendlyName = ""
    var modelName = ""
    var contentDirectoryControlURL: String?
    var pushListControlURL: String?

    private var currentElement = ""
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
        let local = stripNamespace(elementName)
        currentElement = local
        currentText = ""
        if local == "service" {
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
    let folderName: String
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
    private var activeDate: String?
    private var activeResources: [CameraPhotoResource] = []
    private var activeResAttributes: [String: String]?

    init(folderName: String) {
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
            activeDate = nil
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
                if !trimmed.isEmpty { activeDate = trimmed }
            case "res":
                if let attrs = activeResAttributes, let url = URL(string: trimmed) {
                    let size = attrs["size"].flatMap(Int.init)
                    let resolution = attrs["resolution"]
                    let proto = attrs["protocolInfo"]
                    activeResources.append(
                        CameraPhotoResource(url: url, sizeBytes: size, resolution: resolution, protocolInfo: proto)
                    )
                }
                activeResAttributes = nil
            case "item":
                if !activeResources.isEmpty {
                    items.append(
                        CameraPhoto(
                            id: activeID,
                            title: activeTitle.isEmpty ? activeID : activeTitle,
                            folderName: folderName,
                            dateString: activeDate,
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
