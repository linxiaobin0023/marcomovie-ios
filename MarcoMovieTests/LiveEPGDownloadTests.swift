import XCTest
@testable import MarcoMovie

/// 直播/EPG + m3u8 分片下载独立模块单测（纯解析/规划，无网络）。
final class LiveEPGDownloadTests: XCTestCase {

    // MARK: 直播频道表

    func testParseTXTLivePlaylist() {
        let text = """
        央视,#genre#
        CCTV1,https://a.example/cctv1.m3u8#https://b.example/cctv1.m3u8$备用
        CCTV2,https://a.example/cctv2.m3u8
        CCTV1,https://c.example/cctv1.m3u8
        卫视,#genre#
        湖南卫视,https://a.example/hunan.m3u8
        坏行没有逗号
        空频道,
        """
        let playlist = LivePlaylistParser.parse(text: text)
        XCTAssertEqual(playlist.groups.map(\.name), ["央视", "卫视"])
        XCTAssertEqual(playlist.channelCount, 3)
        let cctv1 = playlist.groups[0].channels[0]
        XCTAssertEqual(cctv1.name, "CCTV1")
        // 两条线路 + 同组同名合并的第三条，备注保留。
        XCTAssertEqual(cctv1.lines.count, 3)
        XCTAssertEqual(cctv1.lines[1].label, "备用")
    }

    func testParseM3ULivePlaylist() {
        let text = """
        #EXTM3U x-tvg-url="https://epg.example/guide.xml"
        #EXTINF:-1 tvg-id="CCTV1" tvg-logo="https://img.example/cctv1.png" group-title="央视",CCTV-1 综合
        #EXTVLCOPT:http-user-agent=TestUA/1.0
        #EXTVLCOPT:http-referrer=https://ref.example/
        https://a.example/cctv1.m3u8
        #EXTINF:-1 tvg-id="CCTV1" group-title="央视",CCTV-1 综合
        https://b.example/cctv1.m3u8
        #EXTINF:-1 group-title="卫视,高清",湖南卫视
        https://a.example/hunan.m3u8
        """
        let playlist = LivePlaylistParser.parse(text: text)
        XCTAssertEqual(playlist.epgURL, "https://epg.example/guide.xml")
        XCTAssertEqual(playlist.channelCount, 2)
        let cctv1 = playlist.groups[0].channels[0]
        XCTAssertEqual(cctv1.tvgId, "CCTV1")
        XCTAssertEqual(cctv1.logoURL, "https://img.example/cctv1.png")
        XCTAssertEqual(cctv1.lines.count, 2)
        XCTAssertEqual(cctv1.lines[0].headers["User-Agent"], "TestUA/1.0")
        XCTAssertEqual(cctv1.lines[0].headers["Referer"], "https://ref.example/")
        XCTAssertEqual(playlist.groups[1].name, "卫视,高清")
    }

    func testParseLiveSourceConfig() {
        let dict: [String: Any] = [
            "name": "直播组", "type": 0, "url": "live.txt",
            "epg": "https://epg.example/{name}/{date}",
            "logo": "https://img.example/{name}.png",
            "ua": "UA/2.0",
            "header": ["Referer": "https://ref.example/"],
        ]
        let config = LiveSourceConfig.parse(
            dict: dict, baseURL: URL(string: "https://cfg.example/dir/config.json"))
        XCTAssertEqual(config?.url, "https://cfg.example/dir/live.txt")
        XCTAssertEqual(config?.headers["User-Agent"], "UA/2.0")
        XCTAssertEqual(config?.headers["Referer"], "https://ref.example/")
        // 无 url 无内联频道 → 不可用，返回 nil 让调用方计数提示。
        XCTAssertNil(LiveSourceConfig.parse(dict: ["name": "空"], baseURL: nil))
    }

    // MARK: EPG

