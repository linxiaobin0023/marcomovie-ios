import XCTest
@testable import MarcoMovie

/// 定版线 B（2026-12-23）：资源隔离。用户确认口径——首页=剧集
/// 模式、第二 Tab=短剧模式、接口资源不混；短剧 Tab 可用普通源
/// 短剧分类但不混影视剧，首页不混短剧资源且主页历史不展示
/// 短剧观看历史（2026-12-23 用户决定，数据不删）；搜索/收藏/
/// 历史总页跨模式保留徽标标识、点短剧条目进短剧形态不串扰。
/// 全部合成数据，不触真实源/凭证/网络。
final class ShortDramaIsolationTests: XCTestCase {

    private func item(_ title: String,
                      typeName: String? = nil,
                      remarks: String? = nil) -> MediaItem {
        MediaItem(id: title, title: title, remarks: remarks,
                  typeName: typeName)
    }

    private var ordinary: SourceConfig {
        SourceConfig(name: "普通源", kind: .httpCms, api: "x")
    }
    private var generalPlugin: SourceConfig {
        SourceConfig(name: "采集插件", kind: .hgPlugin, api: "x")
    }
    private var dedicatedPlugin: SourceConfig {
        SourceConfig(name: "黄果短剧", kind: .hgPlugin, api: "x")
    }

    private func accepts(_ media: MediaItem,
                         categoryName: String? = nil,
                         topicTitle: String? = nil,
                         searchKeyword: String? = nil,
                         source: SourceConfig?) -> Bool {
        ShortDramaIsolationPolicy.acceptsForShortDramaFeed(
            item: media,
            classification: ShortDramaClassifier.classify(
                item: media, categoryName: categoryName,
                topicTitle: topicTitle, searchKeyword: searchKeyword),
            source: source)
    }

    // MARK: 首页隔离（排除短剧、不误杀影视剧）

    func testHomeCategoriesDropShortShelvesOnly() {
        let categories = [
            MediaCategory(id: "1", name: "电影"),
            MediaCategory(id: "2", name: "电视剧"),
            MediaCategory(id: "3", name: "短剧"),
            MediaCategory(id: "4", name: "微短剧"),
            MediaCategory(id: "5", name: "竖屏专区"),
            MediaCategory(id: "6", name: "都市"),
        ]
        XCTAssertEqual(
            ShortDramaIsolationPolicy.homeCategories(
                categories, source: ordinary).map(\.name),
            ["电影", "电视剧", "都市"])
        // 专用短剧源整源不进首页：分类栏为空。
        XCTAssertTrue(ShortDramaIsolationPolicy.homeCategories(
            categories, source: dedicatedPlugin).isEmpty)
    }

    func testHomeItemsExcludeShortFormKeepSeries() {
        let items = [
            item("确认短剧", typeName: "短剧", remarks: "全80集"),
            item("长河落日", typeName: "电视剧", remarks: "全60集"),
            item("短剧之王", typeName: "电影", remarks: "HD"),
            // 普通源 candidate（信号不足以定性）：保留防误杀。
            item("疑似条目", typeName: "短剧"),
            item("普通电影", typeName: "电影", remarks: "HD"),
        ]
        XCTAssertEqual(
            ShortDramaIsolationPolicy.homeItems(
                items, source: ordinary).map(\.title),
            ["长河落日", "短剧之王", "疑似条目", "普通电影"])
    }

    func testHomeItemsExcludeWholeShortShelfAndPluginCandidate() {
        // 站在短剧货架前整架排除（首页分类栏已不展示该架，
        // 此为摄入层防线）；插件源 candidate 同样排除。
        let shelf = [item("甲"), item("乙", typeName: "都市")]
        XCTAssertTrue(ShortDramaIsolationPolicy.homeItems(
            shelf, source: ordinary, categoryName: "短剧").isEmpty)
        XCTAssertTrue(ShortDramaIsolationPolicy.homeItems(
            [item("插件候选", typeName: "短剧")],
            source: generalPlugin).isEmpty)
    }

