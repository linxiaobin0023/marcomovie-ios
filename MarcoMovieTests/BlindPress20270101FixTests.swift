import XCTest
@testable import MarcoMovie

/// Blind Press 2027-01-01 全路径实按修复回归：
/// 详情下载 m3u8 路由、筛选类型行污染、网盘简介内部串、
/// 点网盘文件自动播放所点文件、插件条目年份/地区字段。
/// 复按残留 2 小问题：回首页筛选面板收起、插件导入
/// sheet 说明文字透过按钮重叠。
final class BlindPress20270101FixTests: XCTestCase {

    // MARK: - 阻断：详情下载 m3u8 不走分片

    func testDownloadRoutingByFormatVariants() {
        // 后缀命中。
        XCTAssertTrue(DownloadManager.shouldRouteToHLS(
            url: "https://example.com/live/index.m3u8", format: nil))
        // 无后缀但格式提示命中（hls/mpegurl 变体此前漏判）。
        XCTAssertTrue(DownloadManager.shouldRouteToHLS(
            url: "https://example.com/play?id=1", format: "m3u8"))
        XCTAssertTrue(DownloadManager.shouldRouteToHLS(
            url: "https://example.com/play?id=1", format: "hls"))
        XCTAssertTrue(DownloadManager.shouldRouteToHLS(
            url: "https://example.com/play?id=1",
            format: "application/vnd.apple.mpegurl"))
        // 普通媒体文件不误判。
        XCTAssertFalse(DownloadManager.shouldRouteToHLS(
            url: "https://example.com/movie.mp4", format: "mp4"))
        XCTAssertFalse(DownloadManager.shouldRouteToHLS(
            url: "https://example.com/play?id=1", format: nil))
    }

    func testDownloadRecordConvertedToHLSInPlace() {
        // 详情解析地址无后缀、format 为空时先单文件下，
        // 响应实为播放列表后原地转分片：同 id/请求头保留，
        // URL 换重定向终点，进度清零，不让用户重新发起。
        let id = UUID()
        let record = DownloadRecord(
            id: id, title: "心诉 第5集",
            url: "https://example.com/play?id=5",
            state: "downloading", progress: 0.9,
            headers: ["Referer": "https://example.com/"],
            downloadedBytes: 1234, totalBytes: 5678)
        let converted = DownloadManager.convertedToHLSRecord(
            record,
            finalURL: URL(string: "https://cdn.example.com/vod/5/index.m3u8"))
        XCTAssertEqual(converted.id, id)
        XCTAssertTrue(converted.isHLS)
        XCTAssertEqual(converted.url,
                       "https://cdn.example.com/vod/5/index.m3u8")
        XCTAssertEqual(converted.headers, ["Referer": "https://example.com/"])
        XCTAssertEqual(converted.state, "pending")
        XCTAssertEqual(converted.progress, 0)
        XCTAssertNil(converted.downloadedBytes)
        XCTAssertTrue(converted.fileName?.hasSuffix("/index.m3u8") ?? false)
        // 终点非 http(s) 时保留原 URL。
        let kept = DownloadManager.convertedToHLSRecord(
            record, finalURL: URL(string: "file:///tmp/x.m3u8"))
        XCTAssertEqual(kept.url, record.url)
    }

    // MARK: - 筛选类型行混入源数据值

    func testTypeTokensStripNonTypeValues() {
        // 转换插件源旧包 tags：「备注 / 年份 / 地区 / 类型」。
        XCTAssertEqual(
            HomeFilterPolicy.typeTokens("更新至第14集 / 2026 / 大陆 / 国产剧"),
            ["国产剧"])
        XCTAssertEqual(
            HomeFilterPolicy.typeTokens("已完结 / 2026 / 大陆 / 国产剧"),
            ["国产剧"])
        XCTAssertEqual(
            HomeFilterPolicy.typeTokens("HD中字 / 大陆综艺"),
            ["大陆综艺"])
        XCTAssertEqual(
            HomeFilterPolicy.typeTokens("HD国语 / 2027 / 剧情"),
            ["剧情"])
        // 真类型串不受影响。
        XCTAssertEqual(HomeFilterPolicy.typeTokens("剧情 / 犯罪"),
                       ["剧情", "犯罪"])
        XCTAssertEqual(HomeFilterPolicy.typeTokens("国产剧、连续剧"),
                       ["国产剧", "连续剧"])
    }

