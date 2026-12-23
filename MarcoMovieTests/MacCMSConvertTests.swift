import XCTest
import JavaScriptCore
@testable import MarcoMovie

/// 接口转换单测：全部合成数据，不含真实站点地址。
final class MacCMSConvertTests: XCTestCase {

    private let api = "https://api.example.com/api.php/provide/vod/"

    private var homeJSON: String {
        """
        {"code":1,
         "class":[{"type_id":1,"type_name":"电影"},{"type_id":"2","type_name":"剧集"}],
         "list":[{"vod_id":1001,"vod_name":"示例剧","vod_pic":"//img.example.com/a.jpg",
                  "vod_remarks":"更新至2集","vod_year":"2026","vod_area":"大陆",
                  "type_name":"剧集","vod_score":"9.1",
                  "vod_content":"<p>简介&nbsp;内容</p>"}],
         "page":1,"pagecount":3,"limit":24,"total":50}
        """
    }

    private var categoryJSON: String {
        """
        {"list":[{"vod_id":1001,"vod_name":"示例剧",
                  "vod_pic":"https://img.example.com/a.jpg","vod_remarks":"更新至2集"}]}
        """
    }

    private var detailJSON: String {
        """
        {"list":[{"vod_id":1001,"vod_name":"示例剧",
                  "vod_pic":"https://img.example.com/a.jpg",
                  "vod_remarks":"更新至2集","vod_content":"<p>简介&nbsp;内容</p>",
                  "vod_play_from":"线路A$$$线路B",
                  "vod_play_url":"第1集$https://cdn-a.example.com/a1.m3u8#第2集$https://cdn-a.example.com/a2.m3u8$$$正片$https://cdn-b.example.com/b1.mp4"}]}
        """
    }

