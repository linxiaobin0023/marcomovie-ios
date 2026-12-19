import XCTest
@testable import MarcoMovie

/// Codex 269c299 移植单测：清晰度成对数组/proxy 过滤、parse=1 嗅探信号、mediaOnly。
final class CspCodexPortTests: XCTestCase {
    func testQualityPairsKeepHeadersDanmakuAndIgnoreInvalidCandidates() throws {
        let episode = PlayEpisode(id: "1", title: "1", urlHint: "page")
        let json = #"""
        {"parse":0,"url":["未配置","http://127.0.0.1:-1/proxy", "备用", null,
         "高清", "https://example.com/movie.mp4?token=fixture", "标清", "https://example.com/other.mp4"],
         "header":"{\"Referer\":\"https://example.com/\",\"User-Agent\":\"Fixture\"}",
         "danmaku":"https://example.com/danmaku.xml"}
        """#
        let result = try CspResultParser.parsePlay(json: json, episode: episode)
        XCTAssertEqual(result.url, "https://example.com/movie.mp4?token=fixture")
        XCTAssertEqual(result.format, "mp4")
        XCTAssertEqual(result.headers, ["Referer": "https://example.com/", "User-Agent": "Fixture"])
        XCTAssertEqual(result.danmakuURL, "https://example.com/danmaku.xml")
        let proxy = #"{"url":["高清","http://127.0.0.1:-1/proxy?type=dash"]}"#
        XCTAssertThrowsError(try CspResultParser.parsePlay(json: proxy, episode: episode)) { error in
            XCTAssertTrue(error.localizedDescription.contains("本地代理"))
        }
        let malformed = #"{"url":["https://example.com/label",null,"未配对"]}"#
        XCTAssertThrowsError(try CspResultParser.parsePlay(json: malformed, episode: episode))
    }

    func testSniffSignalPreservesPageHeadersAndDanmaku() throws {
        let episode = PlayEpisode(id: "1", title: "1", urlHint: "page")
        let json = #"{"parse":"1","url":["默认","https://example.com/watch"],"header":{"User-Agent":"UA"},"danmaku":"https://example.com/d.xml"}"#
        XCTAssertThrowsError(try CspResultParser.parsePlay(json: json, episode: episode)) { error in
            let page = error as? PlaySniffNeeded
            XCTAssertEqual(page?.url, "https://example.com/watch")
            XCTAssertEqual(page?.headers["User-Agent"], "UA")
            XCTAssertEqual(page?.danmakuURL, "https://example.com/d.xml")
        }
    }

    func testMediaOnlyFiltersActionAndFolder() throws {
        let json = #"{"list":[{"vod_id":"a","vod_name":"操作","action":"settings"},{"vod_id":"d","vod_name":"目录","vod_tag":"folder"},{"vod_id":7,"vod_name":"电影"}]}"#
        XCTAssertEqual(try CspResultParser.parseList(json: json, mediaOnly: true).map(\.id), ["7"])
        XCTAssertEqual(try CspResultParser.parseList(json: json).count, 3)
    }
}
