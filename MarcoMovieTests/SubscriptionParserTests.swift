import XCTest
@testable import MarcoMovie

/// 订阅配置解析测试（内嵌合成配置，无网络、无真实源）。
final class SubscriptionParserTests: XCTestCase {

    private let subscriptionId = UUID()
    private let base = URL(string: "https://example.com/config/tvbox.json")

    func testParseSitesMapping() throws {
        let json = """
        {
          "spider": "https://example.com/spider.jar;md5;abc123",
          "sites": [
            { "key": "cms", "name": "CMS源", "type": 1,
              "api": "https://example.com/api.php/provide/vod",
              "searchable": 1, "quickSearch": 1, "filterable": 0 },
            { "key": "js", "name": "JS源", "type": 3,
              "api": "./js/spider.js", "ext": "./js/ext.json", "searchable": 1 },
            { "key": "py", "name": "Python源", "type": 3,
              "api": "https://example.com/py/spider.py" },
            { "key": "csp", "name": "CSP源", "type": 3,
              "api": "csp_XPath", "ext": { "url": "https://example.com" } },
            { "key": "xml", "name": "XML源", "type": 0,
              "api": "https://example.com/xml.php" }
          ],
          "lives": [{ "name": "直播" }],
          "parses": [{ "name": "解析" }, { "name": "解析2" }]
        }
        """
        let parsed = try SubscriptionParser.parse(text: json, baseURL: base, subscriptionId: subscriptionId)

        XCTAssertEqual(parsed.spiderJar, "https://example.com/spider.jar")
        XCTAssertEqual(parsed.livesCount, 1)
        XCTAssertEqual(parsed.parsesCount, 2)
        XCTAssertEqual(parsed.sites.count, 5)

        let cms = parsed.sites[0]
        XCTAssertEqual(cms.kind, .httpCms)
        XCTAssertTrue(cms.isEngineReady)
        XCTAssertEqual(cms.siteKey, "cms")
        XCTAssertEqual(cms.subscriptionId, subscriptionId)
        XCTAssertEqual(cms.searchable, true)
        XCTAssertEqual(cms.quickSearch, true)
        XCTAssertEqual(cms.filterable, false)

        let js = parsed.sites[1]
        XCTAssertEqual(js.kind, .quickJS)
        XCTAssertTrue(js.isEngineReady)
        // 相对地址按订阅 URL 解析。
        XCTAssertEqual(js.api, "https://example.com/config/js/spider.js")
        XCTAssertEqual(js.ext, "https://example.com/config/js/ext.json")

        let py = parsed.sites[2]
        XCTAssertEqual(py.kind, .python)
        // Python 引擎已接线（BeeWare CPython），不再是 pending。
        XCTAssertTrue(py.isEngineReady)

        let csp = parsed.sites[3]
        XCTAssertEqual(csp.kind, .cspJar)
        // CSP JVM 已接线（NativeJvmRuntime），不再是 pending。
        XCTAssertTrue(csp.isEngineReady)
        XCTAssertEqual(csp.api, "csp_XPath")
        XCTAssertEqual(csp.jar, "https://example.com/spider.jar")
        // ext 对象序列化为 JSON 字符串。
        XCTAssertTrue(csp.ext?.contains("example.com") == true)

        let xml = parsed.sites[4]
        XCTAssertFalse(xml.isEngineReady)
    }

    /// .mjs 弹幕源（type 3 + danmaku.mjs?k=）应判 JS 引擎而非 CSP jar。
    func testParseMjsSiteAsJS() throws {
        let json = """
        { "sites": [
          { "key": "dm", "name": "弹幕", "type": 3,
            "api": "https://example.com/marco/danmaku.mjs?k=abc" }
        ] }
        """
        let parsed = try SubscriptionParser.parse(text: json, baseURL: base,
                                                  subscriptionId: subscriptionId)
        XCTAssertEqual(parsed.sites[0].kind, .quickJS)
        XCTAssertNil(parsed.sites[0].jar)
    }

