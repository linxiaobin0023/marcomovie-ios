import XCTest
@testable import MarcoMovie

/// 线 A（2026-12-23）：详情返回底栏消失修复 + 短剧形态区分/
/// 海报选片纯逻辑。只测可测的状态/策略层；TabBar 真实显隐
/// （官方 Liquid Glass/legacy dock）由主线模拟器点按路径验收：
/// 五 Tab 各进详情→按钮返回/手势返回/切 Tab，底栏必须恢复。
final class ShortDramaFormAndTabBarTests: XCTestCase {

    // MARK: 底栏 dock token 自愈

    @MainActor
    func testDockRestoreAllHealsLeakedTokens() {
        let dock = LegacyDockState()
        let detail = UUID()
        let authorPage = UUID()
        dock.hide(detail)
        dock.hide(authorPage)
        XCTAssertTrue(dock.isHidden)

        // 模拟 cover 收起漏发 onDisappear：token 泄漏后根页
        // onAppear 的 restoreAll 必须一次清干净，五 Tab 恢复底栏。
        dock.restoreAll()
        XCTAssertFalse(dock.isHidden)
        XCTAssertTrue(dock.hiddenTokens.isEmpty)

        // 自愈后二级页再 hide 仍生效（切回停在详情的 Tab）。
        dock.hide(detail)
        XCTAssertTrue(dock.isHidden)
        dock.show(detail)
        XCTAssertFalse(dock.isHidden)
    }

    @MainActor
    func testDockRestoreAllOnEmptyIsNoOp() {
        let dock = LegacyDockState()
        dock.restoreAll()
        XCTAssertFalse(dock.isHidden)
    }

    // MARK: 短剧徽标策略

    private func item(title: String = "某剧",
                      typeName: String? = nil,
                      remarks: String? = nil) -> MediaItem {
        MediaItem(id: title, title: title, remarks: remarks,
                  typeName: typeName)
    }

    func testBadgeInShortCategoryShelf() {
        // 站在短剧分类货架前：整架明示，哪怕单条信号弱。
        XCTAssertTrue(ShortDramaFormPolicy.shouldBadge(
            item: item(), sourceKind: .httpCms, categoryName: "短剧"))
        XCTAssertTrue(ShortDramaFormPolicy.shouldBadge(
            item: item(), sourceKind: .httpCms, categoryName: "微短剧"))
    }

    func testBadgeConfirmedOnNormalSource() {
        // typeName 强信号 45 + 集数 20 = confirmed，普通源也标。
        XCTAssertTrue(ShortDramaFormPolicy.shouldBadge(
            item: item(typeName: "短剧", remarks: "全80集"),
            sourceKind: .httpCms))
    }

    func testNoBadgeForLongDramaByEpisodeCountAlone() {
        // 长剧 60 集完结：集数+完结只有 25 分，绝不误标。
        XCTAssertFalse(ShortDramaFormPolicy.shouldBadge(
            item: item(typeName: "电视剧", remarks: "全60集"),
            sourceKind: .httpCms, categoryName: "电视剧"))
        XCTAssertFalse(ShortDramaFormPolicy.shouldBadge(
            item: item(remarks: "更新至40集"), sourceKind: .quickJS))
    }

    func testCandidateBadgedOnlyOnPluginSource() {
        // typeName 强信号单独 45 = candidate：插件源标，普通源不标。
        let candidate = item(typeName: "短剧")
        XCTAssertTrue(ShortDramaFormPolicy.shouldBadge(
            item: candidate, sourceKind: .hgPlugin))
        XCTAssertFalse(ShortDramaFormPolicy.shouldBadge(
            item: candidate, sourceKind: .httpCms))
        XCTAssertFalse(ShortDramaFormPolicy.shouldBadge(
            item: candidate, sourceKind: nil))
    }

    func testNoBadgeForMovieOrTitleKeywordAlone() {
        XCTAssertFalse(ShortDramaFormPolicy.shouldBadge(
            item: item(title: "短剧之王", typeName: "电影", remarks: "HD"),
            sourceKind: .httpCms, categoryName: "电影"))
    }

    // MARK: 集数角标 / 已看进度

    func testEpisodeBadgeText() {
        XCTAssertEqual(ShortDramaFormPolicy.episodeBadgeText(
            totalEpisodes: 80, remarks: "更新至12集"), "更新至12集")
        XCTAssertEqual(ShortDramaFormPolicy.episodeBadgeText(
            totalEpisodes: nil, remarks: "全80集"), "全80集")
        XCTAssertEqual(ShortDramaFormPolicy.episodeBadgeText(
            totalEpisodes: 80, remarks: nil), "共80集")
        XCTAssertEqual(ShortDramaFormPolicy.episodeBadgeText(
            totalEpisodes: 80, remarks: "HD"), "共80集")
        XCTAssertNil(ShortDramaFormPolicy.episodeBadgeText(
            totalEpisodes: nil, remarks: "HD"))
        XCTAssertNil(ShortDramaFormPolicy.episodeBadgeText(
            totalEpisodes: 0, remarks: nil))
    }

