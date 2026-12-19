import XCTest
@testable import MarcoMovie

/// JS 引擎测试：合成 spider（数据写死 + mock req），不访问真实内容源。
final class JSEngineTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("JSEngineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// 合成 spider：覆盖 req 同步/异步、local、md5/base64、Promise 返回。
    private let syntheticSpider = """
    function init(ext) {
      local.set('ext', ext || '');
      log('init ext=' + ext);
    }
    function home(filter) {
      var res = req('https://fixture.local/home', { headers: { 'X-Test': '1' } });
      var data = JSON.parse(res.content);
      data.class = [{ type_id: '1', type_name: '电影' }];
      data.list.push({
        vod_id: 'md5-' + md5('abc'),
        vod_name: '桥函数条目',
        vod_remarks: base64Decode(base64Encode('HD'))
      });
      return JSON.stringify(data);
    }
    function category(tid, pg, filter, extend) {
      return JSON.stringify({ list: [
        { vod_id: tid + '-' + pg, vod_name: '分类条目', vod_pic: 'https://fixture.local/p.jpg' }
      ]});
    }
    function search(wd, quick, pg) {
      // 异步 req + Promise 返回形态。
      return new Promise(function(resolve) {
        req('https://fixture.local/search?wd=' + encodeURIComponent(wd), {
          complete: function(res) { resolve(res.content); }
        });
      });
    }
    function detail(ids) {
      return JSON.stringify({ list: [{
        vod_id: ids[0],
        vod_name: '合成详情',
        vod_content: '简介',
        vod_play_from: '线路A$$$线路B',
        vod_play_url: '第1集$ep1#第2集$ep2$$$正片$ep3'
      }]});
    }
    function play(flag, id, flags) {
      return JSON.stringify({
        parse: 0,
        url: 'https://fixture.local/play/' + encodeURIComponent(flag) + '/' + id + '.m3u8',
        header: { Referer: 'https://fixture.local/' }
      });
    }
    function __jsEvalReturn() {
      return { init: init, home: home, category: category,
               search: search, detail: detail, play: play };
    }
    """

    private func makeEngine(script: String,
                            modules: [String: String] = [:],
                            timeout: TimeInterval = 10) -> JSEngine {
        JSEngine(
            scriptLoader: { _ in
                JSScriptSource(code: script, baseURL: URL(string: "https://fixture.local/spider.js"))
            },
            moduleLoader: { url in
                guard let code = modules[url.absoluteString] else {
                    throw EngineError.network("合成模块不存在：\(url.absoluteString)")
                }
                return code
            },
            requestHandler: { request in
                if request.url.contains("/home") {
                    XCTAssertEqual(request.headers["X-Test"], "1")
                    let body = #"{"list":[{"vod_id":"100","vod_name":"首页条目","vod_pic":"https://fixture.local/a.jpg"}]}"#
                    return JSHTTPResponse(status: 200, headers: [:], body: Data(body.utf8))
                }
                if request.url.contains("/search") {
                    let body = #"{"list":[{"vod_id":"200","vod_name":"搜索结果"}]}"#
                    return JSHTTPResponse(status: 200, headers: [:], body: Data(body.utf8))
                }
                return JSHTTPResponse(status: 404, headers: [:], body: Data())
            },
            callTimeout: timeout,
            localStoreDirectory: tempDir
        )
    }

    private func makeConfig() -> SourceConfig {
        SourceConfig(name: "合成JS源",
                     kind: .quickJS,
                     api: "https://fixture.local/spider.js",
                     ext: "ext-value")
    }

    func testHomeCategorySearchDetailPlay() async throws {
        let engine = makeEngine(script: syntheticSpider)
        let config = makeConfig()

        let home = try await engine.home(config: config)
        XCTAssertEqual(home.categories.count, 1)
        XCTAssertEqual(home.categories[0].name, "电影")
        XCTAssertEqual(home.items.count, 2)
        XCTAssertEqual(home.items[0].title, "首页条目")
        // md5('abc') 已知值 + base64 往返。
        XCTAssertEqual(home.items[1].id, "md5-900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(home.items[1].remarks, "HD")

        let category = try await engine.category(config: config, categoryId: "1", page: 2)
        XCTAssertEqual(category.count, 1)
        XCTAssertEqual(category[0].id, "1-2")

        let search = try await engine.search(config: config, keyword: "测试", page: 1)
        XCTAssertEqual(search.count, 1)
        XCTAssertEqual(search[0].title, "搜索结果")

        let detail = try await engine.detail(config: config, itemId: "100")
        XCTAssertEqual(detail.item.title, "合成详情")
        XCTAssertEqual(detail.lines.count, 2)
        XCTAssertEqual(detail.lines[0].episodes.count, 2)
        XCTAssertEqual(detail.lines[0].episodes[0].flag, "线路A")

        let play = try await engine.play(config: config, episode: detail.lines[0].episodes[0])
        XCTAssertEqual(play.url, "https://fixture.local/play/%E7%BA%BF%E8%B7%AFA/ep1.m3u8")
        XCTAssertEqual(play.headers["Referer"], "https://fixture.local/")
        XCTAssertEqual(play.format, "m3u8")
    }

    func testModuleExportsSpider() async throws {
        let script = """
        module.exports = {
          home: function(filter) {
            return { class: [], list: [{ vod_id: '1', vod_name: 'exports条目' }] };
          }
        };
        """
        let engine = makeEngine(script: script)
        let home = try await engine.home(config: makeConfig())
        XCTAssertEqual(home.items.count, 1)
        XCTAssertEqual(home.items[0].title, "exports条目")
    }

    func testLocalStoragePersistsAcrossRuntimes() async throws {
        let script = """
        function home(filter) {
          var count = parseInt(local.get('count') || '0') + 1;
          local.set('count', String(count));
          return JSON.stringify({ class: [], list: [
            { vod_id: String(count), vod_name: '计数' }
          ]});
        }
        function __jsEvalReturn() { return { home: home }; }
        """
        let config = makeConfig()
        let first = try await makeEngine(script: script).home(config: config)
        XCTAssertEqual(first.items[0].id, "1")
        // 新引擎实例（新运行时）读同一 local 文件，计数继续。
        let second = try await makeEngine(script: script).home(config: config)
        XCTAssertEqual(second.items[0].id, "2")
    }

    func testSpiderExceptionThrowsReadableError() async {
        let script = """
        function home(filter) { throw new Error('合成异常'); }
        function __jsEvalReturn() { return { home: home }; }
        """
        let engine = makeEngine(script: script)
        do {
            _ = try await engine.home(config: makeConfig())
            XCTFail("应抛错")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("合成异常"),
                          "错误应带 JS 异常信息：\(error.localizedDescription)")
        }
    }

    func testCallTimeout() async {
        let script = """
        function home(filter) {
          return new Promise(function(resolve) {
            setTimeout(function() { resolve('{}'); }, 5000);
          });
        }
        function __jsEvalReturn() { return { home: home }; }
        """
        let engine = makeEngine(script: script, timeout: 1)
        let start = Date()
        do {
            _ = try await engine.home(config: makeConfig())
            XCTFail("应超时抛错")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("超时"),
                          "应为超时错误：\(error.localizedDescription)")
            XCTAssertLessThan(Date().timeIntervalSince(start), 4)
        }
    }

    func testDrpyRuleScriptReportsPending() async {
        let script = "var rule = { title: '合成规则', host: 'https://fixture.local' };"
        let engine = makeEngine(script: script)
        do {
            _ = try await engine.home(config: makeConfig())
            XCTFail("应抛错")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("drpy"),
                          "应提示 drpy 待接入：\(error.localizedDescription)")
        }
    }

    func testPlayResultArrayURL() throws {
        let config = makeConfig()
        let episode = PlayEpisode(id: "e1", title: "第1集", urlHint: "ep1", flag: "线路A")
        let json = #"{"parse":0,"url":["高清","https://fixture.local/hd.m3u8","标清","https://fixture.local/sd.m3u8"],"header":"{\"Referer\":\"https://fixture.local/\"}"}"#
        let result = try JSEngine.parsePlayResult(json: json, config: config, episode: episode)
        XCTAssertEqual(result.url, "https://fixture.local/hd.m3u8")
        XCTAssertEqual(result.headers["Referer"], "https://fixture.local/")
    }

    /// ESM：相对 import 内联（命名/默认/命名空间）+ 依赖再 import + export default。
    func testESMImportInlining() async throws {
        let script = """
        import { greeting, suffix as tail } from './lib/util.js';
        import config from './lib/config.js';
        import * as extra from './lib/extra.js';
        function home(filter) {
          return JSON.stringify({ class: [], list: [
            { vod_id: '1', vod_name: greeting + tail + config.mark + extra.bonus }
          ]});
        }
        export default { home: home };
        """
        let modules = [
            "https://fixture.local/lib/util.js": """
                import { base } from './base.js';
                export const greeting = base + '你好';
                export function suffix() { return ''; }
                export const suffixText = '！';
                """,
            "https://fixture.local/lib/base.js": "export const base = 'ESM-';",
            "https://fixture.local/lib/config.js": "export default { mark: '配置' };",
            "https://fixture.local/lib/extra.js": "export const bonus = '加成';",
        ]
        // util 的 suffix 导出是函数，脚本里 tail 直接拼接会带函数源码；
        // 改用 suffixText 验证 as 别名绑定。
        let fixed = script.replacingOccurrences(of: "suffix as tail", with: "suffixText as tail")
        let engine = makeEngine(script: fixed, modules: modules)
        let home = try await engine.home(config: makeConfig())
        XCTAssertEqual(home.items.count, 1)
        XCTAssertEqual(home.items[0].title, "ESM-你好！配置加成")
    }

    /// export default 对象形态（无 import）。
    func testExportDefaultSpider() async throws {
        let script = """
        const spider = {
          home: function(filter) {
            return { class: [], list: [{ vod_id: '9', vod_name: '默认导出条目' }] };
          }
        };
        export default spider;
        """
        let engine = makeEngine(script: script)
        let home = try await engine.home(config: makeConfig())
        XCTAssertEqual(home.items[0].title, "默认导出条目")
    }

    /// 压缩单行依赖（cat.js 类）：webpack 前置代码 + 行尾 `}export{...}`，
    /// export 不在行首也须转译（Run #16 实证失败形态）；对象键 export 不误伤。
    func testMinifiedDependencyExportList() async throws {
        let script = """
        import { Crypto, helper as h } from './lib/cat.js';
        function home(filter) {
          return JSON.stringify({ class: [], list: [
            { vod_id: '1', vod_name: Crypto.mark + h() }
          ]});
        }
        export default { home: home };
        """
        let modules = [
            "https://fixture.local/lib/cat.js":
                "var e={27:e=>{e.exports={v:1}}};var cache={};"
                + "function req(id){var m={exports:{}};e[id](m);return m.exports}"
                + "var opts={export:1};const Crypto={mark:'加密'+opts.export};"
                + "function helper(){return '助手'}export{Crypto,helper};",
        ]
        let engine = makeEngine(script: script, modules: modules)
        let home = try await engine.home(config: makeConfig())
        XCTAssertEqual(home.items.count, 1)
        XCTAssertEqual(home.items[0].title, "加密1助手")
    }

    /// 压缩单行入口：行中 import（`;import`）+ 行中 export default；
    /// 依赖为行中 export default 具名函数。
    func testMinifiedEntryMidLineImportAndExportDefault() async throws {
        let script = "var prefix='前缀';import getMark from './lib/mark.js';"
            + "const spider={home:function(filter){return JSON.stringify({class:[],list:["
            + "{vod_id:'1',vod_name:prefix+getMark()}]});}};export default spider;"
        let modules = [
            "https://fixture.local/lib/mark.js":
                "var m='标记';export default function getMark(){return m;}",
        ]
        let engine = makeEngine(script: script, modules: modules)
        let home = try await engine.home(config: makeConfig())
        XCTAssertEqual(home.items.count, 1)
        XCTAssertEqual(home.items[0].title, "前缀标记")
    }

    /// 再导出：export {a} from / export * from + 行中 export 声明与 export {c}。
    func testReExportAndStarExport() async throws {
        let script = """
        import { a, b, c } from './lib/index.js';
        function home(filter) {
          return JSON.stringify({ class: [], list: [
            { vod_id: '1', vod_name: a + b + c }
          ]});
        }
        export default { home: home };
        """
        let modules = [
            "https://fixture.local/lib/index.js":
                "export{a}from'./a.js';export*from'./b.js';var c='C';export{c};",
            "https://fixture.local/lib/a.js": "var a='A';export{a};",
            "https://fixture.local/lib/b.js": "var x=1;export const b='B'+x;",
        ]
        let engine = makeEngine(script: script, modules: modules)
        let home = try await engine.home(config: makeConfig())
        XCTAssertEqual(home.items.count, 1)
        XCTAssertEqual(home.items[0].title, "AB1C")
    }

    /// 顶层 await：脚本加载期 await 异步初始化后才导出 spider。
    func testTopLevelAwait() async throws {
        let script = """
        const mark = await new Promise(function(resolve) {
          setTimeout(function() { resolve('await完成'); }, 50);
        });
        function home(filter) {
          return JSON.stringify({ class: [], list: [
            { vod_id: '1', vod_name: mark }
          ]});
        }
        function __jsEvalReturn() { return { home: home }; }
        """
        let engine = makeEngine(script: script)
        let home = try await engine.home(config: makeConfig())
        XCTAssertEqual(home.items[0].title, "await完成")
    }

    /// pdfh/pdfa/pd 宿主桥：合成 HTML 覆盖 Text/属性提取、pdfa 列表、
    /// pd 相对 URL 拼接（根相对/目录相对/../）与 :eq 选择器。
    func testPdfhPdfaPdBridge() async throws {
        let script = """
        var html = '<ul class="list">'
          + '<li class="item"><a href="/vod/1.html" title="第一部">'
          + '<img data-original="https://img.example.com/1.jpg">'
          + '<span class="name"> 第一部   电影 </span></a></li>'
          + '<li class="item"><a href="detail/2.html" title="第二部">'
          + '<span class="name">第二部</span></a></li>'
          + '<li class="item"><a href="../vod/3.html">'
          + '<span class="name">第三部</span></a></li>'
          + '</ul>';
        function home(filter) {
          var items = pdfa(html, '.list li');
          var values = [
            pdfh(html, '.list .item:eq(0)&&.name&&Text'),
            pdfh(html, '.item:eq(1)&&a&&title'),
            pdfh(html, '.item.hot&&Text'),
            pdfh(items[1], 'a&&href'),
            String(items.length),
            pd(html, '.item:eq(0)&&a&&href', 'https://example.com/dir/page.html'),
            pd(html, '.item:eq(1)&&a&&href', 'https://example.com/dir/page.html'),
            pd(html, '.item:eq(2)&&a&&href', 'https://example.com/dir/page.html'),
            pdfh(html, '.item:eq(0)&&img&&data-original')
          ];
          return JSON.stringify({ class: [], list: values.map(function(v, i) {
            return { vod_id: String(i), vod_name: v === '' ? '(空)' : v };
          })});
        }
        function __jsEvalReturn() { return { home: home }; }
        """
        let engine = makeEngine(script: script)
        let home = try await engine.home(config: makeConfig())
        XCTAssertEqual(home.items.map(\.title), [
            "第一部 电影",
            "第二部",
            "(空)",
            "detail/2.html",
            "3",
            "https://example.com/vod/1.html",
            "https://example.com/dir/detail/2.html",
            "https://example.com/vod/3.html",
            "https://img.example.com/1.jpg",
        ])
    }

    /// .mjs class 形态（danmaku.mjs 实证）：export default 类 +
    /// export { X as Spider } + Java 风格 *Content 方法名 + play 带 danmaku。
    func testMjsClassSpiderWithContentMethods() async throws {
        let script = """
        class DanmakuSpider {
          init(extend) { this.extend = extend; }
          homeContent(filter) {
            return JSON.stringify({ class: [{ type_id: 'movie', type_name: '电影' }],
              list: [{ vod_id: '1', vod_name: '弹幕条目' }] });
          }
          detailContent(ids) {
            return JSON.stringify({ list: [{ vod_id: ids[0], vod_name: '弹幕条目',
              vod_play_from: '线路', vod_play_url: '第1集$https://fixture.local/v.m3u8?dmn=x&dme=1' }] });
          }
          playerContent(flag, id, vipFlags) {
            return JSON.stringify({ parse: 0, url: 'https://fixture.local/v.m3u8',
              danmaku: 'https://fixture.local/danmaku?name=x&ep=1' });
          }
        }
        export default DanmakuSpider
        export { DanmakuSpider as Spider }
        """
        let engine = makeEngine(script: script)
        let config = makeConfig()
        let home = try await engine.home(config: config)
        XCTAssertEqual(home.items[0].title, "弹幕条目")
        let detail = try await engine.detail(config: config, itemId: "1")
        XCTAssertEqual(detail.lines.count, 1)
        let episode = detail.lines[0].episodes[0]
        let play = try await engine.play(config: config, episode: episode)
        XCTAssertEqual(play.url, "https://fixture.local/v.m3u8")
        XCTAssertEqual(play.danmakuURL, "https://fixture.local/danmaku?name=x&ep=1")
    }

    func testScriptURLResolution() {
        let byAPI = SourceConfig(name: "a", kind: .quickJS, api: "https://example.com/x.js")
        XCTAssertEqual(JSScriptCache.scriptURL(for: byAPI), "https://example.com/x.js")
        let byExt = SourceConfig(name: "b", kind: .quickJS, api: "csp_JS",
                                 ext: "https://example.com/y.js")
        XCTAssertEqual(JSScriptCache.scriptURL(for: byExt), "https://example.com/y.js")
        let none = SourceConfig(name: "c", kind: .quickJS, api: "csp_JS")
        XCTAssertNil(JSScriptCache.scriptURL(for: none))
        let mjs = SourceConfig(name: "d", kind: .quickJS,
                               api: "https://example.com/danmaku.mjs?k=abc")
        XCTAssertEqual(JSScriptCache.scriptURL(for: mjs),
                       "https://example.com/danmaku.mjs?k=abc")
    }

    /// drpy2 官方站形态：home 仅返分类、homeVod 返首页条目，且 detail(vod_url) 要求 String 入参并调 split。
    func testDrpy2StyleHomeVodAndStringDetail() async throws {
        let script = """
        function home(filter) {
          return JSON.stringify({ class: [{ type_id: 'tv', type_name: '电视剧' }] });
        }
        function homeVod() {
          return JSON.stringify({ list: [
            { vod_id: 'tv$https://v.qq.com/x/cover/abc.html@@extra', vod_name: '官方剧集' }
          ]});
        }
        function detail(vod_url) {
          var fyclass = '';
          if (vod_url.indexOf('$') > -1) {
            var tmp = vod_url.split('$');
            fyclass = tmp[0];
            vod_url = tmp[1];
          }
          var detailUrl = vod_url.split('@@')[0];
          return JSON.stringify({ list: [{
            vod_id: detailUrl,
            vod_name: '官方剧集-' + fyclass,
            vod_play_from: '官方',
            vod_play_url: '第1集$' + detailUrl
          }]});
        }
        function DRPY() {}
        function getRule() { return {}; }
        export default { home, homeVod, detail, DRPY, getRule };
        """
        let engine = makeEngine(script: script)
        let config = makeConfig()
        let home = try await engine.home(config: config)
        XCTAssertEqual(home.categories.map(\.name), ["电视剧"])
        XCTAssertEqual(home.items.count, 1)
        XCTAssertEqual(home.items[0].title, "官方剧集")

        let detail = try await engine.detail(config: config, itemId: home.items[0].id)
        XCTAssertEqual(detail.item.title, "官方剧集-tv")
        XCTAssertEqual(detail.lines.first?.episodes.first?.urlHint,
                       "https://v.qq.com/x/cover/abc.html")
    }

    /// 普通 JS spider 未导 DRPY/homeVod 但 detail(id) 直接调字符串方法：首试数组抛 TypeError 后自动切字符串重试。
    func testPlainSpiderStringDetailFallback() async throws {
        let script = """
        module.exports = {
          home: function() {
            return JSON.stringify({ class: [], list: [{ vod_id: 'cat$99', vod_name: '回退测试' }] });
          },
          detail: function(id) {
            var parts = id.split('$');
            return JSON.stringify({ list: [{
              vod_id: parts[1],
              vod_name: '分类-' + parts[0],
              vod_play_from: '默认',
              vod_play_url: '正片$https://fixture.local/99.m3u8'
            }]});
          }
        };
        """
        let engine = makeEngine(script: script)
        let detail = try await engine.detail(config: makeConfig(), itemId: "cat$99")
        XCTAssertEqual(detail.item.id, "99")
        XCTAssertEqual(detail.item.title, "分类-cat")
    }
}
