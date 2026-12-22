import XCTest
@testable import MarcoMovie

/// 改造清单 P0 第 2、3 项纯逻辑层测试：跨源收藏治理 + 聚合搜索治理。
final class CrossSourceGovernanceTests: XCTestCase {

    // MARK: 片名归一化

    func testNormalizeStripsDecorationKeepsSeason() {
        XCTAssertEqual(TitleNormalizer.normalize("神瞳觉醒 第一季"),
                       TitleNormalizer.normalize("神瞳觉醒·第一季"))
        XCTAssertNotEqual(TitleNormalizer.normalize("神瞳觉醒 第一季"),
                          TitleNormalizer.normalize("神瞳觉醒 第二季"))
        XCTAssertEqual(TitleNormalizer.normalize("ＡＢＣ 123"), "abc123")
    }

    func testYearKey() {
        XCTAssertEqual(TitleNormalizer.yearKey("2026"), "2026")
        XCTAssertEqual(TitleNormalizer.yearKey("2026年"), "2026")
        XCTAssertEqual(TitleNormalizer.yearKey(nil), "")
        XCTAssertEqual(TitleNormalizer.yearKey("未知"), "")
    }

    // MARK: 聚合搜索

    private func item(_ id: String, _ title: String, year: String? = nil) -> MediaItem {
        MediaItem(id: id, title: title, year: year)
    }

