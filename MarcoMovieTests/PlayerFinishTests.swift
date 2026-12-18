import XCTest
@testable import MarcoMovie

/// 播放器收尾线单测：弹弹Play 签名/匹配、字幕双源解析、ZIP 解包、DLNA SOAP/描述解析。
final class PlayerFinishTests: XCTestCase {

    // MARK: 弹弹Play

    func testDanDanPlaySignatureDeterministic() {
        let a = DanDanPlayService.signature(appId: "app", timestamp: 1700000000,
                                            path: "/api/v2/search/episodes", appSecret: "secret")
        let b = DanDanPlayService.signature(appId: "app", timestamp: 1700000000,
                                            path: "/api/v2/search/episodes", appSecret: "secret")
        XCTAssertEqual(a, b)
        XCTAssertFalse(a.isEmpty)
        // 路径不同签名不同（防串用）
        let c = DanDanPlayService.signature(appId: "app", timestamp: 1700000000,
                                            path: "/api/v2/comment/1", appSecret: "secret")
        XCTAssertNotEqual(a, c)
    }

    func testEpisodeNumberExtraction() {
        XCTAssertEqual(DanDanPlayService.episodeNumber(from: "第7集"), 7)
        XCTAssertEqual(DanDanPlayService.episodeNumber(from: "第 12 话"), 12)
        XCTAssertEqual(DanDanPlayService.episodeNumber(from: "EP07"), 7)
        XCTAssertEqual(DanDanPlayService.episodeNumber(from: "07"), 7)
        XCTAssertNil(DanDanPlayService.episodeNumber(from: "剧场版"))
    }

    func testDanDanPlaySearchParseAndPick() {
        let json = """
        {"errorCode":0,"success":true,"animes":[
          {"animeId":1,"animeTitle":"漫长的季节","episodes":[
            {"episodeId":101,"episodeTitle":"第1集"},
            {"episodeId":107,"episodeTitle":"第7集"}]},
          {"animeId":2,"animeTitle":"漫长的季节 第二季","episodes":[
            {"episodeId":207,"episodeTitle":"第7集"}]}]}
        """
        let hits = DanDanPlayService.parseSearchResponse(Data(json.utf8))
        XCTAssertEqual(hits.count, 3)
        let picked = DanDanPlayService.pickHit(from: hits, episodeTitle: "第7集")
        XCTAssertEqual(picked?.id, 107) // 集数相等时片名更短者优先
    }