    func testEPGTemplateExpansion() {
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        let date = LiveEPG.parseTime("2026-12-22 20:00:00", on: Date(), timeZone: tz)!
        let url = LiveEPG.epgURL(template: "https://epg.example/{name}/{date}",
                                 channelName: "CCTV 1", date: date, timeZone: tz)
        XCTAssertEqual(url, "https://epg.example/CCTV%201/2026-12-22")
        XCTAssertTrue(LiveEPG.isPerChannelTemplate("https://e/{name}"))
        XCTAssertFalse(LiveEPG.isPerChannelTemplate("https://e/guide.xml"))
    }

    func testParseDiypEPGWithMidnightCrossing() {
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        let date = LiveEPG.parseTime("2026-12-22 12:00:00", on: Date(), timeZone: tz)!
        let json = """
        {"epg_data":[
          {"start":"08:00","end":"09:30","title":"早间新闻","desc":"d"},
          {"start":"23:30","end":"00:30","title":"深夜剧场"},
          {"start":"bad","end":"10:00","title":"坏数据"}
        ]}
        """
        let programs = LiveEPG.parseDiypJSON(Data(json.utf8), date: date, timeZone: tz)
        XCTAssertEqual(programs.count, 2)
        XCTAssertEqual(programs[0].title, "早间新闻")
        XCTAssertEqual(programs[1].end.timeIntervalSince(programs[1].start), 3600)
        let at = LiveEPG.parseTime("2026-12-22 08:45:00", on: Date(), timeZone: tz)!
        let (now, next) = LiveEPG.nowNext(programs, at: at)
        XCTAssertEqual(now?.title, "早间新闻")
        XCTAssertEqual(next?.title, "深夜剧场")
        XCTAssertEqual(now?.progress(at: at) ?? 0, 0.5, accuracy: 0.01)
    }

