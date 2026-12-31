import XCTest
@testable import MarcoMovie

/// 源仓库索引 + 转换器 version/update/shortDrama 参数单测：
/// 全部合成数据（example.com），不含真实站点。制作源不放 App 端
/// （2026-12-27 用户纠正），AI 制作走 scripts/make-source.py；
/// 这里只验 App 订阅索引与转换器同口径参数。
final class SourceRepositoryTests: XCTestCase {

    private let cmsAPI = "https://api.example.com/api.php/provide/vod/"

    // MARK: - 合成数据

    private var cmsHomeJSON: String {
        """
        {"class":[{"type_id":1,"type_name":"电影"},
                  {"type_id":2,"type_name":"短剧"},
                  {"type_id":3,"type_name":"竖屏漫剧"}],
         "list":[{"vod_id":1001,"vod_name":"示例短剧",
                  "vod_pic":"https://img.example.com/a.jpg",
                  "vod_remarks":"更新至2集"}],
         "page":1,"pagecount":1,"limit":24,"total":1}
        """
    }

    private var cmsListJSON: String {
        """
        {"list":[{"vod_id":1001,"vod_name":"示例短剧",
                  "vod_pic":"https://img.example.com/a.jpg"}]}
        """
    }

    private var cmsDetailJSON: String {
        """
        {"list":[{"vod_id":1001,"vod_name":"示例短剧",
                  "vod_pic":"https://img.example.com/a.jpg",
                  "vod_play_from":"线路A",
                  "vod_play_url":"第1集$https://cdn.example.com/a1.m3u8#第2集$https://cdn.example.com/a2.m3u8"}]}
        """
    }

