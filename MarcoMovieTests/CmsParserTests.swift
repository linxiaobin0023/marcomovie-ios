import XCTest
@testable import MarcoMovie

/// `CmsParser` 解析与容错测试（内嵌 JSON，无网络）。
final class CmsParserTests: XCTestCase {

    // MARK: - 首页

    func testParseHomeCategoriesAndItems() throws {
        let json = """
        {
          "code": 1,
          "class": [
            { "type_id": 1, "type_name": "电影" },
            { "type_id": "2", "type_name": "电视剧" }
          ],
          "list": [
            {
              "vod_id": 1001,
              "vod_name": "示例电影",
              "vod_pic": "https://cdn.example.com/a.jpg",
              "vod_remarks": "HD",
              "vod_year": "2024",
              "vod_area": "大陆",
              "type_name": "电影"
            },
            {
              "vod_id": "1002",
              "vod_name": "示例剧集",
              "vod_pic": "//cdn.example.com/b.jpg",
              "vod_year": 2023
            }
          ]
        }
        """
        let result = try CmsParser.parseHome(data: Data(json.utf8))

        XCTAssertEqual(result.categories.count, 2)
        XCTAssertEqual(result.categories[0].id, "1")
        XCTAssertEqual(result.categories[0].name, "电影")
        XCTAssertEqual(result.categories[1].id, "2")

        XCTAssertEqual(result.items.count, 2)
        let first = result.items[0]
        XCTAssertEqual(first.id, "1001")
        XCTAssertEqual(first.title, "示例电影")
        XCTAssertEqual(first.posterURL, "https://cdn.example.com/a.jpg")
        XCTAssertEqual(first.remarks, "HD")
        XCTAssertEqual(first.year, "2024")
        XCTAssertEqual(first.area, "大陆")
        XCTAssertEqual(first.typeName, "电影")

        let second = result.items[1]
        XCTAssertEqual(second.id, "1002")
        // 协议相对海报补 https:，Int 年份转字符串，缺失字段为 nil。
        XCTAssertEqual(second.posterURL, "https://cdn.example.com/b.jpg")
        XCTAssertEqual(second.year, "2023")
        XCTAssertNil(second.remarks)
        XCTAssertNil(second.area)
    }

    func testParseHomeMissingListAndClass() throws {
        let result = try CmsParser.parseHome(data: Data(#"{"code":1}"#.utf8))
        XCTAssertTrue(result.categories.isEmpty)
        XCTAssertTrue(result.items.isEmpty)
    }

    // MARK: - 列表

    func testParseListSkipsInvalidItems() throws {
        let json = """
        {
          "list": [
            { "vod_id": 1, "vod_name": "正常条目" },
            { "vod_name": "缺 id 应被跳过" },
            { "vod_id": 3 },
            { "vod_id": "", "vod_name": "空 id 应被跳过" },
            "不是对象"
          ]
        }
        """
        let items = try CmsParser.parseList(data: Data(json.utf8))
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].id, "1")
        XCTAssertEqual(items[0].title, "正常条目")
        XCTAssertNil(items[0].posterURL)
        XCTAssertNil(items[0].description)
    }

    func testParseListMissingListReturnsEmpty() throws {
        let items = try CmsParser.parseList(data: Data(#"{"code":0,"msg":"无数据"}"#.utf8))
        XCTAssertTrue(items.isEmpty)
    }

    func testParseListRootArray() throws {
        let json = #"[{"vod_id": 7, "vod_name": "根数组条目"}]"#
        let items = try CmsParser.parseList(data: Data(json.utf8))
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].id, "7")
    }

    func testParseInvalidJSONThrowsParseError() {
        XCTAssertThrowsError(try CmsParser.parseList(data: Data("<html>error</html>".utf8))) { error in
            guard case EngineError.parse = error else {
                return XCTFail("应抛 EngineError.parse，实际：\(error)")
            }
        }
        XCTAssertThrowsError(try CmsParser.parseList(data: Data())) { error in
            guard case EngineError.parse = error else {
                return XCTFail("空数据应抛 EngineError.parse，实际：\(error)")
            }
        }
    }

