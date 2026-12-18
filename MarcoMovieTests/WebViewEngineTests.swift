import XCTest
@testable import MarcoMovie

/// WebView 嗅探引擎测试：纯逻辑（直链判定/评分/规则/模板/提取映射）+
/// 合成 HTML 的真实 WKWebView 提取与嗅探（不访问真实内容源）。
final class WebViewEngineTests: XCTestCase {

    // MARK: 直链判定

    func testDirectMediaURL() {
        XCTAssertTrue(WebViewSniffLogic.isDirectMediaURL("https://cdn.example.com/a/index.m3u8"))
        XCTAssertTrue(WebViewSniffLogic.isDirectMediaURL("https://cdn.example.com/a/movie.MP4?token=1"))
        XCTAssertTrue(WebViewSniffLogic.isDirectMediaURL("http://cdn.example.com/a.flv"))
        XCTAssertTrue(WebViewSniffLogic.isDirectMediaURL("https://cdn.example.com/a.mkv#t=10"))
        XCTAssertFalse(WebViewSniffLogic.isDirectMediaURL("https://site.example.com/play/123.html"))
        XCTAssertFalse(WebViewSniffLogic.isDirectMediaURL("https://site.example.com/play?u=a.m3u8"))
        XCTAssertFalse(WebViewSniffLogic.isDirectMediaURL("blob:https://site.example.com/abc"))
        XCTAssertFalse(WebViewSniffLogic.isDirectMediaURL("https://site.example.com/watch"))
        XCTAssertEqual(WebViewSniffLogic.mediaFormat(for: "https://x.example.com/a.m3u8?k=1"), "m3u8")
        XCTAssertNil(WebViewSniffLogic.mediaFormat(for: "https://x.example.com/a.html"))
    }

    // MARK: 候选评分

    func testCandidateScoring() {
        let videoM3u8 = WebViewSniffLogic.score(
            candidateURL: "https://cdn.example.com/hls/index.m3u8", source: "video")
        let domMp4 = WebViewSniffLogic.score(
            candidateURL: "https://cdn.example.com/movie.mp4", source: "dom")
        let segment = WebViewSniffLogic.score(
            candidateURL: "https://cdn.example.com/hls/seg001.ts", source: "performance")
        XCTAssertGreaterThan(videoM3u8, domMp4)
        XCTAssertGreaterThan(domMp4, segment)
        XCTAssertGreaterThan(segment, 0)

        // 广告 m3u8 应低于正片 mp4。
        let ad = WebViewSniffLogic.score(
            candidateURL: "https://ads.example.com/ads/preroll.m3u8", source: "fetch")
        XCTAssertLessThan(ad, domMp4)

        // 非媒体直接拒绝。
        XCTAssertEqual(WebViewSniffLogic.score(
            candidateURL: "https://x.example.com/poster.jpg", source: "performance"), 0)
        XCTAssertEqual(WebViewSniffLogic.score(
            candidateURL: "https://x.example.com/app.js", source: "fetch"), 0)
        XCTAssertEqual(WebViewSniffLogic.score(
            candidateURL: "blob:https://x.example.com/1", source: "video"), 0)
        // 无扩展名的 video src 仍保留（签名直链形态），但分低于明确 m3u8。
        let extensionless = WebViewSniffLogic.score(
            candidateURL: "https://cdn.example.com/stream/abc123?sign=1", source: "video")
        XCTAssertGreaterThan(extensionless, 0)
        XCTAssertLessThan(extensionless, videoM3u8)
    }

    func testBestCandidate() {
        let best = WebViewSniffLogic.bestCandidate([
            ("https://cdn.example.com/seg.ts", "performance"),
            ("https://cdn.example.com/movie.mp4", "dom"),
            ("https://cdn.example.com/index.m3u8", "fetch"),
            ("https://cdn.example.com/poster.png", "performance"),
        ])
        XCTAssertEqual(best?.url, "https://cdn.example.com/index.m3u8")
        XCTAssertNil(WebViewSniffLogic.bestCandidate([
            ("https://x.example.com/a.html", "dom"),
        ]))
    }