    func testParseXMLTV() {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <tv>
          <channel id="cctv1"><display-name>CCTV1</display-name></channel>
          <programme start="20261222080000 +0800" stop="20261222093000 +0800" channel="cctv1">
            <title>早间新闻</title><desc>简介</desc>
          </programme>
          <programme start="20261222093000 +0800" stop="20261222100000 +0800" channel="cctv1">
            <title>天气预报</title>
          </programme>
        </tv>
        """
        let table = LiveEPG.parseXMLTV(Data(xml.utf8))
        XCTAssertEqual(table["cctv1"]?.count, 2)
        XCTAssertEqual(table["CCTV1"]?.first?.title, "早间新闻")
        XCTAssertEqual(table["cctv1"]?.first?.desc, "简介")
        // +0800 08:00 == UTC 00:00
        let expected = Date(timeIntervalSince1970: 1_797_897_600) // 2026-12-22T00:00:00Z
        XCTAssertEqual(table["cctv1"]?.first?.start, expected)
    }

    func testCatchupURL() {
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        let start = LiveEPG.parseTime("2026-12-22 08:00:00", on: Date(), timeZone: tz)!
        let program = EPGProgram(title: "新闻", start: start,
                                 end: start.addingTimeInterval(3600))
        let query = LiveEPG.catchupURL(
            template: "?playseek={(b)yyyyMMddHHmmss}-{(e)yyyyMMddHHmmss}",
            liveURL: "https://a.example/cctv1.m3u8", program: program, timeZone: tz)
        XCTAssertEqual(query,
                       "https://a.example/cctv1.m3u8?playseek=20261222080000-20261222090000")
        let epoch = LiveEPG.catchupURL(
            template: "https://a.example/replay?begin={utc}&end={lutc}",
            liveURL: "https://a.example/cctv1.m3u8", program: program, timeZone: tz)
        XCTAssertEqual(epoch, "https://a.example/replay?begin=\(Int(start.timeIntervalSince1970))&end=\(Int(start.timeIntervalSince1970) + 3600)")
        XCTAssertNil(LiveEPG.catchupURL(template: nil, liveURL: "https://a/x.m3u8",
                                        program: program))
    }

    // MARK: m3u8 下载规划

    private let mediaPlaylist = """
    #EXTM3U
    #EXT-X-VERSION:3
    #EXT-X-TARGETDURATION:10
    #EXT-X-MEDIA-SEQUENCE:42
    #EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x0000000000000000000000000000002a
    #EXTINF:9.5,
    seg0.ts
    #EXT-X-DISCONTINUITY
    #EXTINF:10.0,
    https://cdn.example/seg1.png
    #EXT-X-KEY:METHOD=NONE
    #EXTINF:8.25,
    seg2.ts?token=abc
    #EXT-X-ENDLIST
    """

    func testPlanMediaPlaylist() throws {
        let plan = try HLSDownloadPlanner.plan(
            mediaPlaylist: mediaPlaylist,
            baseURL: URL(string: "https://vod.example/movie/index.m3u8")!)
        XCTAssertEqual(plan.segments.count, 3)
        XCTAssertEqual(plan.mediaSequenceStart, 42)
        XCTAssertEqual(plan.totalDuration, 27.75, accuracy: 0.001)
        XCTAssertTrue(plan.isEncrypted)
        XCTAssertEqual(plan.segments[0].url.absoluteString,
                       "https://vod.example/movie/seg0.ts")
        XCTAssertEqual(plan.segments[0].key?.uri?.absoluteString,
                       "https://vod.example/movie/key.bin")
        XCTAssertEqual(plan.segments[0].key?.iv?.last, 0x2a)
        XCTAssertTrue(plan.segments[1].discontinuityBefore)
        // 伪装 png 分片落盘改 .ts。
        XCTAssertEqual(plan.segments[1].localFileName, "seg_00001.ts")
        XCTAssertNil(plan.segments[2].key)
        let local = plan.localPlaylistText()
        XCTAssertTrue(local.contains("seg_00000.ts"))
        XCTAssertTrue(local.contains("#EXT-X-ENDLIST"))
        XCTAssertFalse(local.contains("EXT-X-KEY")) // 已解密落盘
    }

    func testPlanRejectsLiveAndSampleAES() {
        let live = """
        #EXTM3U
        #EXT-X-TARGETDURATION:6
        #EXTINF:6.0,
        live0.ts
        """
        XCTAssertThrowsError(try HLSDownloadPlanner.plan(
            mediaPlaylist: live, baseURL: URL(string: "https://a.example/live.m3u8")!)) {
            XCTAssertEqual($0 as? HLSDownloadError, .liveNotDownloadable)
        }
        let sampleAES = """
        #EXTM3U
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="key.bin"
        #EXTINF:6.0,
        seg0.ts
        #EXT-X-ENDLIST
        """
        XCTAssertThrowsError(try HLSDownloadPlanner.plan(
            mediaPlaylist: sampleAES, baseURL: URL(string: "https://a.example/v.m3u8")!)) {
            XCTAssertEqual($0 as? HLSDownloadError, .unsupportedEncryption("SAMPLE-AES"))
        }
        XCTAssertThrowsError(try HLSDownloadPlanner.plan(
            mediaPlaylist: "not a playlist",
            baseURL: URL(string: "https://a.example/v.m3u8")!)) {
            XCTAssertEqual($0 as? HLSDownloadError, .notM3U8)
        }
    }

    func testPlanByteRangeAndMap() throws {
        let text = """
        #EXTM3U
        #EXT-X-TARGETDURATION:6
        #EXT-X-MAP:URI="init.mp4",BYTERANGE="800@0"
        #EXTINF:6.0,
        #EXT-X-BYTERANGE:1000@800
        movie.m4s
        #EXTINF:6.0,
        #EXT-X-BYTERANGE:1000
        movie.m4s
        #EXT-X-ENDLIST
        """
        let plan = try HLSDownloadPlanner.plan(
            mediaPlaylist: text, baseURL: URL(string: "https://a.example/v/index.m3u8")!)
        XCTAssertEqual(plan.segments[0].byteRange?.offset, 800)
        // 第二分片偏移缺省接续 800+1000。
        XCTAssertEqual(plan.segments[1].byteRange?.offset, 1800)
        XCTAssertEqual(plan.segments[0].mapByteRange?.length, 800)
        XCTAssertTrue(plan.localPlaylistText().contains("#EXT-X-MAP:URI=\"init_"))
    }

    func testChooseVariant() {
        let master = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360
        low/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2"
        mid/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1920x1080
        high/index.m3u8
        """
        let variants = HLSDownloadPlanner.parseVariants(
            master, baseURL: URL(string: "https://a.example/master.m3u8")!)
        XCTAssertEqual(variants.count, 3)
        XCTAssertEqual(variants[1].codecs, "avc1.64001f,mp4a.40.2")
        XCTAssertEqual(HLSDownloadPlanner.chooseVariant(variants, maxBandwidth: nil)?
            .resolution, "1920x1080")
        XCTAssertEqual(HLSDownloadPlanner.chooseVariant(variants, maxBandwidth: 3_000_000)?
            .resolution, "1280x720")
        // 上限低于全部码率时取最低路保能下完。
        XCTAssertEqual(HLSDownloadPlanner.chooseVariant(variants, maxBandwidth: 100_000)?
            .resolution, "640x360")
    }