    func testParseDirtyJSON() throws {
        // 注释、尾逗号、单引号、BOM。
        let dirty = "\u{FEFF}// 订阅配置\n" + """
        {
          /* 块注释 */
          'sites': [
            { 'key': 'a', 'name': '源A', 'type': 1, 'api': 'https://example.com/vod', },
            { "key": "b", "name": "源B // 不是注释", "type": 3,
              "api": "https://example.com/b.js", },
          ],
        }
        """
        let parsed = try SubscriptionParser.parse(text: dirty, baseURL: base, subscriptionId: subscriptionId)
        XCTAssertEqual(parsed.sites.count, 2)
        XCTAssertEqual(parsed.sites[0].name, "源A")
        XCTAssertEqual(parsed.sites[1].name, "源B // 不是注释")
        XCTAssertEqual(parsed.sites[1].kind, .quickJS)
    }

    func testParseBase64Config() throws {
        let json = #"{"sites":[{"key":"a","name":"源A","type":1,"api":"https://example.com/vod"}]}"#
        let encoded = Data(json.utf8).base64EncodedString()
        let parsed = try SubscriptionParser.parse(text: encoded, baseURL: base, subscriptionId: subscriptionId)
        XCTAssertEqual(parsed.sites.count, 1)
        XCTAssertEqual(parsed.sites[0].siteKey, "a")
    }

    func testParseInvalidThrowsReadableError() {
        XCTAssertThrowsError(
            try SubscriptionParser.parse(text: "<html>not json</html>",
                                         baseURL: base,
                                         subscriptionId: subscriptionId)
        ) { error in
            guard case EngineError.parse = error else {
                return XCTFail("应抛 EngineError.parse，实际：\(error)")
            }
        }
        XCTAssertThrowsError(
            try SubscriptionParser.parse(text: #"{"foo": 1}"#,
                                         baseURL: base,
                                         subscriptionId: subscriptionId)
        )
    }

    func testDuplicateSiteKeyVariantsKeptExactDuplicateCollapsed() throws {
        // 同 key 不同 name/api 是不同变体（花卷/花卷4K），都保留；
        // 复合身份完全重复才折叠。
        let json = """
        { "sites": [
          { "key": "dup", "name": "第一个", "type": 1, "api": "https://example.com/1" },
          { "key": "dup", "name": "第二个", "type": 1, "api": "https://example.com/2" },
          { "key": "dup", "name": "第一个", "type": 1, "api": "https://example.com/1" }
        ] }
        """
        let parsed = try SubscriptionParser.parse(text: json, baseURL: base, subscriptionId: subscriptionId)
        XCTAssertEqual(parsed.sites.map(\.name), ["第一个", "第二个"])
        XCTAssertEqual(Set(parsed.sites.map(\.id)).count, 2)
    }

    // MARK: - 合并策略

    func testMergePreservesIdAndEnabled() {
        let subId = UUID()
        let oldId = UUID()
        var old = SourceConfig(id: oldId, name: "旧名", kind: .httpCms,
                               api: "https://example.com/old", enabled: false,
                               siteKey: "a", subscriptionId: subId)
        old.order = 5
        let manual = SourceConfig(name: "手动源", kind: .httpCms, api: "https://example.com/manual")
        let removed = SourceConfig(name: "将被移除", kind: .httpCms,
                                   api: "https://example.com/gone",
                                   siteKey: "gone", subscriptionId: subId)
        let newSites = [
            SourceConfig(name: "新名", kind: .httpCms, api: "https://example.com/new",
                         siteKey: "a", subscriptionId: subId),
            SourceConfig(name: "新增源", kind: .quickJS, api: "https://example.com/x.js",
                         siteKey: "b", subscriptionId: subId)
        ]
        let merged = SubscriptionImporter.merge(existing: [manual, old, removed],
                                                subscriptionId: subId,
                                                newSites: newSites)
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged[0].name, "手动源")
        let updated = merged[1]
        XCTAssertEqual(updated.id, oldId, "刷新应保留源 id")
        XCTAssertEqual(updated.name, "新名")
        XCTAssertEqual(updated.api, "https://example.com/new")
        XCTAssertFalse(updated.enabled, "刷新应保留 enabled 状态")
        XCTAssertEqual(merged[2].name, "新增源")
        XCTAssertEqual(merged.map { $0.order }, [0, 1, 2])
    }
}
