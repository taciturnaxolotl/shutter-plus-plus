import XCTest
@testable import ShutterPlusPlus

final class ShutterPlusPlusTests: XCTestCase {
    func testParseSonyW01CompactQR() {
        let payload = "W01:S:pOE1;P:AbCd1234;C:ILCE-6600;M:112233445566;"
        let parsed = CameraQRParser.parse(payload)
        XCTAssertEqual(parsed?.ssid, "DIRECT-pOE1:ILCE-6600")
        XCTAssertEqual(parsed?.password, "AbCd1234")
        XCTAssertEqual(parsed?.modelHint, "ILCE-6600")
        XCTAssertEqual(parsed?.vendor, .sony)
        XCTAssertNil(parsed?.hostHint)
    }

    func testParseSonyW01CompactQRWithIPInC() {
        let payload = "W01:S:pOE1;P:AbCd1234;C:192.168.122.1;M:direct;"
        let parsed = CameraQRParser.parse(payload)
        XCTAssertEqual(parsed?.ssid, "DIRECT-pOE1")
        XCTAssertEqual(parsed?.hostHint, "192.168.122.1")
    }

    func testParseSonyW01QRWithFullSSID() {
        let payload = "W01:S:DIRECT-fE48:ILCE-6600;P:3f2a91c0;C:ILCE-6600;M:112233445566;"
        let parsed = CameraQRParser.parse(payload)
        XCTAssertEqual(parsed?.ssid, "DIRECT-fE48:ILCE-6600")
        XCTAssertEqual(parsed?.password, "3f2a91c0")
        XCTAssertEqual(parsed?.modelHint, "ILCE-6600")
        XCTAssertNil(parsed?.hostHint)
    }

    func testParseStandardWiFiQRWithEscapes() {
        let payload = "WIFI:T:WPA;S:DIRECT-xyZ9:ILCE-6400;P:pass\\;wo\\:rd;;"
        let parsed = CameraQRParser.parse(payload)
        XCTAssertEqual(parsed?.ssid, "DIRECT-xyZ9:ILCE-6400")
        XCTAssertEqual(parsed?.password, "pass;wo:rd")
        XCTAssertEqual(parsed?.modelHint, "ILCE-6400")
    }

    func testParseDeviceDescriptionNormalizesFullControlURL() {
        let xml = """
        <?xml version="1.0"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0">
          <device>
            <friendlyName>SonyMediaServer</friendlyName>
            <modelName>ILCE-6600</modelName>
            <serviceList>
              <service>
                <serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType>
                <controlURL>http://192.168.122.1:64321/upnp/control/ContentDirectory</controlURL>
              </service>
              <service>
                <serviceType>urn:schemas-sony-com:service:XPushList:1</serviceType>
                <controlURL>upnp/control/XPushList</controlURL>
              </service>
            </serviceList>
          </device>
        </root>
        """
        let desc = UPnPXMLParser.parseDeviceDescription(
            data: Data(xml.utf8),
            vendor: .sony,
            host: "192.168.122.1",
            port: 64321
        )
        XCTAssertEqual(desc.info.displayName, "ILCE-6600")
        XCTAssertEqual(desc.contentDirectoryControlPath, "/upnp/control/ContentDirectory")
        XCTAssertEqual(desc.pushListControlPath, "/upnp/control/XPushList")
    }

    func testGenericUPnPNamesExactMatch() {
        XCTAssertTrue(UPnPXMLParser.isGenericName("SonyMediaServer"))
        XCTAssertTrue(UPnPXMLParser.isGenericName("SonyImagingDevice"))
        XCTAssertTrue(UPnPXMLParser.isGenericName("Sony Imaging Device"))
        XCTAssertFalse(UPnPXMLParser.isGenericName("ILCE-6600"))
        XCTAssertFalse(UPnPXMLParser.isGenericName("ILCE-7M4 MediaServer"))
    }

    func testParseBrowseDoubleEncodedXMLAndOriginalSelection() throws {
        let inner = """
        &lt;DIDL-Lite xmlns=&quot;urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/&quot; xmlns:dc=&quot;http://purl.org/dc/elements/1.1/&quot;&gt;
          &lt;item id=&quot;0001&quot;&gt;
            &lt;dc:title&gt;Mom &amp;amp; Dad.JPG&lt;/dc:title&gt;
            &lt;dc:date&gt;2026-11-28T15:00:00&lt;/dc:date&gt;
            &lt;res size=&quot;90000&quot; protocolInfo=&quot;http-get:*:image/jpeg:DLNA.ORG_PN=JPEG_TN&quot;&gt;http://192.168.122.1:60151/TN_DSC01234.JPG&lt;/res&gt;
            &lt;res resolution=&quot;6000x4000&quot; protocolInfo=&quot;http-get:*:image/jpeg:DLNA.ORG_PN=JPEG_LRG&quot;&gt;http://192.168.122.1:60151/DSC01234.JPG&lt;/res&gt;
          &lt;/item&gt;
        &lt;/DIDL-Lite&gt;
        """
        let soap = """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
          <s:Body>
            <u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">
              <Result>\(inner)</Result>
              <NumberReturned>1</NumberReturned>
              <TotalMatches>0</TotalMatches>
            </u:BrowseResponse>
          </s:Body>
        </s:Envelope>
        """

        let page = try UPnPXMLParser.parseBrowseResponse(
            data: Data(soap.utf8),
            mode: .cameraSelected,
            folderName: nil
        )
        XCTAssertEqual(page.numberReturned, 1)
        XCTAssertEqual(page.totalMatches, 0)
        let photo = try XCTUnwrap(page.items.first)
        XCTAssertEqual(photo.title, "Mom & Dad.JPG")
        XCTAssertEqual(photo.dayKey, "2026-11-28")
        XCTAssertEqual(photo.thumbnailURL?.lastPathComponent, "TN_DSC01234.JPG")
        // Even though only TN has a `size` attribute, Original must pick JPEG_LRG, not TN.
        XCTAssertEqual(photo.bestResource(for: .original)?.url.lastPathComponent, "DSC01234.JPG")
    }