    func testAggregateDedupSameTitleYearAcrossSources() {
        let a = UUID(), b = UUID()
        let batches = [
            SourceSearchBatch(sourceId: a, sourceName: "源A",
                              outcome: .hits([item("1", "神瞳觉醒 第一季", year: "2026")]),
                              sourceOrder: 0),
            SourceSearchBatch(sourceId: b, sourceName: "源B",
                              outcome: .hits([item("9", "神瞳觉醒·第一季", year: "2026")]),
                              sourceOrder: 1),
        ]
        let (cards, summary) = AggregateSearchGovernor.merge(batches: batches)
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards[0].entries.count, 2)
        XCTAssertEqual(summary.hitSources, 2)
        XCTAssertNil(summary.userNotice)
    }

    func testAggregateYearlessMergesIntoUniqueYearOnly() {
        let a = UUID(), b = UUID(), c = UUID()
        let batches = [
            SourceSearchBatch(sourceId: a, sourceName: "A",
                              outcome: .hits([item("1", "剧", year: "2025")]), sourceOrder: 0),
            SourceSearchBatch(sourceId: b, sourceName: "B",
                              outcome: .hits([item("2", "剧")]), sourceOrder: 1),
        ]
        XCTAssertEqual(AggregateSearchGovernor.merge(batches: batches).cards.count, 1)

        let multiYear = batches + [
            SourceSearchBatch(sourceId: c, sourceName: "C",
                              outcome: .hits([item("3", "剧", year: "2026")]), sourceOrder: 2),
        ]
        // 同名两个年份时无年份条目自成一卡，不串年份。
        XCTAssertEqual(AggregateSearchGovernor.merge(batches: multiYear).cards.count, 3)
    }

    func testAggregateFailureAndEmptyCountedSeparately() {
        let batches = [
            SourceSearchBatch(sourceId: UUID(), sourceName: "A",
                              outcome: .hits([item("1", "剧")]), sourceOrder: 0),
            SourceSearchBatch(sourceId: UUID(), sourceName: "B",
                              outcome: .empty, sourceOrder: 1),
            SourceSearchBatch(sourceId: UUID(), sourceName: "C",
                              outcome: .failed("timeout"), sourceOrder: 2),
        ]
        let (_, summary) = AggregateSearchGovernor.merge(batches: batches)
        XCTAssertEqual(summary.hitSources, 1)
        XCTAssertEqual(summary.emptySources, 1)
        XCTAssertEqual(summary.failedSources, 1)
        XCTAssertEqual(summary.userNotice, "1 个源无响应，其余结果如下。")
        XCTAssertFalse(summary.isTrueEmpty)
    }

    func testAggregateAllFailedIsNotTrueEmpty() {
        let batches = [
            SourceSearchBatch(sourceId: UUID(), sourceName: "A",
                              outcome: .failed("x"), sourceOrder: 0),
        ]
        let (_, summary) = AggregateSearchGovernor.merge(batches: batches)
        XCTAssertFalse(summary.isTrueEmpty)
        XCTAssertNotNil(summary.userNotice)
    }

    func testAggregateStableCardOrderAndHealthEntryOrder() {
        let slow = UUID(), fast = UUID()
        var health: [UUID: SourceHealth] = [:]
        var hSlow = SourceHealth(); hSlow.record(success: true, latencySeconds: 7)
        hSlow.record(success: false); hSlow.record(success: false)
        var hFast = SourceHealth(); hFast.record(success: true, latencySeconds: 0.5)
        health[slow] = hSlow; health[fast] = hFast
        // 慢源先到：卡序按首次出现；入口按健康分重排，preferred 为快源。
        let batches = [
            SourceSearchBatch(sourceId: slow, sourceName: "慢",
                              outcome: .hits([item("1", "甲"), item("2", "乙")]), sourceOrder: 0),
            SourceSearchBatch(sourceId: fast, sourceName: "快",
                              outcome: .hits([item("3", "乙"), item("4", "丙")]), sourceOrder: 1),
        ]
        let (cards, _) = AggregateSearchGovernor.merge(batches: batches, health: health)
        XCTAssertEqual(cards.map(\.title), ["甲", "乙", "丙"])
        XCTAssertEqual(cards[1].preferredEntry?.sourceId, fast)
    }

    func testAggregateSameSourceDuplicateItemDropped() {
        let a = UUID()
        let batches = [
            SourceSearchBatch(sourceId: a, sourceName: "A",
                              outcome: .hits([item("1", "剧"), item("1", "剧")]), sourceOrder: 0),
            SourceSearchBatch(sourceId: a, sourceName: "A",
                              outcome: .hits([item("1", "剧")]), sourceOrder: 0),
        ]
        let (cards, _) = AggregateSearchGovernor.merge(batches: batches)
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards[0].entries.count, 1)
    }

    func testStabilizeKeepsDisplayedOrderAppendsNewDropsVanished() {
        let a = UUID(), b = UUID()
        func batch(_ source: UUID, _ titles: [String]) -> SourceSearchBatch {
            SourceSearchBatch(sourceId: source, sourceName: "S",
                              outcome: .hits(titles.enumerated().map {
                                  self.item("\(source.uuidString)-\($0.offset)", $0.element)
                              }),
                              sourceOrder: 0)
        }
        // 首批展示 [乙, 甲]（模拟用户已读顺序），次批 merge 序为 [甲, 乙, 丙]：
        // stabilize 后已展示相对序不变，新卡丙追加尾部。
        let first = AggregateSearchGovernor.merge(batches: [batch(a, ["乙", "甲"])]).cards
        let second = AggregateSearchGovernor.merge(
            batches: [batch(a, ["甲", "乙"]), batch(b, ["丙", "甲"])]).cards
        let stabilized = AggregateSearchGovernor.stabilize(
            cards: second, previousOrder: first.map(\.dedupKey))
        XCTAssertEqual(stabilized.map(\.title), ["乙", "甲", "丙"])
        // 甲的入口已追加入第二源（增量合并只追加口不移卡）。
        XCTAssertEqual(stabilized[1].entries.count, 2)
        // 卡消失（源被删）后剔除，其余顺序不变；空 previousOrder 原样返回。
        let dropped = AggregateSearchGovernor.stabilize(
            cards: Array(second.dropFirst()),
            previousOrder: stabilized.map(\.dedupKey))
        XCTAssertEqual(dropped.map(\.title), ["乙", "丙"])
        XCTAssertEqual(AggregateSearchGovernor.stabilize(cards: second, previousOrder: [])
            .map(\.dedupKey), second.map(\.dedupKey))
    }

    // MARK: 跨源收藏 / 历史

    private func favorite(source: UUID, name: String, title: String, at offset: TimeInterval) -> FavoriteRecord {
        FavoriteRecord(sourceId: source, sourceName: name,
                       item: MediaItem(id: title, title: title),
                       createdAt: Date(timeIntervalSince1970: 1_700_000_000 + offset))
    }

    func testMergedFavoritesSortedByAddedTimeAndFilter() {
        let a = UUID(), b = UUID()
        let favs = [favorite(source: a, name: "A", title: "旧", at: 0),
                    favorite(source: b, name: "B", title: "新", at: 100),
                    favorite(source: a, name: "A", title: "中", at: 50)]
        XCTAssertEqual(CrossSourceLibrary.mergedFavorites(favs).map(\.item.title),
                       ["新", "中", "旧"])
        XCTAssertEqual(CrossSourceLibrary.mergedFavorites(favs, filterSourceId: a).map(\.item.title),
                       ["中", "旧"])
    }

    func testFacetsOrphanMergedAtTail() {
        let a = UUID(), gone = UUID()
        let favs = [favorite(source: a, name: "A", title: "1", at: 0),
                    favorite(source: gone, name: "旧源", title: "2", at: 1),
                    favorite(source: gone, name: "旧源", title: "3", at: 2)]
        let facets = CrossSourceLibrary.favoriteFacets(favs, existingSourceIds: [a])
        XCTAssertEqual(facets.count, 2)
        XCTAssertEqual(facets[0].sourceId, a)
        XCTAssertNil(facets[1].sourceId)
        XCTAssertEqual(facets[1].count, 2)
    }

    func testOpenDecisionSwitchAndOrphan() {
        let a = UUID(), b = UUID(), gone = UUID()
        let favB = favorite(source: b, name: "B", title: "剧", at: 0)
        XCTAssertEqual(
            CrossSourceLibrary.openDecision(for: favB, existingSourceIds: [a, b], currentSourceId: a),
            .open(sourceId: b, needsSwitch: true))
        XCTAssertEqual(
            CrossSourceLibrary.openDecision(for: favB, existingSourceIds: [a, b], currentSourceId: b),
            .open(sourceId: b, needsSwitch: false))
        let favGone = favorite(source: gone, name: "旧源", title: "剧", at: 0)
        XCTAssertEqual(
            CrossSourceLibrary.openDecision(for: favGone, existingSourceIds: [a, b], currentSourceId: a),
            .orphanFallback(keyword: "剧", sourceName: "旧源"))
    }

    func testDuplicateFavoriteGroups() {
        let a = UUID(), b = UUID()
        let favs = [favorite(source: a, name: "A", title: "剧", at: 0),
                    favorite(source: b, name: "B", title: "剧", at: 1),
                    favorite(source: a, name: "A", title: "别的", at: 2)]
        let groups = CrossSourceLibrary.duplicateFavoriteGroups(favs)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.values.first?.count, 2)
    }
}