    func testFilterDimensionsExcludePollutedTypes() {
        let items = [
            MediaItem(id: "1", title: "甲",
                      typeName: "更新至第05集 / 2027 / 大陆 / 大陆综艺"),
            MediaItem(id: "2", title: "乙",
                      typeName: "已完结 / 2028 / 香港 / 港台综艺"),
        ]
        let dims = HomeFilterPolicy.dimensions(from: items,
                                               currentYear: 2027)
        XCTAssertFalse(dims.types.contains { $0.contains("更新") })
        XCTAssertFalse(dims.types.contains("2027"))
        XCTAssertFalse(dims.types.contains("2028"))
        XCTAssertFalse(dims.types.contains("大陆"))
        XCTAssertTrue(dims.types.contains("大陆综艺"))
    }

    // MARK: - 网盘简介内部串不展示

    func testDisplayDescriptionHidesInternalString() {
        let internalItem = MediaItem(
            id: "1", title: "文件.mp4",
            description: "quark######abc123######文件.mp4######0")
        XCTAssertNil(internalItem.displayDescription)
        let normal = MediaItem(id: "2", title: "片",
                               description: "  一段正常简介。 ")
        XCTAssertEqual(normal.displayDescription, "一段正常简介。")
        XCTAssertNil(MediaItem(id: "3", title: "片").displayDescription)
        XCTAssertNil(MediaItem(id: "4", title: "片",
                               description: "   ").displayDescription)
    }

    // MARK: - 点网盘文件自动播放所点文件

    func testClickedFileEpisodeBeatsFirstAndHistory() {
        let lines: [(name: String, episodeTitles: [String])] = [
            (name: "夸克原画", episodeTitles: [
                "[2.5 GB]S01E01 4KHDR.mp4",
                "[45.4 MB]夸克网盘能干什么.mp4",
                "[100 MB]其他.mp4",
            ]),
        ]
        let hit = DetailAutoplayPolicy.clickedFileEpisode(
            itemTitle: "[45.4 MB]夸克网盘能干什么.mp4", lines: lines)
        XCTAssertEqual(hit?.lineIndex, 0)
        XCTAssertEqual(hit?.episodeIndex, 1)
        // 集名无大小前缀时归一仍命中。
        let hit2 = DetailAutoplayPolicy.clickedFileEpisode(
            itemTitle: "[45.4 MB]夸克网盘能干什么.mp4",
            lines: [(name: "夸克原画",
                     episodeTitles: ["S01E01.mp4", "夸克网盘能干什么.mp4"])])
        XCTAssertEqual(hit2?.episodeIndex, 1)
        // 普通影视条目（片名）不触发，历史/首集口径不变。
        XCTAssertNil(DetailAutoplayPolicy.clickedFileEpisode(
            itemTitle: "心诉",
            lines: [(name: "V", episodeTitles: ["第1集", "第2集"])]))
        // 文件形态但剧集里没有同名文件：不猜。
        XCTAssertNil(DetailAutoplayPolicy.clickedFileEpisode(
            itemTitle: "不存在.mp4", lines: lines))
    }

    func testHistoryFastPathGateForClickedFile() {
        // 所点文件与历史集不同：不走历史快路。
        XCTAssertFalse(DetailAutoplayPolicy.historyFastPathAllowed(
            itemTitle: "[45.4 MB]夸克网盘能干什么.mp4",
            historyEpisodeTitle: "[2.5 GB]S01E01 4KHDR.mp4"))
        // 同一文件：快路照常。
        XCTAssertTrue(DetailAutoplayPolicy.historyFastPathAllowed(
            itemTitle: "[45.4 MB]夸克网盘能干什么.mp4",
            historyEpisodeTitle: "夸克网盘能干什么.mp4"))
        // 普通影视条目：快路照常。
        XCTAssertTrue(DetailAutoplayPolicy.historyFastPathAllowed(
            itemTitle: "心诉", historyEpisodeTitle: "第4集"))
    }

    // MARK: - 插件条目年份/地区独立字段