    func testHomeItemsExcludeDedicatedSourceEntirely() {
        // 专用短剧源单条信号弱（rejected 档）也整源排除：
        // 整源即短剧货架，不靠单条打分漏进首页。
        let weak = item("都市夜归人", typeName: "都市", remarks: "全80集")
        XCTAssertEqual(
            ShortDramaClassifier.classify(item: weak).tier, .rejected)
        XCTAssertTrue(ShortDramaIsolationPolicy.homeItems(
            [weak], source: dedicatedPlugin).isEmpty)
        // 同一条目在普通源保留（不误杀）。
        XCTAssertEqual(ShortDramaIsolationPolicy.homeItems(
            [weak], source: ordinary).count, 1)
    }

    // MARK: 主页历史过滤（短剧不展示、数据不删）

    private func historyEntry(
        _ media: MediaItem, source: SourceConfig
    ) -> (record: HistoryRecord, source: SourceConfig) {
        (HistoryRecord(sourceId: source.id, sourceName: source.name,
                       item: media, episodeTitle: "第1集",
                       positionSeconds: 10, durationSeconds: 100),
         source)
    }

    func testHomeHistoryMixedKeepsOnlySeries() {
        let entries = [
            historyEntry(item("确认短剧", typeName: "短剧",
                              remarks: "全80集"), source: ordinary),
            historyEntry(item("长河落日", typeName: "电视剧",
                              remarks: "全60集"), source: ordinary),
            // 专用短剧源弱信号条目整源算短剧，主页历史同样过滤。
            historyEntry(item("都市夜归人", typeName: "都市",
                              remarks: "全80集"), source: dedicatedPlugin),
            // 普通源 candidate 信号不足以定性，保留防误杀影视剧。
            historyEntry(item("疑似条目", typeName: "短剧"),
                         source: ordinary),
            historyEntry(item("普通电影", typeName: "电影",
                              remarks: "HD"), source: ordinary),
        ]
        XCTAssertEqual(
            ShortDramaIsolationPolicy.homeHistoryEntries(entries)
                .map(\.record.item.title),
            ["长河落日", "疑似条目", "普通电影"])
        // 只过滤主页展示：入参历史本身不被删除/改动。
        XCTAssertEqual(entries.count, 5)
    }

    func testHomeHistoryAllShortDramaIsEmpty() {
        // 全是短剧时主页历史区为空（视图以 isEmpty 隐藏整区，
        // 不留空壳标题栏）。
        let entries = [
            historyEntry(item("确认短剧", typeName: "短剧",
                              remarks: "全80集"), source: ordinary),
            historyEntry(item("弱信号剧", typeName: "都市",
                              remarks: "全80集"), source: dedicatedPlugin),
            historyEntry(item("插件候选", typeName: "短剧"),
                         source: generalPlugin),
        ]
        XCTAssertTrue(
            ShortDramaIsolationPolicy.homeHistoryEntries(entries).isEmpty)
        XCTAssertTrue(
            ShortDramaIsolationPolicy.homeHistoryEntries([]).isEmpty)
    }

    // MARK: 短剧 Tab 隔离（负向过滤 + candidate 收紧）

    func testFeedRejectsNegativeFormEvenOnShortShelf() {
        // 短剧分类里塞的电视剧/电影：货架强信号也不准入。
        XCTAssertFalse(accepts(item("塞入的长剧", typeName: "电视剧",
                                    remarks: "全40集"),
                               categoryName: "短剧", source: ordinary))
        XCTAssertFalse(accepts(item("塞入的电影", typeName: "电影"),
                               categoryName: "微短剧", source: ordinary))
        XCTAssertFalse(accepts(item("塞入的综艺", typeName: "综艺"),
                               topicTitle: "热门短剧",
                               source: generalPlugin))
        // 搜索兜底搜到的电影不进 Feed。
        XCTAssertFalse(accepts(item("讲短剧的电影", typeName: "电影"),
                               searchKeyword: "短剧", source: ordinary))
        // typeName 同时含短剧词不否决，交打分定性。
        XCTAssertTrue(accepts(item("双标剧", typeName: "短剧·电视剧",
                                   remarks: "全60集"),
                              categoryName: "短剧", source: ordinary))
    }

