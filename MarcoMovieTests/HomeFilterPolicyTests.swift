import XCTest
@testable import MarcoMovie

/// 首页筛选纯逻辑（2026-12-27）：维度提取、本地过滤、排序、
/// 清除。面板/分页手势走模拟器 Blind Press 实按，不在此测。
final class HomeFilterPolicyTests: XCTestCase {

    private func item(_ id: String, type: String? = nil,
                      area: String? = nil, year: String? = nil,
                      rating: Double? = nil) -> MediaItem {
        MediaItem(id: id, title: "片\(id)", year: year, area: area,
                  typeName: type, rating: rating)
    }

    private var sample: [MediaItem] {
        [
            item("1", type: "剧情 / 犯罪", area: "中国大陆",
                 year: "2024", rating: 8.1),
            item("2", type: "喜剧", area: "美国", year: "2023年",
                 rating: 9.0),
            item("3", type: "剧情", area: "大陆", year: "2024",
                 rating: nil),
            item("4", type: nil, area: nil, year: nil, rating: 7.0),
        ]
    }

    func testDimensionsExtractAndRank() {
        let dims = HomeFilterPolicy.dimensions(from: sample,
                                               currentYear: 2026)
        // 剧情出现 2 次排首；复合类型串拆词；预设补齐其后。
        XCTAssertEqual(dims.types.first, "剧情")
        XCTAssertTrue(dims.types.contains("犯罪"))
        XCTAssertTrue(dims.types.contains("喜剧"))
        XCTAssertTrue(dims.types.contains("科幻")) // 安卓预设
        XCTAssertEqual(dims.years.first, "2026")
        XCTAssertTrue(dims.years.contains("2024"))
        XCTAssertTrue(dims.years.contains("2023"))
        XCTAssertTrue(dims.areas.contains("中国大陆"))
        XCTAssertTrue(dims.areas.contains("日本")) // 安卓预设
        XCTAssertTrue(dims.hasMetadata)
    }

    func testDimensionsPresetWhenNoMetadata() {
        // 源条目无资料时面板不空：安卓预设维度兜底，
        // 远程通道可拿预设条件请求源站。
        let dims = HomeFilterPolicy.dimensions(from: [
            item("1", type: "未知", area: "其他", year: "未知"),
            item("2"),
        ], currentYear: 2026)
        XCTAssertEqual(dims.types, HomeFilterPolicy.presetTypes)
        XCTAssertEqual(dims.areas, HomeFilterPolicy.presetAreas)
        XCTAssertEqual(dims.years.first, "2026")
        XCTAssertEqual(dims.years.count, 15)
    }

    func testApplyTypeAreaYear() {
        var sel = HomeFilterSelection()
        sel.type = "剧情"
        XCTAssertEqual(HomeFilterPolicy.apply(sample, selection: sel)
            .map(\.id), ["1", "3"])

        sel.area = "大陆" // 包含匹配：中国大陆/大陆都中
        XCTAssertEqual(HomeFilterPolicy.apply(sample, selection: sel)
            .map(\.id), ["1", "3"])

        sel.year = "2023"
        XCTAssertTrue(HomeFilterPolicy.apply(sample, selection: sel)
            .isEmpty)
    }

    func testApplySortsStableAndMissingLast() {
        var sel = HomeFilterSelection()
        sel.sort = .ratingDesc
        // 无评分沉底，同分保持源序。
        XCTAssertEqual(HomeFilterPolicy.apply(sample, selection: sel)
            .map(\.id), ["2", "1", "4", "3"])

        sel.sort = .yearDesc
        XCTAssertEqual(HomeFilterPolicy.apply(sample, selection: sel)
            .map(\.id), ["1", "3", "2", "4"])

        sel.sort = .yearAsc
        XCTAssertEqual(HomeFilterPolicy.apply(sample, selection: sel)
            .map(\.id), ["2", "1", "3", "4"])

        sel.sort = .recommended
        XCTAssertEqual(HomeFilterPolicy.apply(sample, selection: sel)
            .map(\.id), ["1", "2", "3", "4"])
    }

    func testSelectionActiveCountAndClear() {
        var sel = HomeFilterSelection()
        XCTAssertFalse(sel.isActive)
        sel.type = "剧情"
        sel.sort = .ratingDesc
        XCTAssertEqual(sel.activeCount, 2)
        sel.clear()
        XCTAssertFalse(sel.isActive)
        XCTAssertEqual(sel.sort, .recommended)
    }