    func testPluginMapItemsYearAreaFields() {
        let json = """
        {"items":[{"id":7,"title":"甲","cover":"",
        "year":"2026","area":"大陆","tags":["国产剧","剧情"],
        "total_episodes":14,"is_finished":false}]}
        """
        let policy = HGPluginMediaPolicy(declaredOrigins: [])
        let items = HGPluginEngine.mapItems(
            json, pluginId: "com.example.test", policy: policy)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.year, "2026")
        XCTAssertEqual(items.first?.area, "大陆")
        XCTAssertEqual(items.first?.typeName, "国产剧 / 剧情")
        // 数字年份同样认，空串归 nil。
        XCTAssertEqual(HGPluginEngine.cardText(NSNumber(value: 2027)),
                       "2027")
        XCTAssertNil(HGPluginEngine.cardText("  "))
        XCTAssertNil(HGPluginEngine.cardText(nil))
    }

    // MARK: - 复按残留：回首页筛选面板收起

    func testFilterPanelCollapsesOnCurrentCategoryTap() {
        // 已在推荐点「推荐」chip：收面板（此前 guard 直接返回，
        // 面板仍展开）。
        XCTAssertTrue(HomeFilterPanelPolicy.collapsesOnCategoryTap(
            selectedCategoryId: nil, tappedCategoryId: nil))
        // 已在某分类点同分类 chip：同样只收面板。
        XCTAssertTrue(HomeFilterPanelPolicy.collapsesOnCategoryTap(
            selectedCategoryId: "movie", tappedCategoryId: "movie"))
        // 点其他分类/回推荐：走切分类路径（清选择+收面板），
        // 不走同类收起。
        XCTAssertFalse(HomeFilterPanelPolicy.collapsesOnCategoryTap(
            selectedCategoryId: nil, tappedCategoryId: "movie"))
        XCTAssertFalse(HomeFilterPanelPolicy.collapsesOnCategoryTap(
            selectedCategoryId: "movie", tappedCategoryId: nil))
        XCTAssertFalse(HomeFilterPanelPolicy.collapsesOnCategoryTap(
            selectedCategoryId: "movie", tappedCategoryId: "tv"))
    }

    func testDoubleTapCloseNotReopenedBySecondTap() {
        let collapsedAt = Date(timeIntervalSince1970: 1_000)
        // 双击分类条关闭：第一击同类 chip 收起，第二击双击
        // 手势（0.5s 内）不得再打开。
        XCTAssertTrue(HomeFilterPanelPolicy.shouldIgnoreDoubleTapOpen(
            lastCategoryTapCollapse: collapsedAt,
            now: collapsedAt.addingTimeInterval(0.2)))
        // 面板原本关着双击打开：无收起记录，照常打开。
        XCTAssertFalse(HomeFilterPanelPolicy.shouldIgnoreDoubleTapOpen(
            lastCategoryTapCollapse: nil, now: collapsedAt))
        // 单击推荐收起后稍后再双击打开：超过窗口不吞。
        XCTAssertFalse(HomeFilterPanelPolicy.shouldIgnoreDoubleTapOpen(
            lastCategoryTapCollapse: collapsedAt,
            now: collapsedAt.addingTimeInterval(0.6)))
    }

    func testHomeReselectDetection() {
        // 已在首页再点首页：收面板信号。
        XCTAssertTrue(MMRootTabRouting.isHomeReselect(
            current: MMRootTab.home.rawValue,
            newValue: MMRootTab.home.rawValue))
        // 从其他 Tab 切回首页：不算再点（离开时已收起）。
        XCTAssertFalse(MMRootTabRouting.isHomeReselect(
            current: MMRootTab.search.rawValue,
            newValue: MMRootTab.home.rawValue))
        // 离开首页/其他 Tab 再点：不触发首页收起。
        XCTAssertFalse(MMRootTabRouting.isHomeReselect(
            current: MMRootTab.home.rawValue,
            newValue: MMRootTab.search.rawValue))
        XCTAssertFalse(MMRootTabRouting.isHomeReselect(
            current: MMRootTab.search.rawValue,
            newValue: MMRootTab.search.rawValue))
    }

    // MARK: - 复按残留：插件 sheet 说明文字透出

    func testPluginSheetContentClearsBottomBar() {
        // 滚动内容底部净空盖过整条固定底栏（上 10+按钮高+下 12），
        // 脚注滚到底整段停在底栏上方，不被按钮压住。
        XCTAssertEqual(PluginSheetLayout.bottomBarHeight,
                       10 + MMDesign.Layout.primaryButtonHeight + 12)
        XCTAssertGreaterThanOrEqual(
            PluginSheetLayout.contentBottomInset,
            PluginSheetLayout.bottomBarHeight
                + MMDesign.Layout.sheetBottomInset)
    }
}