    func testFeedAcceptsConfirmedAndShelfCandidates() {
        // 普通源短剧分类条目可用（用户口径）。
        XCTAssertTrue(accepts(item("分类短剧", remarks: "全60集"),
                              categoryName: "短剧", source: ordinary))
        // 中信号分类 candidate 有货架证据，准入。
        XCTAssertTrue(accepts(item("漫剧甲"),
                              categoryName: "漫剧", source: ordinary))
        // typeName 中信号 + 集数 candidate 有货架证据，准入。
        XCTAssertTrue(accepts(item("漫剧乙", typeName: "漫剧",
                                   remarks: "更新至30集"),
                              source: ordinary))
        // 专题中信号 candidate 准入。
        XCTAssertTrue(accepts(item("专题漫剧"),
                              topicTitle: "动态漫专区",
                              source: generalPlugin))
        // home confirmed（type 强信号+集数）准入。
        XCTAssertTrue(accepts(item("闪婚总裁", typeName: "短剧",
                                   remarks: "更新至45集"),
                              source: ordinary))
    }

    func testFeedCandidateTighteningRejectsWeakEvidence() {
        // 仅标题蹭词 + 集数 candidate：多为影视剧，不进 Feed。
        let titleOnly = item("短剧风云", remarks: "全80集")
        XCTAssertEqual(
            ShortDramaClassifier.classify(item: titleOnly).tier, .candidate)
        XCTAssertFalse(accepts(titleOnly, source: ordinary))
        XCTAssertFalse(accepts(titleOnly, source: generalPlugin))
        // 仅搜索命中、无集数证据 candidate：不进。
        XCTAssertFalse(accepts(item("搜到的无名片"),
                               searchKeyword: "短剧", source: ordinary))
        // 搜索兜底 + 集数（连载形态）candidate：保留供给。
        XCTAssertTrue(accepts(item("搜到的连载", remarks: "更新至30集"),
                              searchKeyword: "短剧", source: ordinary))
        // 专用短剧源整源背书：弱证据 candidate 也准入。
        XCTAssertTrue(accepts(titleOnly, source: dedicatedPlugin))
        // rejected 永不准入（长剧靠集数到不了 candidate）。
        XCTAssertFalse(accepts(item("长河落日", typeName: "电视剧",
                                    remarks: "全60集"),
                               source: dedicatedPlugin))
    }

    func testSnapshotCardRecheckUsesSameRules() {
        // 旧快照 confirmed 电视剧卡：上屏前复核挡下。
        XCTAssertFalse(ShortDramaIsolationPolicy.acceptsFeedCard(
            item: item("旧快照长剧", typeName: "电视剧"),
            score: 60, signals: [.category("短剧")], source: ordinary))
        // 旧快照弱证据 candidate 卡挡下，货架 candidate 放行。
        XCTAssertFalse(ShortDramaIsolationPolicy.acceptsFeedCard(
            item: item("旧快照蹭词剧"),
            score: 45, signals: [.titleKeyword, .episodeCount(80)],
            source: ordinary))
        XCTAssertTrue(ShortDramaIsolationPolicy.acceptsFeedCard(
            item: item("旧快照漫剧"),
            score: 40, signals: [.category("漫剧")], source: ordinary))
    }

    // MARK: 跨模式形态判定与点按分流一致

    func testOpenFormMatchesBadgeJudgement() {
        let cases: [(MediaItem, SourceConfig?)] = [
            (item("确认短剧", typeName: "短剧", remarks: "全80集"), ordinary),
            (item("长河落日", typeName: "电视剧", remarks: "全60集"), ordinary),
            (item("弱信号剧", typeName: "都市", remarks: "全80集"),
             dedicatedPlugin),
            (item("疑似条目", typeName: "短剧"), ordinary),
            (item("疑似条目", typeName: "短剧"), generalPlugin),
            (item("确认短剧", typeName: "短剧", remarks: "全80集"), nil),
        ]
        for (media, source) in cases {
            let isShort = ShortDramaIsolationPolicy.isShortDramaForm(
                item: media, source: source)
            XCTAssertEqual(
                ShortDramaIsolationPolicy.openForm(
                    item: media, source: source),
                isShort ? .shortDrama : .series,
                "\(media.title) 徽标与分流必须一致")
        }
        XCTAssertEqual(ShortDramaIsolationPolicy.openForm(
            item: item("弱信号剧", typeName: "都市"),
            source: dedicatedPlugin), .shortDrama)
        XCTAssertEqual(ShortDramaIsolationPolicy.openForm(
            item: item("疑似条目", typeName: "短剧"),
            source: ordinary), .series)
    }

