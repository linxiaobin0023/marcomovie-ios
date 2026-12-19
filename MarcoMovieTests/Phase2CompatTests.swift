import XCTest
import JavaScriptCore
@testable import MarcoMovie

/// Phase 2 专项单测：
/// - CSP 本地代理 proxy:// URL 改写与 -1 端口拦截
/// - 网盘凭据桥接（提取 / 沙盒落盘 / 增量删除清理）
/// - SubscriptionParser parses 解析与 SubscriptionRecord 向后兼容解码
/// - PlayParseResolver 官站判定 / flag 排序 / URL 拼装 / JSON 响应解析
/// - DrpyEngine 区分完整 drpy2 宿主与纯 rule 规则 + JSC 补丁 + drpy-host fetch_params.headers
/// - Python Crypto.Cipher.ARC4 标准测试向量（MM_PYTHON_ENGINE 启用时）
final class Phase2CompatTests: XCTestCase {

    // MARK: - 1. CSP proxy:// 改写

    func testCspProxySchemeRewritesWhenPortAvailableAndRejectsInvalidPort() throws {
        let ep = PlayEpisode(id: "1", title: "1", urlHint: "x")

        let proxyJSON = #"{"parse":0,"url":"proxy://do=quark&id=abc+123"}"#
        // 无代理端口时仍拒收
        XCTAssertThrowsError(try CspResultParser.parsePlay(json: proxyJSON, episode: ep, localProxyPort: nil))
        // 有代理端口时改写为 127.0.0.1:<port>/proxy?...
        let rewritten = try CspResultParser.parsePlay(json: proxyJSON, episode: ep, localProxyPort: 9978)
        XCTAssertEqual(rewritten.url, "http://127.0.0.1:9978/proxy?do=quark&id=abc+123")

        XCTAssertEqual(
            CspResultParser.rewriteProxyScheme("proxy://?do=hanju&id=9", port: 9979),
            "http://127.0.0.1:9979/proxy?do=hanju&id=9"
        )
        XCTAssertEqual(
            CspResultParser.rewriteProxyScheme("proxy://fish/stream?id=7", port: 9978),
            "http://127.0.0.1:9978/proxy/fish/stream?id=7"
        )

        // 即使 localProxyPort 已就绪，127.0.0.1:-1 占位依然拒绝
        let badPort = #"{"parse":0,"url":"http://127.0.0.1:-1/proxy?do=quark"}"#
        XCTAssertThrowsError(try CspResultParser.parsePlay(json: badPort, episode: ep, localProxyPort: 9978)) { error in
            XCTAssertTrue(error.localizedDescription.contains("本地代理"))
        }

        // jx=1 与 flag 透传到 PlaySniffNeeded
        let jxJSON = #"{"parse":0,"jx":1,"url":"https://www.iqiyi.com/v_test.html","danmaku":"https://dm.test/1.xml"}"#
        let epFlag = PlayEpisode(id: "2", title: "2", urlHint: "x", flag: "爱奇艺")
        XCTAssertThrowsError(try CspResultParser.parsePlay(json: jxJSON, episode: epFlag, localProxyPort: 9978)) { error in
            let sniff = error as? PlaySniffNeeded
            XCTAssertEqual(sniff?.jx, true)
            XCTAssertEqual(sniff?.flag, "爱奇艺")
            XCTAssertEqual(sniff?.danmakuURL, "https://dm.test/1.xml")
        }
    }

    // MARK: - 2. 网盘凭据桥接