    func testNormalizedFilenamePreservesCaseInsensitiveExtensions() {
        XCTAssertEqual(PhotoLibrarySaver.normalizedFilename("DSC001.jpeg", defaultExtension: "JPG"), "DSC001.jpeg")
        XCTAssertEqual(PhotoLibrarySaver.normalizedFilename("DSC001.Jpg", defaultExtension: "JPG"), "DSC001.Jpg")
        XCTAssertEqual(PhotoLibrarySaver.normalizedFilename("P100001.RW2", defaultExtension: "JPG"), "P100001.RW2")
        XCTAssertEqual(PhotoLibrarySaver.normalizedFilename("DSC001", defaultExtension: "JPG"), "DSC001.JPG")
    }

    func testLumixAccessReplyParsing() {
        let ok = LumixClient.parseAccessReply("ok,DC-S5M2-1234,remote,0")
        XCTAssertEqual(ok.status, .ok)
        XCTAssertEqual(ok.modelName, "DC-S5M2-1234")

        let waiting = LumixClient.parseAccessReply("ok_under_research,GX80-ABCD,remote")
        XCTAssertEqual(waiting.status, .waitingApproval)
        XCTAssertEqual(waiting.modelName, "GX80-ABCD")

        let busy = LumixClient.parseAccessReply("err_already_connected")
        XCTAssertEqual(busy.status, .alreadyConnected)
    }

    func testParseLumixDIDLLiteWithRAWAndJPEG() throws {
        let inner = """
        &lt;DIDL-Lite xmlns=&quot;urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/&quot; xmlns:dc=&quot;http://purl.org/dc/elements/1.1/&quot;&gt;
          &lt;item id=&quot;1050634&quot;&gt;
            &lt;dc:title&gt;P1050634&lt;/dc:title&gt;
            &lt;res protocolInfo=&quot;http-get:*:image/jpeg:PANASONIC.COM_PN=CAM_TN&quot;&gt;http://192.168.54.1:50001/DT1050634.JPG&lt;/res&gt;
            &lt;res protocolInfo=&quot;http-get:*:image/jpeg:PANASONIC.COM_PN=CAM_LRGTN&quot;&gt;http://192.168.54.1:50001/DL1050634.JPG&lt;/res&gt;
            &lt;res size=&quot;5428736&quot; protocolInfo=&quot;http-get:*:image/jpeg:PANASONIC.COM_PN=CAM_RAW_JPG&quot;&gt;http://192.168.54.1:50001/DO1050634.JPG&lt;/res&gt;
            &lt;res size=&quot;19486208&quot; protocolInfo=&quot;http-get:*:application/octet-stream:PANASONIC.COM_PN=CAM_RAW&quot;&gt;http://192.168.54.1:50001/DO1050634.RW2&lt;/res&gt;
          &lt;/item&gt;
        &lt;/DIDL-Lite&gt;
        """
        let soap = """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
          <s:Body>
            <u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">
              <Result>\(inner)</Result>
              <NumberReturned>1</NumberReturned>
              <TotalMatches>1</TotalMatches>
            </u:BrowseResponse>
          </s:Body>
        </s:Envelope>
        """

        let page = try UPnPXMLParser.parseBrowseResponse(data: Data(soap.utf8), mode: .browseAll, folderName: nil)
        let photo = try XCTUnwrap(page.items.first)
        XCTAssertEqual(photo.thumbnailURL?.lastPathComponent, "DT1050634.JPG")
        XCTAssertEqual(photo.previewURL?.lastPathComponent, "DL1050634.JPG")
        XCTAssertEqual(photo.bestResource(for: .original)?.url.lastPathComponent, "DO1050634.JPG")
        XCTAssertEqual(photo.rawResource?.url.lastPathComponent, "DO1050634.RW2")
    }

    func testThroughputMeterUsesRollingWindow() {
        var meter = ThroughputMeter()
        let t0 = Date(timeIntervalSince1970: 0)
        meter.add(0, at: t0)
        XCTAssertNil(meter.bytesPerSecond)

        meter.add(1_000_000, at: t0.addingTimeInterval(1))
        meter.add(1_000_000, at: t0.addingTimeInterval(2))
        XCTAssertEqual(meter.bytesPerSecond ?? 0, 1_000_000, accuracy: 1)

        // Old fast samples age out, so the rate follows the current link speed.
        meter.add(250_000, at: t0.addingTimeInterval(6))
        meter.add(250_000, at: t0.addingTimeInterval(7))
        XCTAssertEqual(meter.bytesPerSecond ?? 0, 250_000, accuracy: 1)
    }
}