    func testWatchedEpisodeParsing() {
        XCTAssertEqual(ShortDramaFormPolicy.watchedEpisodeIndex(
            episodeTitle: "第12集"), 11)
        XCTAssertEqual(ShortDramaFormPolicy.watchedEpisodeIndex(
            episodeTitle: "EP3"), 2)
        XCTAssertNil(ShortDramaFormPolicy.watchedEpisodeIndex(
            episodeTitle: "正片"))
        XCTAssertNil(ShortDramaFormPolicy.watchedEpisodeIndex(
            episodeTitle: nil))
        XCTAssertEqual(ShortDramaFormPolicy.watchedText(
            episodeTitle: "第12集", totalEpisodes: 80),
            "看到第12集 / 共80集")
        XCTAssertEqual(ShortDramaFormPolicy.watchedText(
            episodeTitle: "第12集", totalEpisodes: nil), "看到第12集")
    }

    // MARK: 海报选片逻辑

    private func feedItem(id: String,
                          title: String,
                          typeName: String? = nil,
                          source: SourceConfig) -> ShortDramaFeedItem {
        ShortDramaFeedItem(
            id: id, source: source,
            item: MediaItem(id: id, title: title, typeName: typeName))
    }

    private var sourceA: SourceConfig {
        SourceConfig(name: "插件源", kind: .hgPlugin, api: "a")
    }
    private var sourceB: SourceConfig {
        SourceConfig(name: "普通源", kind: .httpCms, api: "b")
    }

    func testPosterChannelsExcludeFormWordsAndDedup() {
        let a = sourceA
        let items = [
            feedItem(id: "1", title: "甲", typeName: "都市", source: a),
            feedItem(id: "2", title: "乙", typeName: "短剧", source: a),
            feedItem(id: "3", title: "丙", typeName: "都市", source: a),
            feedItem(id: "4", title: "丁", typeName: "逆袭", source: a),
            feedItem(id: "5", title: "戊", typeName: nil, source: a),
        ]
        XCTAssertEqual(ShortDramaPosterBrowseLogic.channels(items: items),
                       ["都市", "逆袭"])
    }

    func testPosterFilterByChannelSourceQueryFavorites() {
        let a = sourceA, b = sourceB
        let items = [
            feedItem(id: "1", title: "都市夜归人", typeName: "都市", source: a),
            feedItem(id: "2", title: "山村小神医", typeName: "逆袭", source: b),
            feedItem(id: "3", title: "都市神豪", typeName: "都市", source: b),
        ]
        let logic = ShortDramaPosterBrowseLogic.self
        XCTAssertEqual(logic.filter(items: items, channel: "都市",
                                    sourceId: nil, query: "",
                                    favoriteIDs: []).map(\.id),
                       ["1", "3"])
        XCTAssertEqual(logic.filter(items: items,
                                    channel: logic.channelAll,
                                    sourceId: b.id, query: "都市",
                                    favoriteIDs: []).map(\.id),
                       ["3"])
        XCTAssertEqual(logic.filter(items: items,
                                    channel: logic.channelFavorites,
                                    sourceId: nil, query: "",
                                    favoriteIDs: ["2"]).map(\.id),
                       ["2"])
        XCTAssertEqual(logic.filter(items: items,
                                    channel: logic.channelHot,
                                    sourceId: nil, query: "",
                                    favoriteIDs: []).map(\.id),
                       ["1", "2", "3"])
    }

    func testPosterHotAndMergeKeepSupplyOrder() {
        let a = sourceA
        let items = (1...12).map {
            feedItem(id: "\($0)", title: "剧\($0)", source: a)
        }
        XCTAssertEqual(ShortDramaPosterBrowseLogic.hotItems(items: items)
            .map(\.id), (1...9).map(String.init))
        let merged = ShortDramaPosterBrowseLogic.merge(
            existing: Array(items.prefix(3)),
            incoming: [items[2], items[3]])
        XCTAssertEqual(merged.map(\.id), ["1", "2", "3", "4"])
    }

    func testPosterSourcesDedupPreservingOrder() {
        let a = sourceA, b = sourceB
        let items = [
            feedItem(id: "1", title: "甲", source: a),
            feedItem(id: "2", title: "乙", source: b),
            feedItem(id: "3", title: "丙", source: a),
        ]
        XCTAssertEqual(ShortDramaPosterBrowseLogic.sources(items: items)
            .map(\.id), [a.id, b.id])
    }
}