    func testYearAndTypeTokenParsing() {
        XCTAssertEqual(HomeFilterPolicy.yearValue("2024年"), "2024")
        XCTAssertEqual(HomeFilterPolicy.yearValue("上映 1999"), "1999")
        XCTAssertNil(HomeFilterPolicy.yearValue("未知"))
        XCTAssertNil(HomeFilterPolicy.yearValue(nil))
        XCTAssertEqual(HomeFilterPolicy.typeTokens("国产剧、连续剧"),
                       ["国产剧", "连续剧"])
        XCTAssertEqual(HomeFilterPolicy.typeTokens(nil), [])
    }

    // MARK: - 远程通道（extend 组装 / filters 解析）

    func testExtendFromLocalSelection() {
        var sel = HomeFilterSelection()
        sel.type = "剧情"
        sel.area = "中国大陆"
        sel.year = "2024"
        // 无远程定义：维度名作键、地区归一（安卓 remoteValues）。
        XCTAssertEqual(
            HomeFilterPolicy.extend(selection: sel, definitions: [],
                                    supportsRemote: true),
            ["class": "剧情", "area": "大陆", "year": "2024"])
        // 引擎不支持远程：空传参，只本地过滤。
        XCTAssertTrue(HomeFilterPolicy.extend(
            selection: sel, definitions: [],
            supportsRemote: false).isEmpty)
    }

    func testExtendFromRemoteDefinitions() {
        let defs = [
            SourceFilterDefinition(
                key: "cateId", label: "类型", dimension: "class",
                choices: [SourceFilterChoice(label: "剧情", value: "11")],
                remote: true),
            SourceFilterDefinition(
                key: "by", label: "排序", dimension: "sort",
                choices: [SourceFilterChoice(label: "最新", value: "time")],
                remote: true),
        ]
        var sel = HomeFilterSelection()
        sel.pickRemote(dimension: "class",
                       choice: SourceFilterChoice(label: "剧情",
                                                  value: "11"))
        sel.pickRemote(dimension: "sort",
                       choice: SourceFilterChoice(label: "最新",
                                                  value: "time"))
        sel.area = "美国" // 无定义维度走本地键
        XCTAssertEqual(sel.type, "剧情") // 镜像展示名供本地核对
        XCTAssertEqual(sel.activeCount, 3)
        XCTAssertEqual(
            HomeFilterPolicy.extend(selection: sel, definitions: defs,
                                    supportsRemote: true),
            ["cateId": "11", "by": "time", "area": "美国"])
        // 再点取消远程维度。
        sel.pickRemote(dimension: "class", choice: nil)
        XCTAssertNil(sel.type)
        XCTAssertEqual(
            HomeFilterPolicy.extend(selection: sel, definitions: defs,
                                    supportsRemote: true),
            ["by": "time", "area": "美国"])
    }

    func testFilterParserCatVodShape() {
        let json = """
        {"class":[],"list":[],"filters":{"2":[
          {"key":"class","name":"类型","value":[
            {"n":"全部","v":""},{"n":"剧情","v":"剧情"},
            {"n":"喜剧","v":"喜剧"}]},
          {"key":"area","name":"地区","value":[
            {"n":"大陆","v":"大陆"},{"n":"美国","v":"美国"}]},
          {"key":"year","name":"年份","value":[
            {"n":"2026","v":"2026"},{"n":"2025","v":"2025"}]},
          {"key":"by","name":"排序","value":[
            {"n":"最新","v":"time"},{"n":"最热","v":"hits"}]}
        ]}}
        """
        let parsed = SourceFilterParser.parse(json: json)
        let defs = parsed["2"] ?? []
        XCTAssertEqual(defs.map(\.dimension),
                       ["class", "area", "year", "sort"])
        XCTAssertEqual(defs.first?.choices.map(\.label), ["剧情", "喜剧"])
        XCTAssertEqual(defs.last?.label, "排序")
        XCTAssertTrue(defs.allSatisfy(\.remote))
    }