    func testCloudCookieBridgeExtractWriteAndClear() throws {
        CspCloudCookieBridge.resetTrackingForTests()
        defer { CspCloudCookieBridge.resetTrackingForTests() }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mm-cloud-bridge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let accounts: [CloudAccount] = [
            CloudAccount(kind: .quark, name: "夸克", secrets: ["cookie": "qk_cookie_val"]),
            CloudAccount(kind: .baidu, name: "百度", secrets: ["cookie": "plain_bduss_val"]),
            CloudAccount(kind: .pan115, name: "115", secrets: ["cookie": "UID=1;CID=2"]),
            CloudAccount(kind: .aliyun, name: "阿里", secrets: ["refreshToken": "ali_ref_tok"]),
            CloudAccount(kind: .emby, name: "Emby", secrets: ["token": "should_ignore"])
        ]
        let extracted = CspCloudCookieBridge.extractSecrets(from: accounts)
        XCTAssertEqual(extracted["quark"], "qk_cookie_val")
        XCTAssertEqual(extracted["baidu"], "BDUSS=plain_bduss_val")
        XCTAssertEqual(extracted["pan115"], "UID=1;CID=2")
        XCTAssertEqual(extracted["aliyun"], "ali_ref_tok")
        XCTAssertNil(extracted["emby"])

        CspCloudCookieBridge.sync(accounts: accounts, workDir: tmpDir)
        let qkFile = tmpDir.appendingPathComponent("external/TV/quark_cookie.txt")
        let bdFile = tmpDir.appendingPathComponent("files/baidu.txt")
        let aliFile = tmpDir.appendingPathComponent("external/AiWex/aliyun.txt")
        XCTAssertEqual(try String(contentsOf: qkFile, encoding: .utf8), "qk_cookie_val")
        XCTAssertEqual(try String(contentsOf: bdFile, encoding: .utf8), "BDUSS=plain_bduss_val")
        XCTAssertEqual(try String(contentsOf: aliFile, encoding: .utf8), "ali_ref_tok")

        // 删除夸克账号后应清理对应沙盒文件，保留其他网盘文件
        let remaining = accounts.filter { $0.kind != .quark }
        CspCloudCookieBridge.sync(accounts: remaining, workDir: tmpDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: qkFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bdFile.path))
    }

    // MARK: - 3. 订阅 parses 解析与模型兼容

    func testSubscriptionParserParsesAndRecordBackwardCompat() throws {
        let json = #"""
        {
          "sites": [
            {"key": "s1", "name": "测试", "type": 1, "api": "https://cms.test/api"}
          ],
          "parses": [
            {"name": "聚合", "type": 3, "url": "Web"},
            {"name": "王", "type": 1, "url": "https://jx.test/api?url=",
             "ext": {"header": {"User-Agent": "TestUA"}, "flag": ["iqiyi", "qq"]}},
            {"name": "虾米", "type": 0, "url": "https://web.test/?url="}
          ]
        }
        """#
        let parsed = try SubscriptionParser.parse(text: json, baseURL: nil, subscriptionId: UUID())
        XCTAssertEqual(parsed.parsesCount, 3)
        XCTAssertEqual(parsed.parses.count, 2)
        XCTAssertEqual(parsed.parses[0].name, "王")
        XCTAssertEqual(parsed.parses[0].type, 1)
        XCTAssertEqual(parsed.parses[0].headers["User-Agent"], "TestUA")
        XCTAssertEqual(parsed.parses[0].flags, ["iqiyi", "qq"])
        XCTAssertEqual(parsed.parses[1].type, 0)

        // 旧版 SubscriptionRecord JSON（无 parses 字段）应向后兼容解码为空数组
        let legacyJSON = #"""
        {"id":"11111111-1111-1111-1111-111111111111","url":"https://sub.test/1.json","name":"旧订阅","siteCount":5}
        """#
        let decoded = try JSONDecoder().decode(SubscriptionRecord.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.name, "旧订阅")
        XCTAssertTrue(decoded.parses.isEmpty)
    }

    // MARK: - 4. PlayParseResolver 纯逻辑

    func testPlayParseResolverRankingAndJSONParsing() throws {
        XCTAssertTrue(PlayParseResolver.isOfficialPlatformURL("https://www.iqiyi.com/v_123.html"))
        XCTAssertTrue(PlayParseResolver.isOfficialPlatformURL("https://v.qq.com/x/cover/abc.html"))
        XCTAssertFalse(PlayParseResolver.isOfficialPlatformURL("https://cdn.example.com/live.m3u8"))

        let p1 = ParseConfig(name: "优酷专解", type: 1, url: "https://a.test/?url=", flags: ["youku"])
        let p2 = ParseConfig(name: "通用解", type: 1, url: "https://b.test/?url=")
        let p3 = ParseConfig(name: "爱奇艺专解", type: 1, url: "https://c.test/?url=", flags: ["iqiyi"])
        let ranked = PlayParseResolver.rankParses([p1, p2, p3], flag: "EasyTV-iqiyi", type: 1)
        XCTAssertEqual(ranked.map(\.name), ["爱奇艺专解", "通用解", "优酷专解"])

        let okData = Data(#"{"code":200,"url":"https://cdn.test/video.m3u8","header":{"Referer":"https://ref.test/"}}"#.utf8)
        let hit = PlayParseResolver.parseJSONResponse(
            data: okData,
            baseHeaders: ["User-Agent": "UA"],
            danmakuURL: "https://dm.test/a.xml",
            originalPageURL: "https://www.iqiyi.com/v_123.html")
        XCTAssertEqual(hit?.url, "https://cdn.test/video.m3u8")
        XCTAssertEqual(hit?.format, "m3u8")
        XCTAssertEqual(hit?.headers["Referer"], "https://ref.test/")
        XCTAssertEqual(hit?.headers["User-Agent"], "UA")
        XCTAssertEqual(hit?.danmakuURL, "https://dm.test/a.xml")

        // 解析器把原官站页面回吐时应拒收
        let echoData = Data(#"{"code":200,"url":"https://www.iqiyi.com/v_123.html"}"#.utf8)
        XCTAssertNil(PlayParseResolver.parseJSONResponse(
            data: echoData, baseHeaders: [:], danmakuURL: nil,
            originalPageURL: "https://www.iqiyi.com/v_123.html"))
    }

    // MARK: - 5. DrpyEngine 宿主识别、JSC 补丁与 drpy-host fetch_params.headers

    func testDrpyHostDetectionAndJscPatch() async throws {
        let fakeDrpy2 = """
        function init(ext) { rule = {}; rule_fetch_params = {}; }
        function detailParse(o) { fetch_params = JSON.parse(JSON.stringify(rule_fetch_params)); }
        function playParse(o) { eval(lazy_code); }
        export default { init, detailParse, playParse };
        """
        XCTAssertTrue(DrpyEngine.looksLikeSpiderHost(fakeDrpy2))
        XCTAssertFalse(DrpyEngine.looksLikeRule(fakeDrpy2))

        let patched = DrpyEngine.patchDrpy2ForJSC(fakeDrpy2)
        XCTAssertTrue(patched.contains(#"eval("(function(){\n" + lazy_code + "\n})()");"#))
        XCTAssertTrue(patched.contains("fetch_params.headers = {}"))

        // 验证 patched 后的 eval(IIFE) 在 JavaScriptCore 里能正确处理 lazy_code 中的 return;
        let ctx = try XCTUnwrap(JSContext())
        ctx.evaluateScript("""
        var input = 'orig';
        var lazy_code = 'input = { parse: 0, url: "https://ok.test/1.m3u8" }; return; input = "bad";';
        eval("(function(){\\n" + lazy_code + "\\n})()");
        """)
        XCTAssertEqual(ctx.objectForKeyedSubscript("input")?.objectForKeyedSubscript("url")?.toString(),
                       "https://ok.test/1.m3u8")

        // 验证 drpy-host.js 里 fetch_params.headers 默认非空（芒果类规则直接赋值不崩溃）
        let rule = """
        var rule = {
            title: 'MangoStub',
            host: 'https://mgtv.test',
            class_name: '电影',
            class_url: '3',
            推荐: 'js:fetch_params.headers.Referer = "https://www.mgtv.com"; var joined = joinUrl("https://api.bilibili.com/x/a", "/pgc/view/web/season?season_id=1"); VODS = [{vod_id:"1", vod_name: joined}];'
        };
        """
        let engine = DrpyEngine(
            scriptLoader: { _ in
                JSScriptSource(code: DrpyEngine.composeScript(ruleCode: rule),
                               baseURL: URL(string: "https://mgtv.test/rule.js"))
            },
            requestHandler: { _ in
                JSHTTPResponse(status: 200, headers: [:], body: Data("<html></html>".utf8))
            }
        )
        let cfg = SourceConfig(name: "MangoStub", kind: .nodeDrpy, api: "https://mgtv.test/rule.js")
        let home = try await engine.home(config: cfg)
        XCTAssertEqual(home.items.first?.title, "https://api.bilibili.com/pgc/view/web/season?season_id=1")
    }

    // MARK: - 6. Python Crypto.Cipher.ARC4 测试向量（经宿主 EngineRegistry 实跑 CPython）

    func testPythonARC4ShimVector() async throws {
        let engine = EngineRegistry.shared.engine(for: .python)
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("mm-arc4-\(UUID().uuidString).py")
        let py = """
        from Crypto.Cipher import ARC4
        class Spider:
            def init(self, ext=""): pass
            def homeContent(self, filter=True):
                c = ARC4.new(b"Key")
                ct = c.encrypt(b"Plaintext").hex().upper()
                c2 = ARC4.new(b"secret", drop=256)
                enc = c2.encrypt(b"hello-bili")
                dec = ARC4.new(b"secret", drop=256).decrypt(enc).decode("utf-8")
                return {"class": [], "list": [{"vod_id": "1", "vod_name": ct + "|" + dec}]}
        """
        try py.write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let cfg = SourceConfig(name: "ARC4Test", kind: .python, api: tmp.path)
        do {
            let home = try await engine.home(config: cfg)
            XCTAssertEqual(home.items.first?.title, "BBF316E8D940AF0AD3|hello-bili")
        } catch EngineError.notImplemented {
            // 无 Python.xcframework 的降级构建跳过
        }
    }
}