    func testMergedPlayHeaders() {
        let merged = WebViewSniffLogic.mergedPlayHeaders(
            base: ["X-Token": "1"], pageURL: "https://site.example.com/play/1",
            userAgent: "UA-Test")
        XCTAssertEqual(merged["Referer"], "https://site.example.com/play/1")
        XCTAssertEqual(merged["User-Agent"], "UA-Test")
        XCTAssertEqual(merged["X-Token"], "1")

        // 调用方已给 Referer/UA 时不覆盖（大小写不敏感）。
        let kept = WebViewSniffLogic.mergedPlayHeaders(
            base: ["referer": "https://keep.example.com/", "user-agent": "KeepUA"],
            pageURL: "https://site.example.com/play/1", userAgent: "UA-Test")
        XCTAssertEqual(kept["referer"], "https://keep.example.com/")
        XCTAssertNil(kept["Referer"])
        XCTAssertEqual(kept["user-agent"], "KeepUA")
        XCTAssertNil(kept["User-Agent"])
    }

    func testPaginatedURL() {
        XCTAssertEqual(WebViewSniffLogic.paginatedURL("https://x.example.com/type/1-1.html", page: 3),
                       "https://x.example.com/type/1-3.html")
        XCTAssertEqual(WebViewSniffLogic.paginatedURL("https://x.example.com/type/1/1.html", page: 2),
                       "https://x.example.com/type/1/2.html")
        XCTAssertEqual(WebViewSniffLogic.paginatedURL("https://x.example.com/type/movie", page: 2),
                       "https://x.example.com/type/movie?page=2")
        XCTAssertEqual(WebViewSniffLogic.paginatedURL("https://x.example.com/type/movie?a=1", page: 2),
                       "https://x.example.com/type/movie?a=1&page=2")
        XCTAssertEqual(WebViewSniffLogic.paginatedURL("https://x.example.com/type/1-1.html", page: 1),
                       "https://x.example.com/type/1-1.html")
    }

    // MARK: ext 规则解析