    func testManifestProgressAndRemaining() throws {
        var manifest = HLSDownloadManifest(
            id: UUID(), title: "测试", sourceURL: "https://a.example/v.m3u8",
            createdAt: Date(), segmentCount: 4, completedIndexes: [0, 2],
            downloadedBytes: 100, state: "paused", localPlaylistFileName: "index.m3u8")
        XCTAssertEqual(manifest.progress, 0.5, accuracy: 0.001)
        XCTAssertEqual(manifest.remainingIndexes, [1, 3])
        XCTAssertFalse(manifest.isComplete)
        manifest.markCompleted(1, bytes: 50)
        manifest.markCompleted(1, bytes: 50) // 重复标记不重复计字节
        XCTAssertEqual(manifest.downloadedBytes, 150)
        manifest.markCompleted(3, bytes: 50)
        XCTAssertTrue(manifest.isComplete)
        // Codable 往返（续传清单落盘）。
        let data = try JSONEncoder().encode(manifest)
        XCTAssertEqual(try JSONDecoder().decode(HLSDownloadManifest.self, from: data),
                       manifest)
    }

    func testSequenceIV() {
        let iv = HLSDownloadPlanner.sequenceIV(mediaSequence: 42)
        XCTAssertEqual(iv.count, 16)
        XCTAssertEqual(iv.last, 42)
        XCTAssertTrue(iv.prefix(15).allSatisfy { $0 == 0 })
    }

    func testDecryptAES128CBC() {
        // openssl 向量：key=000102…0f iv=101112…1f
        // 明文 "MarcoMovie HLS segment!"（PKCS7 填充至 32 字节）
        func hexData(_ hex: String) -> Data {
            var data = Data()
            var index = hex.startIndex
            while index < hex.endIndex {
                let next = hex.index(index, offsetBy: 2)
                data.append(UInt8(hex[index..<next], radix: 16)!)
                index = next
            }
            return data
        }
        let plain = HLSDownloadEngine.decryptAES128CBC(
            hexData("3a1f6dcecb47b06d0a432666552db033f3ade931fd89cd77e80ceba8722c03a2"),
            key: hexData("000102030405060708090a0b0c0d0e0f"),
            iv: hexData("101112131415161718191a1b1c1d1e1f"))
        XCTAssertEqual(plain.flatMap { String(data: $0, encoding: .utf8) },
                       "MarcoMovie HLS segment!")
        XCTAssertNil(HLSDownloadEngine.decryptAES128CBC(
            Data([1, 2, 3]), key: hexData("000102030405060708090a0b0c0d0e0f"),
            iv: hexData("101112131415161718191a1b1c1d1e1f")))
    }