    func testModeTargetCarriesHistoryResume() {
        let source = ordinary
        let media = item("追的短剧", typeName: "短剧", remarks: "全80集")
        let history = HistoryRecord(
            sourceId: source.id, sourceName: source.name, item: media,
            episodeTitle: "第12集", positionSeconds: 34,
            durationSeconds: 120)
        let target = ShortDramaModeTarget.make(
            item: media, source: source, history: history)
        XCTAssertEqual(target.episodeIndex, 11)
        XCTAssertEqual(target.resumeSeconds, 34)
        let fresh = ShortDramaModeTarget.make(
            item: media, source: source, history: nil)
        XCTAssertEqual(fresh.episodeIndex, 0)
        XCTAssertEqual(fresh.resumeSeconds, 0)
    }

    func testSingleItemProviderFeedsOnlyTappedDrama() async throws {
        let source = dedicatedPlugin
        let media = item("点中的短剧", typeName: "都市", remarks: "全80集")
        let provider = ShortDramaSingleItemProvider(
            target: ShortDramaModeTarget(
                item: media, source: source,
                episodeIndex: 11, resumeSeconds: 34))
        let page = try await provider.loadFeed(cursor: nil)
        XCTAssertEqual(page.items.count, 1)
        XCTAssertEqual(page.items.first?.item.title, "点中的短剧")
        XCTAssertEqual(page.items.first?.episodeIndex, 11)
        XCTAssertEqual(page.items.first?.totalEpisodes, 80)
        XCTAssertEqual(page.items.first?.resumeSeconds, 34)
        XCTAssertNil(page.nextCursor)
    }

    // MARK: 聚合器集成（普通源短剧分类可用、影视不混入）

    private final class FakeProvider: ShortDramaSourceProviding {
        var homes: [String: (categories: [MediaCategory],
                             items: [MediaItem])] = [:]
        var categoryItems: [String: [MediaItem]] = [:]
        var searchItems: [String: [MediaItem]] = [:]

        func home(config: SourceConfig) async throws
            -> (categories: [MediaCategory], items: [MediaItem]) {
            homes[config.name] ?? ([], [])
        }
        func category(config: SourceConfig, categoryId: String,
                      page: Int) async throws -> [MediaItem] {
            page == 1 ? (categoryItems["\(config.name)|\(categoryId)"] ?? [])
                      : []
        }
        func search(config: SourceConfig, keyword: String,
                    page: Int) async throws -> [MediaItem] {
            searchItems[config.name] ?? []
        }
        func topics(config: SourceConfig) async throws -> [HGTopic] { [] }
        func topicItems(config: SourceConfig, slug: String,
                        page: Int) async throws -> [MediaItem] { [] }
        func detail(config: SourceConfig,
                    itemId: String) async throws -> MediaDetail {
            throw EngineError.emptyResult("合成无详情")
        }
        func play(config: SourceConfig,
                  episode: PlayEpisode) async throws -> PlayResult {
            PlayResult(url: "https://example.invalid/v.m3u8",
                       format: "m3u8")
        }
    }

    func testAggregatorIsolationEndToEnd() async {
        let provider = FakeProvider()
        provider.homes["普通源"] = (
            [MediaCategory(id: "1", name: "电视剧"),
             MediaCategory(id: "2", name: "短剧")],
            [item("首页长剧", typeName: "电视剧", remarks: "全40集"),
             item("标题蹭词剧", remarks: "全80集")])
        provider.categoryItems["普通源|2"] = [
            item("分类短剧甲", remarks: "全60集"),
            item("塞入的长剧", typeName: "电视剧", remarks: "全40集"),
            item("塞入的电影", typeName: "电影"),
        ]
        provider.homes["无分类源"] = (
            [MediaCategory(id: "1", name: "电视剧")], [])
        provider.searchItems["无分类源"] = [
            item("搜到的连载", remarks: "更新至30集"),
            item("搜到的电影", typeName: "电影"),
            item("搜到的无名片"),
        ]
        let result = await ShortDramaAggregator.aggregate(
            sources: [
                SourceConfig(name: "普通源", kind: .httpCms,
                             api: "x", order: 0),
                SourceConfig(name: "无分类源", kind: .httpCms,
                             api: "x", order: 1),
            ],
            provider: provider)
        let titles = Set(result.items.map(\.title))
        XCTAssertEqual(titles, ["分类短剧甲", "搜到的连载"])
    }
}