    private func queryItems(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private func standardFetcher(categoryAction: String = "detail")
        -> MacCMSPluginConverter.Fetcher {
        { [self] url in
            let query = queryItems(url)
            if query["ids"] != nil { return Data(detailJSON.utf8) }
            if query["wd"] != nil { return Data(categoryJSON.utf8) }
            if query["t"] != nil {
                return Data((query["ac"] == categoryAction
                    ? categoryJSON : #"{"list":[]}"#).utf8)
            }
            return Data(homeJSON.utf8)
        }
    }

    // MARK: - 候选地址与标识

    func testCandidateAPIs() throws {
        XCTAssertEqual(try MacCMSPluginConverter.candidateAPIs(api: api), [api])
        let root = try MacCMSPluginConverter.candidateAPIs(api: "https://example.com")
        XCTAssertEqual(root.count, 3)
        XCTAssertTrue(root[0].hasSuffix("/api.php/provide/vod/"))
        XCTAssertThrowsError(try MacCMSPluginConverter.candidateAPIs(api: "不是地址"))
        XCTAssertThrowsError(try MacCMSPluginConverter.candidateAPIs(api: "ftp://example.com"))
    }

    func testPluginIDDeterministicAndOriginExact() {
        XCTAssertEqual(MacCMSPluginConverter.pluginID(api: api),
                       MacCMSPluginConverter.pluginID(api: api))
        XCTAssertNotEqual(MacCMSPluginConverter.pluginID(api: api),
                          MacCMSPluginConverter.pluginID(api: "https://other.example.com/"))
        XCTAssertEqual(MacCMSPluginConverter.origin(for: "https://CDN.example.com:8443/a.m3u8"),
                       "https://cdn.example.com:8443")
        XCTAssertNil(MacCMSPluginConverter.origin(for: "magnet:?xt=urn:btih:abc"))
    }

    // MARK: - 探测与生成

    func testConvertStandardSite() async throws {
        let conversion = try await MacCMSPluginConverter.convert(
            name: "示例站", api: api,
            headers: ["Referer": "https://api.example.com/",
                      "Cookie": "session=secret-value"],
            fetcher: standardFetcher())

        XCTAssertEqual(conversion.categoryAction, "detail")
        XCTAssertEqual(conversion.preview.name, "示例站（插件源）")
        XCTAssertEqual(conversion.preview.origins, ["https://api.example.com"])
        XCTAssertEqual(Set(conversion.preview.mediaOrigins),
                       ["https://img.example.com",
                        "https://cdn-a.example.com",
                        "https://cdn-b.example.com"])
        XCTAssertEqual(conversion.preview.channels.map(\.label), ["电影", "剧集"])
        XCTAssertTrue(Set(conversion.preview.capabilities).isSuperset(
            of: ["home", "category", "search", "detail", "playback"]))
        XCTAssertTrue(conversion.warnings.contains { $0.contains("登录类请求头") })
        XCTAssertTrue(conversion.warnings.contains { $0.contains("平铺选集") })

        let parsed = try HGPluginPackage.parse(conversion.packageData)
        XCTAssertTrue(parsed.code.contains("host.fetch"))
        XCTAssertTrue(parsed.code.contains("Referer"))
        XCTAssertFalse(parsed.code.contains("secret-value"))
        XCTAssertFalse(parsed.code.contains("*.example.com"))
        let fetcher = HGHostFetch(manifest: parsed.manifest)
        XCTAssertTrue(fetcher.isAllowed(URL(string: "https://api.example.com/x")!))
        XCTAssertFalse(fetcher.isAllowed(URL(string: "https://evil.example.com/x")!))
        XCTAssertFalse(fetcher.isAllowed(URL(string: "http://api.example.com/x")!))
    }

    func testConvertListCategorySite() async throws {
        let conversion = try await MacCMSPluginConverter.convert(
            name: "示例站", api: api, fetcher: standardFetcher(categoryAction: "list"))
        XCTAssertEqual(conversion.categoryAction, "list")
    }

    func testConvertRejectsNonStandardStructures() async {
        let cases: [(String, MacCMSPluginConverter.Fetcher)] = [
            ("HTML", { _ in Data("<html>error</html>".utf8) }),
            ("缺分类", { _ in Data(#"{"list":[{"vod_id":1,"vod_name":"片"}]}"#.utf8) }),
            ("非数字 id", { [self] url in
                let query = queryItems(url)
                if query["t"] == nil && query["wd"] == nil && query["ids"] == nil {
                    return Data("""
                    {"class":[{"type_id":1,"type_name":"电影"}],
                     "list":[{"vod_id":"abc","vod_name":"片"}]}
                    """.utf8)
                }
                return Data(categoryJSON.utf8)
            }),
        ]
        for (label, fetcher) in cases {
            do {
                _ = try await MacCMSPluginConverter.convert(
                    name: "示例站", api: api, fetcher: fetcher)
                XCTFail("\(label) 应拒绝转换")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("不支持转换"),
                              "\(label)：\(error.localizedDescription)")
            }
        }
    }

    func testConvertRejectsDetailWithoutDirectPlayURL() async {
        let fetcher: MacCMSPluginConverter.Fetcher = { [self] url in
            let query = queryItems(url)
            if query["ids"] != nil {
                return Data("""
                {"list":[{"vod_id":1001,"vod_name":"示例剧",
                          "vod_play_from":"线路A",
                          "vod_play_url":"第1集$magnet:?xt=urn:btih:abc"}]}
                """.utf8)
            }
            if query["wd"] != nil || query["t"] != nil {
                return Data(categoryJSON.utf8)
            }
            return Data(homeJSON.utf8)
        }
        do {
            _ = try await MacCMSPluginConverter.convert(
                name: "示例站", api: api, fetcher: fetcher)
            XCTFail("无直链详情应拒绝转换")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("直链"))
        }
    }

    func testConvertRejectsSearchStructureMissing() async {
        let fetcher: MacCMSPluginConverter.Fetcher = { [self] url in
            let query = queryItems(url)
            if query["wd"] != nil { return Data(#"{"code":0}"#.utf8) }
            if query["ids"] != nil { return Data(detailJSON.utf8) }
            if query["t"] != nil { return Data(categoryJSON.utf8) }
            return Data(homeJSON.utf8)
        }
        do {
            _ = try await MacCMSPluginConverter.convert(
                name: "示例站", api: api, fetcher: fetcher)
            XCTFail("搜索结构缺失应拒绝转换")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("搜索"))
        }
    }

    // MARK: - 解析对齐

    func testFlattenEpisodesAlignsWithCmsParser() throws {
        let detail = try CmsParser.parseDetail(data: Data(detailJSON.utf8))
        let flat = MacCMSPluginConverter.flattenEpisodes(lines: detail.lines)
        XCTAssertEqual(flat.map(\.epNum), [1, 2, 100_001])
        XCTAssertEqual(flat.map(\.title), ["线路A · 第1集", "线路A · 第2集", "线路B · 正片"])
        XCTAssertEqual(flat.last?.urlHint, "https://cdn-b.example.com/b1.mp4")
        XCTAssertEqual(MacCMSPluginConverter.playableURL("标题$https://cdn.example.com/x.m3u8"),
                       "https://cdn.example.com/x.m3u8")
    }

    func testGeneratedJSFullChain() async throws {
        let conversion = try await MacCMSPluginConverter.convert(
            name: "示例站", api: api, fetcher: standardFetcher())
        let parsed = try HGPluginPackage.parse(conversion.packageData)
        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, exception in
            XCTFail("JS 异常：\(exception?.toString() ?? "?")")
        }
        context.evaluateScript("""
        var module = { exports: {} };
        var exports = module.exports;
        var host = { fetch: function(req) {
          var url = req.url;
          var text;
          if (url.indexOf('ids=') >= 0) text = \(jsString(detailJSON));
          else if (url.indexOf('wd=') >= 0) text = \(jsString(categoryJSON));
          else if (url.indexOf('t=') >= 0) text = \(jsString(categoryJSON));
          else text = \(jsString(homeJSON));
          return { ok: true, status: 200, text: text, headers: {} };
        }};
        """)
        context.evaluateScript(parsed.code)

        let home = try callJS(context, "home", input: #"{"page":1,"size":24}"#)
        let homeItems = try XCTUnwrap(home["items"] as? [[String: Any]])
        XCTAssertEqual((homeItems.first?["id"] as? NSNumber)?.intValue, 1001)
        XCTAssertEqual(homeItems.first?["cover"] as? String,
                       "https://img.example.com/a.jpg")
        XCTAssertEqual(homeItems.first?["description"] as? String, "简介 内容")

        let category = try callJS(context, "category",
                                  input: #"{"cate":"2","page":1,"size":24}"#)
        XCTAssertEqual((category["items"] as? [[String: Any]])?.count, 1)

        let search = try callJS(context, "search",
                                input: #"{"q":"示例","page":1,"size":24}"#)
        XCTAssertEqual((search["items"] as? [[String: Any]])?.count, 1)

        let detail = try callJS(context, "detail", input: #"{"id":1001}"#)
        let episodes = try XCTUnwrap(detail["episodes"] as? [[String: Any]])
        XCTAssertEqual(episodes.compactMap { ($0["ep_num"] as? NSNumber)?.intValue },
                       [1, 2, 100_001])
        XCTAssertEqual(episodes.last?["title"] as? String, "线路B · 正片")

        let playback = try callJS(context, "playback",
                                  input: #"{"id":1001,"ep":100001}"#)
        XCTAssertEqual(playback["video_url"] as? String,
                       "https://cdn-b.example.com/b1.mp4")
    }

    func testGeneratedJSCategoryFallback() throws {
        let code = MacCMSPluginConverter.pluginCode(
            api: api, headers: [:], categoryAction: "detail")
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("""
        var module = { exports: {} };
        var exports = module.exports;
        var host = { fetch: function(req) {
          var text = req.url.indexOf('ac=list') >= 0
            ? \(jsString(categoryJSON)) : '{"list":[]}';
          return { ok: true, status: 200, text: text, headers: {} };
        }};
        """)
        context.evaluateScript(code)
        let category = try callJS(context, "category",
                                  input: #"{"cate":"1","page":1,"size":24}"#)
        XCTAssertEqual((category["items"] as? [[String: Any]])?.count, 1)
    }

    // MARK: - JS 测试工具

    private func jsString(_ text: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [text])
        let array = String(data: data, encoding: .utf8)!
        return String(array.dropFirst().dropLast())
    }

    private func callJS(_ context: JSContext,
                        _ method: String,
                        input: String) throws -> [String: Any] {
        let value = context.evaluateScript(
            "JSON.stringify(module.exports.\(method)(\(input)))")
        let text = try XCTUnwrap(value?.toString())
        return try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(text.utf8)) as? [String: Any])
    }
}