    func testFilterParserTolerantShapes() {
        // 数组形态挂通配；选项纯字符串；单选项组丢弃。
        let json = """
        {"filter":[{"key":"lang","name":"语言",
                     "values":["国语","粤语","英语"]},
                    {"key":"year","name":"年份","value":["2026"]}]}
        """
        let parsed = SourceFilterParser.parse(json: json)
        XCTAssertEqual(parsed["*"]?.map(\.dimension), ["lang"])
        XCTAssertEqual(parsed["*"]?.first?.choices.count, 3)
        XCTAssertTrue(SourceFilterParser.parse(json: "{}").isEmpty)
        XCTAssertTrue(SourceFilterParser.parse(json: "not json").isEmpty)
    }

    // MARK: - 分页吸附

    func testPagerSnapTarget() {
        // 位移过 30% 翻页；小位移回弹；首末不循环。
        XCTAssertEqual(HomePagerPolicy.snapTarget(
            offset: -140, predictedOffset: -140, width: 400,
            hasPrevious: true, hasNext: true), 1)
        XCTAssertEqual(HomePagerPolicy.snapTarget(
            offset: 140, predictedOffset: 140, width: 400,
            hasPrevious: true, hasNext: true), -1)
        XCTAssertEqual(HomePagerPolicy.snapTarget(
            offset: -60, predictedOffset: -80, width: 400,
            hasPrevious: true, hasNext: true), 0)
        XCTAssertEqual(HomePagerPolicy.snapTarget(
            offset: -200, predictedOffset: -200, width: 400,
            hasPrevious: true, hasNext: false), 0)
        // 甩动预测过 55% 且真实位移足够：翻页。
        XCTAssertEqual(HomePagerPolicy.snapTarget(
            offset: -40, predictedOffset: -260, width: 400,
            hasPrevious: false, hasNext: true), 1)
        // 预测与位移反向不翻。
        XCTAssertEqual(HomePagerPolicy.snapTarget(
            offset: -40, predictedOffset: 260, width: 400,
            hasPrevious: true, hasNext: true), 0)
    }

    func testPagerResistedOffset() {
        XCTAssertEqual(HomePagerPolicy.resistedOffset(
            -100, hasPrevious: true, hasNext: true), -100)
        XCTAssertEqual(HomePagerPolicy.resistedOffset(
            -100, hasPrevious: true, hasNext: false), -35)
        XCTAssertEqual(HomePagerPolicy.resistedOffset(
            100, hasPrevious: false, hasNext: true), 35)
    }

    func testRemoteAppliedToleratesMissingMetadataAndRangeYears() {
        // 源站远程筛选返回列表项常不含 area/year/细分类：不得被本地二次过滤误杀，
        // 但明确带有冲突地区/年份的条目仍须剔除。
        let sparse = [
            item("10", type: "电影", area: nil, year: nil, rating: 7.5),
            item("11", type: nil, area: "美国", year: "2024", rating: 8.8),
            item("12", type: nil, area: "日本", year: "2024", rating: 9.0),
            item("13", type: nil, area: "美国", year: "2018", rating: 8.0),
        ]
        var sel = HomeFilterSelection()
        sel.pickRemote(dimension: "class", choice: SourceFilterChoice(label: "动作片", value: "动作"))
        sel.pickLocal(dimension: "area", label: "美国")
        sel.pickLocal(dimension: "year", label: "2024")
        let kept = HomeFilterPolicy.apply(sparse, selection: sel, remoteApplied: true)
        XCTAssertEqual(kept.map(\.id), ["10", "11"])

        // 区间年份标签（如「2010-2019」「更早」）不按精确单年误杀。
        var rangeSel = HomeFilterSelection()
        rangeSel.pickRemote(dimension: "year", choice: SourceFilterChoice(label: "2010-2019", value: "2010-2019"))
        XCTAssertNil(HomeFilterPolicy.exactFourDigitYear("2010-2019"))
        XCTAssertNil(HomeFilterPolicy.exactFourDigitYear("更早"))
        XCTAssertEqual(HomeFilterPolicy.exactFourDigitYear("2024年"), "2024")
        let rangeKept = HomeFilterPolicy.apply(
            [item("a", year: "2015"), item("b", year: nil)],
            selection: rangeSel, remoteApplied: true)
        XCTAssertEqual(rangeKept.map(\.id), ["a", "b"])
    }

}