    // MARK: - 详情与播放线路

    func testParseDetailPlayLines() throws {
        let json = """
        {
          "list": [
            {
              "vod_id": 2001,
              "vod_name": "示例剧集",
              "vod_content": "<p>简介&nbsp;内容</p>",
              "vod_play_from": "线路A$$$线路B",
              "vod_play_url": "第1集$https://cdn.example.com/a1.m3u8#第2集$https://cdn.example.com/a2.m3u8$$$https://cdn.example.com/b1.mp4"
            }
          ]
        }
        """
        let detail = try CmsParser.parseDetail(data: Data(json.utf8))

        XCTAssertEqual(detail.item.id, "2001")
        XCTAssertEqual(detail.item.description, "简介 内容")
        XCTAssertEqual(detail.lines.count, 2)

        XCTAssertEqual(detail.lines[0].name, "线路A")
        XCTAssertEqual(detail.lines[0].episodes.count, 2)
        XCTAssertEqual(detail.lines[0].episodes[0].title, "第1集")
        XCTAssertEqual(detail.lines[0].episodes[0].urlHint, "https://cdn.example.com/a1.m3u8")
        XCTAssertEqual(detail.lines[0].episodes[1].title, "第2集")

        // 无标题的分集自动编号。
        XCTAssertEqual(detail.lines[1].name, "线路B")
        XCTAssertEqual(detail.lines[1].episodes.count, 1)
        XCTAssertEqual(detail.lines[1].episodes[0].title, "第1集")
        XCTAssertEqual(detail.lines[1].episodes[0].urlHint, "https://cdn.example.com/b1.mp4")
    }

    func testParseDetailMissingPlayFromNamesLinesAutomatically() throws {
        let json = """
        {
          "list": [
            {
              "vod_id": "2002",
              "vod_name": "无线路名",
              "vod_play_url": "正片$https://cdn.example.com/x.m3u8$$$正片$https://cdn.example.com/y.m3u8"
            }
          ]
        }
        """
        let detail = try CmsParser.parseDetail(data: Data(json.utf8))
        XCTAssertEqual(detail.lines.count, 2)
        XCTAssertEqual(detail.lines[0].name, "线路1")
        XCTAssertEqual(detail.lines[1].name, "线路2")
    }

    func testParseDetailWithoutPlayURLHasNoLines() throws {
        let json = #"{"list":[{"vod_id":2003,"vod_name":"无播放地址"}]}"#
        let detail = try CmsParser.parseDetail(data: Data(json.utf8))
        XCTAssertEqual(detail.item.title, "无播放地址")
        XCTAssertTrue(detail.lines.isEmpty)
    }

    func testParseDetailEmptyListThrowsEmptyResult() {
        XCTAssertThrowsError(try CmsParser.parseDetail(data: Data(#"{"list":[]}"#.utf8))) { error in
            guard case EngineError.emptyResult = error else {
                return XCTFail("应抛 EngineError.emptyResult，实际：\(error)")
            }
        }
    }

    // MARK: - URL 拼接

    func testBuildURLPreservesExistingQuery() throws {
        let url = try HttpCmsEngine.buildURL(
            api: "https://example.com/api.php/provide/vod/?token=abc&ac=list",
            query: [("ac", "detail"), ("ids", "1001")]
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["token"], "abc")
        XCTAssertEqual(items["ac"], "detail")
        XCTAssertEqual(items["ids"], "1001")
    }

    func testBuildURLRejectsInvalidAPI() {
        XCTAssertThrowsError(try HttpCmsEngine.buildURL(api: "不是地址", query: [("ac", "list")])) { error in
            guard case EngineError.invalidConfig = error else {
                return XCTFail("应抛 EngineError.invalidConfig，实际：\(error)")
            }
        }
        XCTAssertThrowsError(try HttpCmsEngine.buildURL(api: "", query: []))
    }
}