    func testRuleParseJSON() {
        let ext = #"""
        {"homeUrl":"https://site.example.com/home",
         "categoryUrl":"/type/{tid}/{pg}.html",
         "searchUrl":"/search/{wd}/{pg}.html",
         "detailUrl":"/detail/{id}.html",
         "categories":[{"id":"1","name":"电影"},{"id":"2","name":"电视剧"}],
         "listSelector":".vodlist li","itemTitle":"a@title","itemPic":"img@data-src||img@src",
         "episodeSelector":".playlist a","ua":"RuleUA","headers":{"X-From":"rule"}}
        """#
        let rule = WebViewRule.parse(ext: ext)
        XCTAssertEqual(rule.homeURL, "https://site.example.com/home")
        XCTAssertEqual(rule.categories.map(\.name), ["电影", "电视剧"])
        XCTAssertEqual(rule.listSelector, ".vodlist li")
        XCTAssertEqual(rule.userAgent, "RuleUA")
        XCTAssertEqual(rule.headers["X-From"], "rule")

        let base = URL(string: "https://site.example.com/")!
        XCTAssertEqual(rule.categoryURL(categoryId: "1", page: 2, base: base)?.absoluteString,
                       "https://site.example.com/type/1/2.html")
        XCTAssertEqual(rule.searchURL(keyword: "星际 穿越", page: 1, base: base)?.absoluteString,
                       "https://site.example.com/search/%E6%98%9F%E9%99%85%20%E7%A9%BF%E8%B6%8A/1.html")
        XCTAssertEqual(rule.detailURL(itemId: "42", base: base)?.absoluteString,
                       "https://site.example.com/detail/42.html")
        // 分类 id 本身是 URL 时直接分页改写。
        XCTAssertEqual(rule.categoryURL(categoryId: "https://site.example.com/type/9-1.html",
                                        page: 4, base: base)?.absoluteString,
                       "https://site.example.com/type/9-4.html")
    }

    func testRuleParseDrpyFields() {
        let ext = #"""
        {"class_name":"电影&电视剧","class_url":"1&2",
         "url":"https://site.example.com/type/fyclass/fypage.html",
         "searchUrl":"https://site.example.com/search/**.html",
         "detailUrl":"https://site.example.com/detail/fyid.html",
         "一级":".list li;a&&title;img&&data-src;.note&&Text;a&&href",
         "二级":{"title":"h1&&Text","img":".poster img&&src","desc":".desc&&Text",
                 "tabs":".tabs li","lists":".playlist a"}}
        """#
        let rule = WebViewRule.parse(ext: ext)
        XCTAssertEqual(rule.categories.map(\.id), ["1", "2"])
        XCTAssertEqual(rule.categories.map(\.name), ["电影", "电视剧"])
        XCTAssertEqual(rule.listSelector, ".list li")
        XCTAssertEqual(rule.itemTitle, "a&&title")
        XCTAssertEqual(rule.itemPic, "img&&data-src")
        XCTAssertEqual(rule.detailTitle, "h1&&Text")
        XCTAssertEqual(rule.episodeSelector, ".playlist a")

        let base = URL(string: "https://site.example.com/")!
        XCTAssertEqual(rule.categoryURL(categoryId: "2", page: 3, base: base)?.absoluteString,
                       "https://site.example.com/type/2/3.html")
        XCTAssertEqual(rule.searchURL(keyword: "abc", page: 1, base: base)?.absoluteString,
                       "https://site.example.com/search/abc.html")
        XCTAssertEqual(rule.detailURL(itemId: "7", base: base)?.absoluteString,
                       "https://site.example.com/detail/7.html")
    }

    func testRuleParseScriptAndEmpty() {
        let script = WebViewRule.parse(ext: "return {items: []};")
        XCTAssertEqual(script.script, "return {items: []};")
        XCTAssertNil(WebViewRule.parse(ext: nil).script)
        XCTAssertNil(WebViewRule.parse(ext: "  ").script)
        XCTAssertTrue(WebViewRule.parse(ext: nil).categories.isEmpty)
    }

    // MARK: 提取结果映射

    func testExtractionMapping() throws {
        let json = #"""
        {"categories":[{"id":"https://s.example.com/type/1","name":"电影"},
                       {"id":"https://s.example.com/type/1","name":"电影重复"}],
         "items":[{"id":"https://s.example.com/detail/1","title":"片一","pic":"https://s.example.com/p1.jpg","remarks":"HD"},
                  {"id":"https://s.example.com/detail/1","title":"重复"},
                  {"id":"","title":"无 id"},
                  {"id":"https://s.example.com/detail/2","title":"片二"}]}
        """#
        let root = try WebViewExtraction.parseRoot(json)
        XCTAssertEqual(WebViewExtraction.categories(from: root).count, 1)
        let items = WebViewExtraction.items(from: root)
        XCTAssertEqual(items.map(\.title), ["片一", "片二"])
        XCTAssertEqual(items[0].posterURL, "https://s.example.com/p1.jpg")
        XCTAssertFalse(WebViewExtraction.isEmpty(root))

        let catvod = try WebViewExtraction.parseRoot(
            #"{"list":[{"vod_id":"9","vod_name":"CatVod片","vod_pic":"https://s.example.com/c.jpg"}]}"#)
        XCTAssertEqual(WebViewExtraction.items(from: catvod).first?.title, "CatVod片")
    }

    func testExtractionDetailMapping() throws {
        let json = #"""
        {"detail":{"title":"合成剧","pic":"https://s.example.com/p.jpg","desc":"简介"},
         "lines":[{"name":"线路A","episodes":[
            {"title":"第1集","url":"https://s.example.com/play/1-1"},
            {"title":"第2集","url":"https://s.example.com/play/1-2"},
            {"title":"第2集重复","url":"https://s.example.com/play/1-2"}]},
          {"name":"空线","episodes":[]}]}
        """#
        let root = try WebViewExtraction.parseRoot(json)
        let detail = WebViewExtraction.detail(
            from: root, fallbackId: "id1", pageURL: "https://s.example.com/detail/1")
        XCTAssertEqual(detail.item.title, "合成剧")
        XCTAssertEqual(detail.lines.count, 1)
        XCTAssertEqual(detail.lines[0].episodes.count, 2)
        XCTAssertEqual(detail.lines[0].episodes[0].flag, "线路A")

        // 无集数时详情页本身作单集（play 再嗅探）。
        let empty = try WebViewExtraction.parseRoot(#"{"detail":{"title":"单页片"},"lines":[]}"#)
        let fallback = WebViewExtraction.detail(
            from: empty, fallbackId: "id2", pageURL: "https://s.example.com/detail/2")
        XCTAssertEqual(fallback.lines[0].episodes[0].urlHint, "https://s.example.com/detail/2")
    }

    // MARK: parse=1 信号

    func testParsePlayResultSniffSignal() {
        let config = SourceConfig(name: "合成源", kind: .quickJS,
                                  api: "https://fixture.local/spider.js",
                                  headers: ["X-Token": "1"])
        let episode = PlayEpisode(id: "e1", title: "第1集", urlHint: "ep1", flag: "线路A")
        let json = #"{"parse":1,"url":"https://site.example.com/play/1","header":{"Referer":"https://site.example.com/"}}"#
        XCTAssertThrowsError(try JSEngine.parsePlayResult(json: json, config: config, episode: episode)) { error in
            guard let sniff = error as? PlaySniffNeeded else {
                return XCTFail("应抛 PlaySniffNeeded，实际：\(error)")
            }
            XCTAssertEqual(sniff.url, "https://site.example.com/play/1")
            XCTAssertEqual(sniff.headers["Referer"], "https://site.example.com/")
            XCTAssertEqual(sniff.headers["X-Token"], "1")
        }
        // parse 为字符串 "1" 同样触发。
        let stringParse = #"{"parse":"1","url":"https://site.example.com/play/2"}"#
        XCTAssertThrowsError(try JSEngine.parsePlayResult(json: stringParse, config: config, episode: episode)) {
            XCTAssertTrue($0 is PlaySniffNeeded)
        }
        // parse=1 但已是直链：直接返回，不嗅探。
        let direct = #"{"parse":1,"url":"https://cdn.example.com/index.m3u8"}"#
        let result = try? JSEngine.parsePlayResult(json: direct, config: config, episode: episode)
        XCTAssertEqual(result?.url, "https://cdn.example.com/index.m3u8")
        XCTAssertEqual(result?.format, "m3u8")
    }

    // MARK: 引擎捷径（不开 WebView）

    func testSniffDirectURLShortcut() async throws {
        let result = try await WebViewEngine.sniff(
            url: "https://cdn.example.com/index.m3u8",
            headers: ["User-Agent": "KeepUA"])
        XCTAssertEqual(result.url, "https://cdn.example.com/index.m3u8")
        XCTAssertEqual(result.format, "m3u8")
        XCTAssertEqual(result.headers["User-Agent"], "KeepUA")
        XCTAssertNil(result.headers["Referer"])
    }

    func testPlayDirectHintShortcut() async throws {
        let engine = WebViewEngine()
        let config = SourceConfig(name: "站点", kind: .webView,
                                  api: "https://site.example.com/")
        let episode = PlayEpisode(id: "e1", title: "正片",
                                  urlHint: "https://cdn.example.com/movie.mp4")
        let result = try await engine.play(config: config, episode: episode)
        XCTAssertEqual(result.format, "mp4")
        XCTAssertNotNil(result.headers["User-Agent"])
    }

    func testInvalidConfig() async {
        let engine = WebViewEngine()
        let config = SourceConfig(name: "坏源", kind: .webView, api: "不是URL")
        do {
            _ = try await engine.home(config: config)
            XCTFail("应抛 invalidConfig")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("api"),
                          "实际：\(error.localizedDescription)")
        }
    }

    // MARK: 合成 HTML 真实 WKWebView

    func testGenericExtractionFromHTML() async throws {
        let html = """
        <html><head><title>合成站</title></head><body>
        <header><nav>
          <a href="/type/1.html">电影</a><a href="/type/2.html">电视剧</a>
          <a href="/login">登录</a>
        </nav></header>
        <ul class="vodlist">
          <li><a href="/detail/101.html" title="合成电影一">
            <img data-src="https://img.example.com/p101.jpg" alt="合成电影一">
            <span class="note">HD</span></a></li>
          <li><a href="/detail/102.html" title="合成电影二">
            <img src="https://img.example.com/p102.jpg" alt="合成电影二"></a></li>
        </ul>
        </body></html>
        """
        let root = try await WebViewEngine._testExtract(
            html: html, mode: "home", rule: WebViewRule())
        let categories = WebViewExtraction.categories(from: root)
        XCTAssertEqual(categories.map(\.name), ["电影", "电视剧"])
        let items = WebViewExtraction.items(from: root)
        XCTAssertEqual(items.map(\.title), ["合成电影一", "合成电影二"])
        XCTAssertEqual(items[0].id, "https://fixture.local/detail/101.html")
        XCTAssertEqual(items[0].posterURL, "https://img.example.com/p101.jpg")
        XCTAssertEqual(items[0].remarks, "HD")
    }

    func testRuleExtractionFromHTML() async throws {
        let rule = WebViewRule.parse(ext: #"""
        {"listSelector":".cards .card","itemTitle":".name@Text",
         "itemLink":"a@href","itemPic":"img@data-src","itemRemarks":".tag@Text"}
        """#)
        let html = """
        <html><body><div class="cards">
          <div class="card"><a href="/vod/201.html"><img data-src="https://img.example.com/a.jpg"></a>
            <div class="name">规则片一</div><div class="tag">更新至3集</div></div>
          <div class="card"><a href="/vod/202.html"><img data-src="https://img.example.com/b.jpg"></a>
            <div class="name">规则片二</div><div class="tag">完结</div></div>
        </div></body></html>
        """
        let root = try await WebViewEngine._testExtract(html: html, mode: "category", rule: rule)
        let items = WebViewExtraction.items(from: root)
        XCTAssertEqual(items.map(\.title), ["规则片一", "规则片二"])
        XCTAssertEqual(items[1].remarks, "完结")
        XCTAssertEqual(items[0].posterURL, "https://img.example.com/a.jpg")
    }

    func testDetailExtractionFromHTML() async throws {
        let html = """
        <html><head><title>合成剧 - 合成站</title>
        <meta property="og:image" content="https://img.example.com/poster.jpg">
        <meta name="description" content="合成简介"></head><body>
        <h1>合成剧</h1>
        <div class="playlist"><span>线路A</span>
          <ul>
            <li><a href="/play/301-1.html">第1集</a></li>
            <li><a href="/play/301-2.html">第2集</a></li>
          </ul>
        </div>
        </body></html>
        """
        let root = try await WebViewEngine._testExtract(
            html: html, mode: "detail", rule: WebViewRule())
        let detail = WebViewExtraction.detail(
            from: root, fallbackId: "https://fixture.local/detail/301.html",
            pageURL: "https://fixture.local/detail/301.html")
        XCTAssertEqual(detail.item.title, "合成剧")
        XCTAssertEqual(detail.item.posterURL, "https://img.example.com/poster.jpg")
        XCTAssertEqual(detail.lines.count, 1)
        XCTAssertEqual(detail.lines[0].episodes.map(\.title), ["第1集", "第2集"])
        XCTAssertEqual(detail.lines[0].episodes[0].urlHint,
                       "https://fixture.local/play/301-1.html")
    }

    func testSniffFromHTML() async throws {
        // video 元素直链 + fetch 钩子候选，评分应选 video 的 m3u8。
        let html = """
        <html><body>
        <video src="https://cdn.example.com/hls/index.m3u8" muted></video>
        <script>
          fetch('https://cdn.example.com/other/movie.mp4').catch(function(){});
        </script>
        </body></html>
        """
        let url = try await WebViewEngine._testSniff(html: html)
        XCTAssertEqual(url, "https://cdn.example.com/hls/index.m3u8")
    }

    func testCustomScriptExtraction() async throws {
        var rule = WebViewRule()
        rule.script = """
        return JSON.stringify({items: [{id: 'https://fixture.local/x/1',
          title: '脚本条目', pic: '', remarks: '脚本'}]});
        """
        let root = try await WebViewEngine._testExtract(
            html: "<html><body>空页面</body></html>", mode: "home", rule: rule)
        XCTAssertEqual(WebViewExtraction.items(from: root).first?.title, "脚本条目")
    }
}
