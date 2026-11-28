import XCTest
@testable import ShutterPlusPlus

final class ShutterPlusPlusTests: XCTestCase {
    func testParseSonyW01CompactQR() {
        let payload = "W01:S:pOE1;P:AbCd1234;C:ILCE-6600;M:112233445566;"
        let parsed = CameraQRParser.parse(payload)
        XCTAssertEqual(parsed?.ssid, "DIRECT-pOE1:ILCE-6600")
        XCTAssertEqual(parsed?.password, "AbCd1234")
        XCTAssertEqual(parsed?.modelHint, "ILCE-6600")
        XCTAssertNil(parsed?.hostHint)
    }

    func testParseSonyW01QRWithFullSSID() {
        let payload = "W01:S:DIRECT-fE48:ILCE-6600;P:3f2a91c0;C:ILCE-6600;M:112233445566;"
        let parsed = CameraQRParser.parse(payload)
        XCTAssertEqual(parsed?.ssid, "DIRECT-fE48:ILCE-6600")
        XCTAssertEqual(parsed?.password, "3f2a91c0")
        XCTAssertEqual(parsed?.modelHint, "ILCE-6600")
        XCTAssertNil(parsed?.hostHint)
    }

    func testParseSonyW01QRWithIP() {
        let payload = "W01:S:DIRECT-fE48:ILCE-6600;P:3f2a91c0;C:192.168.122.1;M:direct;"
        let parsed = CameraQRParser.parse(payload)
        XCTAssertEqual(parsed?.ssid, "DIRECT-fE48:ILCE-6600")
        XCTAssertEqual(parsed?.password, "3f2a91c0")
        XCTAssertEqual(parsed?.modelHint, "ILCE-6600")
        XCTAssertEqual(parsed?.hostHint, "192.168.122.1")
    }

    func testParseStandardWiFiQR() {
        let payload = "WIFI:T:WPA;S:DIRECT-xyZ9:ILCE-6400;P:pass\\;word;;"
        let parsed = CameraQRParser.parse(payload)
        XCTAssertEqual(parsed?.ssid, "DIRECT-xyZ9:ILCE-6400")
        XCTAssertEqual(parsed?.password, "pass;word")
        XCTAssertEqual(parsed?.modelHint, "ILCE-6400")
    }

    func testParseDeviceDescription() {
        let xml = """
        <?xml version="1.0"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0">
          <device>
            <friendlyName>ILCE-6600</friendlyName>
            <modelName>ILCE-6600</modelName>
            <serviceList>
              <service>
                <serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType>
                <controlURL>/upnp/control/ContentDirectory</controlURL>
              </service>
              <service>
                <serviceType>urn:schemas-sony-com:service:XPushList:1</serviceType>
                <controlURL>/upnp/control/XPushList</controlURL>
              </service>
            </serviceList>
          </device>
        </root>
        """
        let info = SonyXMLParser.parseDeviceDescription(
            data: Data(xml.utf8),
            host: "192.168.122.1",
            port: 64321
        )
        XCTAssertEqual(info.friendlyName, "ILCE-6600")
        XCTAssertEqual(info.contentDirectoryControlPath, "/upnp/control/ContentDirectory")
        XCTAssertEqual(info.pushListControlPath, "/upnp/control/XPushList")
    }

    func testGenericUPnPNamesIgnored() {
        XCTAssertTrue(SonyXMLParser.isGenericName("SonyMediaServer"))
        XCTAssertTrue(SonyXMLParser.isGenericName("SonyImagingDevice"))
        XCTAssertTrue(SonyXMLParser.isGenericName("Sony Imaging Device"))
        XCTAssertFalse(SonyXMLParser.isGenericName("ILCE-6600"))
    }

    func testParseBrowseDoubleEncodedXML() throws {
        let inner = """
        &lt;DIDL-Lite xmlns=&quot;urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/&quot; xmlns:dc=&quot;http://purl.org/dc/elements/1.1/&quot;&gt;
          &lt;item id=&quot;0001&quot;&gt;
            &lt;dc:title&gt;DSC01234.JPG&lt;/dc:title&gt;
            &lt;dc:date&gt;2026-11-28T15:00:00&lt;/dc:date&gt;
            &lt;res protocolInfo=&quot;http-get:*:image/jpeg:DLNA.ORG_PN=JPEG_TN&quot;&gt;http://192.168.122.1:60151/TN_DSC01234.JPG&lt;/res&gt;
            &lt;res size=&quot;8421000&quot; resolution=&quot;6000x4000&quot; protocolInfo=&quot;http-get:*:image/jpeg:DLNA.ORG_PN=JPEG_LRG&quot;&gt;http://192.168.122.1:60151/DSC01234.JPG&lt;/res&gt;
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

        let page = try SonyXMLParser.parseBrowseResponse(data: Data(soap.utf8), folderName: "PushRoot")
        XCTAssertEqual(page.numberReturned, 1)
        XCTAssertEqual(page.totalMatches, 1)
        XCTAssertEqual(page.items.count, 1)
        let photo = try XCTUnwrap(page.items.first)
        XCTAssertEqual(photo.title, "DSC01234.JPG")
        XCTAssertEqual(photo.thumbnailURL?.lastPathComponent, "TN_DSC01234.JPG")
        XCTAssertEqual(photo.bestResource(for: .original)?.url.lastPathComponent, "DSC01234.JPG")
        XCTAssertEqual(photo.estimatedBytes, 8421000)
    }
}