    func testDanmakuCommentJSONParse() {
        let json = """
        {"count":2,"comments":[
          {"cid":1,"p":"12.5,1,16777215,1001","m":"前方高能"},
          {"cid":2,"p":"30,5,16711680,1002","m":"顶部弹幕"}]}
        """
        let items = DanmakuParser.parseJSON(Data(json.utf8))
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].time, 12.5, accuracy: 0.001)
        XCTAssertEqual(items[0].mode, 1)
        XCTAssertEqual(items[1].mode, 5)
        XCTAssertEqual(items[1].color, 16711680)
    }

    // MARK: 字幕双源解析

    func testAssrtSearchAndDetailParse() {
        let search = """
        {"status":0,"sub":{"subs":[
          {"id":123,"native_name":"漫长的季节 简体","lang":{"desc":"简体中文"}}]}}
        """
        let hits = OnlineSubtitleService.parseAssrtSearch(Data(search.utf8))
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].provider, .assrt)
        XCTAssertEqual(hits[0].downloadId, "123")

        let detail = """
        {"status":0,"sub":{"subs":[{"id":123,"filelist":[
          {"f":"sub.srt","url":"https://example.com/sub.srt"},
          {"f":"readme.txt","url":"https://example.com/readme.txt"}]}]}}
        """
        let files = OnlineSubtitleService.parseAssrtDetail(Data(detail.utf8))
        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(files[0].name, "sub.srt")
    }

    func testOpenSubtitlesSearchParse() {
        let json = """
        {"data":[{"id":"1","attributes":{"language":"zh-cn","release":"The.Long.Season.S01E07",
          "files":[{"file_id":999,"file_name":"ep07.srt"}]}}]}
        """
        let hits = OnlineSubtitleService.parseOpenSubtitlesSearch(Data(json.utf8))
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].provider, .openSubtitles)
        XCTAssertEqual(hits[0].downloadId, "999")
        XCTAssertEqual(hits[0].language, "zh-cn")
    }

    func testZipExtractorStoredSubtitle() {
        // 构造最小 ZIP：stored 条目 sub.srt
        let content = Data("1\n00:00:01,000 --> 00:00:02,000\n你好\n".utf8)
        let zip = makeStoredZip(name: "sub.srt", content: content)
        let extracted = ZipExtractor.extractSubtitle(from: zip)
        XCTAssertEqual(extracted?.fileName, "sub.srt")
        XCTAssertEqual(extracted?.data, content)
        let cues = SubtitleParser.parse(data: extracted!.data, fileName: "sub.srt")
        XCTAssertEqual(cues.count, 1)
    }

    private func makeStoredZip(name: String, content: Data) -> Data {
        var out = Data()
        func u16(_ v: Int) { out.append(UInt8(v & 0xFF)); out.append(UInt8((v >> 8) & 0xFF)) }
        func u32(_ v: Int) {
            for shift in [0, 8, 16, 24] { out.append(UInt8((v >> shift) & 0xFF)) }
        }
        let nameBytes = Data(name.utf8)
        // 本地头
        u32(0x04034b50); u16(20); u16(0); u16(0); u16(0); u16(0)
        u32(0); u32(content.count); u32(content.count)
        u16(nameBytes.count); u16(0)
        out.append(nameBytes); out.append(content)
        let centralOffset = out.count
        // 中央目录
        u32(0x02014b50); u16(20); u16(20); u16(0); u16(0); u16(0); u16(0)
        u32(0); u32(content.count); u32(content.count)
        u16(nameBytes.count); u16(0); u16(0); u16(0); u16(0); u32(0); u32(0)
        out.append(nameBytes)
        let centralSize = out.count - centralOffset
        // EOCD
        u32(0x06054b50); u16(0); u16(0); u16(1); u16(1)
        u32(centralSize); u32(centralOffset); u16(0)
        return out
    }

    // MARK: DLNA

    func testDLNAControlURLParse() {
        let xml = """
        <?xml version="1.0"?><root><URLBase>http://192.168.1.50:8080/</URLBase>
        <device><friendlyName>客厅电视</friendlyName><serviceList>
        <service><serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
        <controlURL>/rc</controlURL></service>
        <service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
        <controlURL>/avt/control</controlURL></service>
        </serviceList></device></root>
        """
        let url = DLNACaster.avTransportControlURL(
            descriptionXML: xml, location: "http://192.168.1.50:8080/desc.xml")
        XCTAssertEqual(url, "http://192.168.1.50:8080/avt/control")
    }

    func testDLNASoapEnvelopeAndMetadata() {
        let envelope = DLNACaster.soapEnvelope(
            action: "SetAVTransportURI",
            body: "<InstanceID>0</InstanceID><CurrentURI>http://a/b.m3u8</CurrentURI>")
        XCTAssertTrue(envelope.contains("u:SetAVTransportURI"))
        XCTAssertTrue(envelope.contains("AVTransport:1"))
        let didl = DLNACaster.didlMetadata(url: "http://a/b.m3u8?x=1&y=2", title: "漫长的季节 第7集")
        XCTAssertTrue(didl.contains("application/vnd.apple.mpegurl"))
        XCTAssertTrue(didl.contains("&amp;")) // URL 已转义
        XCTAssertEqual(DLNACaster.formatHMS(3725), "01:02:05")
        XCTAssertEqual(DLNACaster.parseHMS("01:02:05"), 3725, accuracy: 0.001)
    }

    // MARK: 设置新字段编解码

    func testAppSettingsNewFieldsRoundTrip() throws {
        var settings = AppSettings()
        settings.dandanplayAppId = "appid"
        settings.dandanplayAppSecret = "secret"
        settings.assrtToken = "token"
        settings.openSubtitlesApiKey = "key"
        settings.openSubtitlesUsername = "user"
        settings.openSubtitlesPassword = "pass"
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(decoded, settings)
        // 落盘不得含明文密钥
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("\"secret\""))
        XCTAssertFalse(text.contains("\"pass\""))
    }
}