    func testSanitizedDirectoryName() {
        XCTAssertEqual(HLSDownloadPlanner.sanitizedDirectoryName("a/b:c*d"),
                       "a_b_c_d")
        XCTAssertEqual(HLSDownloadPlanner.sanitizedDirectoryName("  "), "未命名下载")
        XCTAssertEqual(HLSDownloadPlanner.sanitizedDirectoryName(".."), "未命名下载")
    }

    // MARK: - 接线（SubscriptionParser lives / DownloadRecord hls）

    func testSubscriptionParserImportsLives() throws {
        let subId = UUID()
        let json = """
        { "sites": [{ "key": "a", "name": "源A", "type": 1,
                      "api": "https://example.com/vod" }],
          "lives": [
            { "name": "央视", "type": 0, "url": "./live.txt",
              "epg": "https://example.com/epg/{name}/{date}", "ua": "UA/1.0" },
            { "name": "坏条目" },
            "not-an-object"
          ] }
        """
        let parsed = try SubscriptionParser.parse(
            text: json,
            baseURL: URL(string: "https://example.com/config/tvbox.json"),
            subscriptionId: subId)
        XCTAssertEqual(parsed.livesCount, 3)
        XCTAssertEqual(parsed.liveSources.count, 1)
        XCTAssertEqual(parsed.skippedLiveCount, 2)
        XCTAssertEqual(parsed.liveSources[0].subscriptionId, subId)
        XCTAssertEqual(parsed.liveSources[0].url, "https://example.com/config/live.txt")
        XCTAssertEqual(parsed.liveSources[0].headers["User-Agent"], "UA/1.0")
        XCTAssertTrue(parsed.noticeSuffix.contains("直播 1 组已导入"))
        XCTAssertTrue(parsed.noticeSuffix.contains("跳过无法识别的直播 2 组"))
    }

    func testLiveOnlySubscriptionImports() throws {
        let json = """
        { "lives": [{ "name": "直播", "url": "https://example.com/live.m3u" }] }
        """
        let parsed = try SubscriptionParser.parse(
            text: json, baseURL: nil, subscriptionId: UUID())
        XCTAssertTrue(parsed.sites.isEmpty)
        XCTAssertEqual(parsed.liveSources.count, 1)
    }

    func testHLSDownloadRecordCodableRoundTrip() throws {
        let record = DownloadRecord(
            title: "剧集 第1集", url: "https://example.com/a.m3u8",
            state: "downloading", fileName: "剧集-abc12345/index.m3u8",
            kind: "hls", notice: "已选码率 2000 kbps（共 3 路）")
        XCTAssertTrue(record.isHLS)
        XCTAssertFalse(record.isTorrent)
        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(DownloadRecord.self, from: data)
        XCTAssertEqual(decoded, record)
        // 旧数据（无 kind/notice）仍可解码。
        let legacy = #"{"id":"\#(UUID().uuidString)","title":"t","url":"u","state":"completed","progress":1,"createdAt":0}"#
        let old = try JSONDecoder().decode(DownloadRecord.self, from: Data(legacy.utf8))
        XCTAssertFalse(old.isHLS)
        XCTAssertNil(old.notice)
    }

    func testLiveSourceConfigLegacyDecode() throws {
        // 旧 store.json 无 subscriptionId 字段：解码回落 nil 不丢组。
        let legacy = #"{"id":"\#(UUID().uuidString)","name":"央视","type":0,"url":"https://example.com/live.txt","headers":{},"inlineGroups":[]}"#
        let decoded = try JSONDecoder().decode(LiveSourceConfig.self, from: Data(legacy.utf8))
        XCTAssertNil(decoded.subscriptionId)
        XCTAssertEqual(decoded.name, "央视")
    }
}
