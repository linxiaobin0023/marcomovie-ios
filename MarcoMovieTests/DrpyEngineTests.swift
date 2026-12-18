import XCTest
@testable import MarcoMovie

/// drpy 引擎测试：合成规则 + mock 网络，不访问真实内容源。
final class DrpyEngineTests: XCTestCase {

    private let ruleCode = """
    var rule = {
      title: '示例站', host: 'https://demo.test', homeUrl: '/',
      url: '/vodshow/fyclass--------fypage---.html[/vodshow/fyclass.html]',
      searchUrl: '/search.html?wd=**',
      class_name: '电影&电视剧', class_url: '1&2',
      一级: '.list .item;.t&&Text;img&&data-src;.r&&Text;a&&href',
      推荐: '*', 搜索: '*',
      二级: {
        title: 'h1&&Text', img: '.pic img&&src',
        desc: '.info span:eq(0)&&Text;.info span:eq(1)&&Text',
        content: '.intro&&Text', tabs: '.tabs .tab', tab_text: 'Text',
        lists: '.eps:eq(#id) a', list_text: 'Text', list_url: 'href'
      }
    };
    """

    private func makeEngine() -> DrpyEngine {
        let pages: [String: String] = [
            "https://demo.test/": """
            <html><body><div class="list">
            <div class="item"><a href="/detail/101.html"><img data-src="/img/101.jpg">\
            <span class="t">示例电影</span><span class="r">HD</span></a></div>
            </div></body></html>
            """,
            "https://demo.test/detail/101.html": """
            <html><body><h1>示例电影</h1><div class="pic"><img src="/img/101.jpg"></div>
            <div class="info"><span>HD</span><span>2026</span></div>
            <p class="intro">简介</p>
            <div class="tabs"><span class="tab">线路A</span></div>
            <div class="eps"><a href="https://cdn.test/101.m3u8">正片</a></div>
            </body></html>
            """
        ]
        return DrpyEngine(
            scriptLoader: { [ruleCode] _ in
                JSScriptSource(code: DrpyEngine.composeScript(ruleCode: ruleCode),
                               baseURL: URL(string: "https://demo.test/rule.js"))
            },
            requestHandler: { request in
                JSHTTPResponse(status: pages[request.url] == nil ? 404 : 200,
                               headers: [:],
                               body: Data((pages[request.url] ?? "").utf8))
            }
        )
    }

    private var config: SourceConfig {
        SourceConfig(name: "示例站", kind: .nodeDrpy,
                     api: "https://demo.test/drpy2.min.js",
                     ext: "https://demo.test/rule.js")
    }

    func testHomeCategoryDetailPlay() async throws {
        let engine = makeEngine()
        let home = try await engine.home(config: config)
        XCTAssertEqual(home.categories.map(\.name), ["电影", "电视剧"])
        XCTAssertEqual(home.items.first?.title, "示例电影")
        XCTAssertEqual(home.items.first?.id, "https://demo.test/detail/101.html")

        let detail = try await engine.detail(config: config,
                                             itemId: "https://demo.test/detail/101.html")
        XCTAssertEqual(detail.item.title, "示例电影")
        XCTAssertEqual(detail.lines.first?.name, "线路A")
        XCTAssertEqual(detail.lines.first?.episodes.first?.urlHint,
                       "https://cdn.test/101.m3u8")

        let play = try await engine.play(
            config: config,
            episode: PlayEpisode(id: "1", title: "正片",
                                 urlHint: "https://cdn.test/101.m3u8", flag: "线路A"))
        XCTAssertEqual(play.url, "https://cdn.test/101.m3u8")
        XCTAssertEqual(play.format, "m3u8")
    }

    func testRuleCandidates() {
        // api=drpy 宿主、ext=规则 -> ext 优先
        XCTAssertEqual(DrpyEngine.ruleCandidates(config: config).first,
                       "https://demo.test/rule.js")
        // api 本身是规则
        let direct = SourceConfig(name: "直连", kind: .nodeDrpy,
                                  api: "https://demo.test/mysite.js")
        XCTAssertEqual(DrpyEngine.ruleCandidates(config: direct),
                       ["https://demo.test/mysite.js"])
        XCTAssertTrue(DrpyEngine.looksLikeRule("var rule = { title: 'x' };"))
        XCTAssertFalse(DrpyEngine.looksLikeRule("function home() {}"))
    }
}