    private func queryItems(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    private func cmsFetcher() -> MacCMSPluginConverter.Fetcher {
        { [self] url in
            let query = queryItems(url)
            if query["ids"] != nil { return Data(cmsDetailJSON.utf8) }
            if query["wd"] != nil || query["t"] != nil {
                return Data(cmsListJSON.utf8)
            }
            return Data(cmsHomeJSON.utf8)
        }
    }

    private func manifest(of data: Data) throws -> [String: Any] {
        try HGPluginPackage.parse(data).manifest
    }

    // MARK: - 短剧模板过滤与命名

    func testShortDramaCategoryFilter() {
        let categories = [
            MediaCategory(id: "1", name: "电影"),
            MediaCategory(id: "2", name: "短剧"),
            MediaCategory(id: "3", name: "竖屏漫剧"),
            MediaCategory(id: "4", name: "电视剧"),
        ]
        let filtered = MacCMSPluginConverter.filterShortDramaCategories(categories)
        XCTAssertTrue(filtered.matched)
        XCTAssertEqual(filtered.categories.map(\.name), ["短剧", "竖屏漫剧"])

        let noHit = MacCMSPluginConverter.filterShortDramaCategories(
            [MediaCategory(id: "1", name: "电影")])
        XCTAssertFalse(noHit.matched)
        XCTAssertEqual(noHit.categories.count, 1, "无命中保留全部")
    }

    func testEnsureShortDramaName() {
        XCTAssertEqual(MacCMSPluginConverter.ensureShortDramaName("示例站"), "示例站短剧")
        XCTAssertEqual(MacCMSPluginConverter.ensureShortDramaName("示例短剧站"), "示例短剧站")
        XCTAssertEqual(MacCMSPluginConverter.ensureShortDramaName(""), "短剧")
        XCTAssertEqual(
            MacCMSPluginConverter.displayName(name: "示例站", api: cmsAPI,
                                              shortDrama: true),
            "示例站短剧（插件源）")
        XCTAssertEqual(
            MacCMSPluginConverter.displayName(name: "示例短剧（插件源）",
                                              api: cmsAPI, shortDrama: true),
            "示例短剧（插件源）")
    }

    func testShortDramaTemplatePackage() async throws {
        let result = try await MacCMSPluginConverter.convert(
            name: "示例站", api: cmsAPI, fetcher: cmsFetcher(),
            version: "2.1.0",
            updateURL: "https://release.example.com/short.json",
            shortDrama: true)
        XCTAssertEqual(result.preview.name, "示例站短剧（插件源）")
        XCTAssertEqual(result.preview.version, "2.1.0")
        XCTAssertEqual(result.preview.channels.map(\.label),
                       ["短剧", "竖屏漫剧"])
        let manifest = try manifest(of: result.packageData)
        XCTAssertEqual((manifest["converted"] as? [String: Any])?["kind"] as? String,
                       "short-drama")
        XCTAssertEqual((manifest["update"] as? [String: Any])?["url"] as? String,
                       "https://release.example.com/short.json")
        let network = try XCTUnwrap(manifest["network"] as? [String: Any])
        XCTAssertEqual(network["releaseOrigins"] as? [String],
                       ["https://release.example.com"])
        XCTAssertEqual(result.preview.updateAddressState,
                       .secure(host: "release.example.com"))
        // 与普通转换源 ID 不同，可并存。
        XCTAssertNotEqual(result.preview.manifestId,
                          MacCMSPluginConverter.pluginID(api: cmsAPI))
    }

    func testFilmTemplateVersionAndNoUpdate() async throws {
        let result = try await MacCMSPluginConverter.convert(
            name: "示例站", api: cmsAPI, fetcher: cmsFetcher(),
            version: "1.2.3")
        XCTAssertEqual(result.preview.version, "1.2.3")
        XCTAssertEqual(result.preview.channels.count, 3)
        XCTAssertEqual(result.preview.updateAddressState, .none)
        let manifest = try manifest(of: result.packageData)
        XCTAssertNil(manifest["update"])
        XCTAssertEqual((manifest["converted"] as? [String: Any])?["kind"] as? String,
                       "cms-json")
    }

    /// 回归（2026-12-27 真实接口实按）：class 前几个是父分类
    /// （type_pid=0、按 t 查询为空），条目只挂子分类。探测必须
    /// 跳过父分类落到子分类，货架也只写子分类。
    func testParentCategoriesSkippedInProbeAndChannels() async throws {
        let home = """
        {"class":[{"type_id":1,"type_pid":0,"type_name":"电影片"},
                  {"type_id":2,"type_pid":0,"type_name":"连续剧"},
                  {"type_id":3,"type_pid":0,"type_name":"综艺片"},
                  {"type_id":6,"type_pid":1,"type_name":"动作片"},
                  {"type_id":25,"type_pid":3,"type_name":"大陆综艺"},
                  {"type_id":36,"type_pid":2,"type_name":"短剧"}],
         "list":[{"vod_id":1001,"vod_name":"示例短剧",
                  "vod_pic":"https://img.example.com/a.jpg"}]}
        """
        let empty = #"{"list":[],"total":0}"#
        let fetcher: MacCMSPluginConverter.Fetcher = { [self] url in
            let query = queryItems(url)
            if query["ids"] != nil { return Data(cmsDetailJSON.utf8) }
            if let t = query["t"] {
                return Data((["1", "2", "3"].contains(t)
                             ? empty : cmsListJSON).utf8)
            }
            if query["wd"] != nil { return Data(cmsListJSON.utf8) }
            return Data(home.utf8)
        }
        let film = try await MacCMSPluginConverter.convert(
            name: "示例站", api: cmsAPI, fetcher: fetcher)
        XCTAssertEqual(film.preview.channels.map(\.label),
                       ["动作片", "大陆综艺", "短剧"], "父分类不进货架")
        XCTAssertTrue(film.warnings.contains { $0.contains("父分类") },
                      film.warnings.joined(separator: "；"))

        let short = try await MacCMSPluginConverter.convert(
            name: "示例站", api: cmsAPI, fetcher: fetcher,
            shortDrama: true)
        XCTAssertEqual(short.preview.channels.map(\.label), ["短剧"])
    }

    func testUpdateURLMustBeHTTPS() async {
        do {
            _ = try await MacCMSPluginConverter.convert(
                name: "示例站", api: cmsAPI, fetcher: cmsFetcher(),
                version: "1.0.0",
                updateURL: "http://release.example.com/x.json")
            XCTFail("http 更新地址应拒绝")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("https"),
                          error.localizedDescription)
        }
        XCTAssertThrowsError(
            try MacCMSPluginConverter.validatedVersion("  "))
        XCTAssertThrowsError(
            try MacCMSPluginConverter.validatedVersion("1.0/evil"))
    }

    // MARK: - 分发索引

    private var indexJSON: String {
        """
        {"schemaVersion":1,"name":"示例仓库","sources":[
          {"id":"local.converted.aaa","name":"源甲","version":"1.1.0",
           "packageUrl":"packages/a.json","kind":"film",
           "description":"甲的说明"},
          {"id":"local.converted.bbb","name":"源乙","version":"2.0.0",
           "packageUrl":"/repo/b.json",
           "updateUrl":"updates/b.json","kind":"short-drama"},
          {"id":"local.converted.ccc","name":"源丙","version":"1.0.0",
           "packageUrl":"http://insecure.example.com/c.json"},
          {"id":"local.converted.aaa","name":"重复","version":"9.9.9",
           "packageUrl":"packages/dup.json"},
          {"name":"缺字段","packageUrl":"packages/e.json"}
        ]}
        """
    }

    func testIndexParseRelativeURLsAndWarnings() throws {
        let indexURL = URL(string: "https://repo.example.com/sources/index.json")!
        let index = try SourceIndexParser.parse(
            data: Data(indexJSON.utf8), indexURL: indexURL)
        XCTAssertEqual(index.name, "示例仓库")
        XCTAssertEqual(index.entries.count, 2)
        XCTAssertEqual(index.entries[0].packageURL.absoluteString,
                       "https://repo.example.com/sources/packages/a.json")
        XCTAssertEqual(index.entries[1].packageURL.absoluteString,
                       "https://repo.example.com/repo/b.json")
        XCTAssertEqual(index.entries[1].updateURL?.absoluteString,
                       "https://repo.example.com/sources/updates/b.json")
        XCTAssertEqual(index.entries[1].kindDisplayName, "短剧")
        XCTAssertEqual(index.warnings.count, 3)
        XCTAssertTrue(index.warnings.contains { $0.contains("不是 https") })
        XCTAssertTrue(index.warnings.contains { $0.contains("重复") })
    }

    func testIndexRejectsHTTPAndBadSchema() throws {
        XCTAssertThrowsError(
            try SourceIndexParser.validatedIndexURL(
                "http://repo.example.com/index.json")) { error in
            XCTAssertTrue(error.localizedDescription.contains("https"))
        }
        let indexURL = URL(string: "https://repo.example.com/index.json")!
        XCTAssertThrowsError(try SourceIndexParser.parse(
            data: Data(#"{"schemaVersion":2,"sources":[]}"#.utf8),
            indexURL: indexURL))
        XCTAssertThrowsError(try SourceIndexParser.parse(
            data: Data(#"{"name":"x"}"#.utf8), indexURL: indexURL))
    }

    func testIndexVersionCompare() throws {
        let indexURL = URL(string: "https://repo.example.com/index.json")!
        let index = try SourceIndexParser.parse(
            data: Data(indexJSON.utf8), indexURL: indexURL)
        let entry = index.entries[0]  // 1.1.0
        XCTAssertEqual(SourceIndexParser.updateStatus(
            entry: entry, installedVersion: nil), .notInstalled)
        XCTAssertEqual(SourceIndexParser.updateStatus(
            entry: entry, installedVersion: "1.1.0"),
            .upToDate(installed: "1.1.0"))
        XCTAssertEqual(SourceIndexParser.updateStatus(
            entry: entry, installedVersion: "1.0.0"),
            .updateAvailable(installed: "1.0.0", latest: "1.1.0"))
        XCTAssertEqual(SourceIndexParser.updateStatus(
            entry: entry, installedVersion: "1.2.0"),
            .installedNewer(installed: "1.2.0", latest: "1.1.0"))
        XCTAssertTrue(SourceIndexParser.updateStatus(
            entry: entry, installedVersion: "1.0.0").isUpdateAvailable)
    }

    func testIndexFetchWithMockFetcher() async throws {
        let (index, url) = try await SourceIndexParser.fetch(
            indexURLString: "https://repo.example.com/sources/index.json",
            fetcher: { [self] _ in Data(indexJSON.utf8) })
        XCTAssertEqual(url.host, "repo.example.com")
        XCTAssertEqual(index.entries.count, 2)
    }

    func testIndexRejectsPrivateAndLocalDistributionURLs() throws {
        for blocked in [
            "https://127.0.0.1/index.json",
            "https://localhost/index.json",
            "https://192.168.1.10/index.json",
            "https://10.0.0.1/index.json",
        ] {
            XCTAssertThrowsError(
                try SourceIndexParser.validatedIndexURL(blocked), blocked)
            XCTAssertFalse(
                SourceIndexParser.isAllowedDistributionURL(URL(string: blocked)!),
                blocked)
        }
        XCTAssertFalse(SourceIndexParser.isAllowedDistributionURL(
            URL(string: "http://repo.example.com/a.json")!))
        XCTAssertTrue(SourceIndexParser.isAllowedDistributionURL(
            URL(string: "https://repo.example.com/a.json")!))

        let localPkgJSON = """
        {
          "schemaVersion": 1,
          "name": "测试",
          "sources": [
            {"id":"local.converted.lan","name":"内网包","version":"1.0.0",
             "packageUrl":"https://192.168.1.2/pkg.json"},
            {"id":"local.converted.ok","name":"公网包","version":"1.0.0",
             "packageUrl":"https://repo.example.com/pkg.json",
             "updateUrl":"https://127.0.0.1/update.json"}
          ]
        }
        """
        let indexURL = URL(string: "https://repo.example.com/index.json")!
        let parsed = try SourceIndexParser.parse(
            data: Data(localPkgJSON.utf8), indexURL: indexURL)
        XCTAssertEqual(parsed.entries.map(\.id), ["local.converted.ok"])
        XCTAssertNil(parsed.entries[0].updateURL)
        XCTAssertEqual(parsed.warnings.count, 2)
    }

}
