import XCTest
@testable import MarcoMovie

/// 短剧数据层单测：全部合成数据，不触真实源/凭证/网络。
final class ShortDramaDataLayerTests: XCTestCase {

    private func item(_ id: String, _ title: String,
                      remarks: String? = nil, typeName: String? = nil,
                      year: String? = nil, poster: String? = nil) -> MediaItem {
        MediaItem(id: id, title: title, posterURL: poster, remarks: remarks,
                  year: year, typeName: typeName)
    }

    // MARK: 分类器

    func testCategoryStrongSignalConfirms() {
        let c = ShortDramaClassifier.classify(
            item: item("1", "逆袭人生"), categoryName: "AI短剧")
        XCTAssertEqual(c.tier, .confirmed)
        XCTAssertTrue(c.signals.contains(.category("AI短剧")))
    }

    func testHomeLongDramaNotCandidateByEpisodesAlone() {
        // home 推荐流长剧：80 集 + 已完结也不到 candidate，防误判。
        let c = ShortDramaClassifier.classify(
            item: item("1", "长河落日", remarks: "全80集"))
        XCTAssertEqual(c.tier, .rejected)
        XCTAssertEqual(c.episodeCount, 80)
        XCTAssertTrue(c.isFinished)
    }

    func testNegativeCategorySuppresses() {
        let c = ShortDramaClassifier.classify(
            item: item("1", "某电视剧", remarks: "更新至60集", typeName: "短剧"),
            categoryName: "电视剧")
        // typeName 强信号 45 + 集数 20 - 负向分类 40 = 25，rejected。
        XCTAssertEqual(c.tier, .rejected)
    }

    func testTypeNamePlusEpisodesConfirms() {
        let c = ShortDramaClassifier.classify(
            item: item("1", "闪婚总裁", remarks: "更新至45集", typeName: "都市 / 短剧"))
        XCTAssertEqual(c.tier, .confirmed)
        XCTAssertEqual(c.episodeCount, 45)
        XCTAssertFalse(c.isFinished)
    }

    func testSearchFallbackAloneIsCandidate() {
        let c = ShortDramaClassifier.classify(
            item: item("1", "无名小剧"), searchKeyword: "短剧")
        XCTAssertEqual(c.tier, .candidate)
    }

    func testEpisodeCountParsing() {
        XCTAssertEqual(ShortDramaClassifier.episodeCount(fromRemarks: "全80集"), 80)
        XCTAssertEqual(ShortDramaClassifier.episodeCount(fromRemarks: "更新至12集"), 12)
        XCTAssertEqual(ShortDramaClassifier.episodeCount(fromRemarks: "HD"), nil)
        XCTAssertEqual(ShortDramaClassifier.episodeCount(fromRemarks: nil), nil)
        XCTAssertTrue(ShortDramaClassifier.isFinished(remarks: "已完结"))
        XCTAssertFalse(ShortDramaClassifier.isFinished(remarks: "更新至12集"))
    }

    func testShortCategoryDetection() {
        XCTAssertTrue(ShortDramaClassifier.isShortCategory("微短剧"))
        XCTAssertTrue(ShortDramaClassifier.isShortCategory("竖屏专区"))
        XCTAssertFalse(ShortDramaClassifier.isShortCategory("电视剧"))
        XCTAssertFalse(ShortDramaClassifier.isShortCategory("电影"))
    }

    // MARK: 跨源合并去重与排序

    private func batch(source: UUID, name: String, order: Int,
                       outcome: ShortDramaSourceOutcome) -> ShortDramaSourceBatch {
        ShortDramaSourceBatch(sourceId: source, sourceName: name,
                              sourceKind: .httpCms, sourceOrder: order,
                              outcome: outcome, metrics: ShortDramaSourceMetrics())
    }

    private func candidate(_ media: MediaItem, category: String) -> ShortDramaCandidate {
        ShortDramaCandidate(
            item: media, categoryName: category,
            classification: ShortDramaClassifier.classify(item: media,
                                                         categoryName: category))
    }

    func testMergeDedupsAcrossSourcesKeepsEntries() {
        let a = UUID(), b = UUID()
        let batches = [
            batch(source: a, name: "源A", order: 0, outcome: .hits([
                candidate(item("1", "神瞳觉醒 第一季", remarks: "全60集",
                               year: "2026"), category: "短剧"),
            ])),
            batch(source: b, name: "源B", order: 1, outcome: .hits([
                candidate(item("9", "神瞳觉醒·第一季", remarks: "更新至55集",
                               year: "2026"), category: "微短剧"),
                candidate(item("10", "神瞳觉醒 第二季", remarks: "全50集",
                               year: "2026"), category: "微短剧"),
            ])),
        ]
        let (items, summary) = ShortDramaMerger.merge(batches: batches)
        XCTAssertEqual(items.count, 2) // 第一季合并、第二季独立
        let season1 = items.first { $0.title.contains("第一季") }
        XCTAssertEqual(season1?.entries.count, 2)
        XCTAssertEqual(season1?.episodeCount, 60) // 取较大集数
        XCTAssertEqual(summary.hitSources, 2)
        XCTAssertEqual(summary.confirmedCount, 2)
        XCTAssertNil(summary.partialFailureNotice)
    }

    func testMergePartialFailureNoticeAndEmptySeparation() {
        let a = UUID(), b = UUID(), c = UUID()
        let batches = [
            batch(source: a, name: "A", order: 0, outcome: .hits([
                candidate(item("1", "剧甲"), category: "短剧"),
            ])),
            batch(source: b, name: "B", order: 1, outcome: .failed("超时")),
            batch(source: c, name: "C", order: 2, outcome: .empty),
        ]
        let (_, summary) = ShortDramaMerger.merge(batches: batches)
        XCTAssertEqual(summary.failedSources, 1)
        XCTAssertEqual(summary.emptySources, 1)
        XCTAssertEqual(summary.partialFailureNotice, "1 个源无响应，其余结果如下")
    }

    func testMergeHealthOrdersEntries() {
        let a = UUID(), b = UUID()
        var healthB = SourceHealth()
        healthB.record(success: true, latencySeconds: 0.5)
        healthB.record(success: true, latencySeconds: 0.5)
        var healthA = SourceHealth()
        healthA.record(success: false)
        let batches = [
            batch(source: a, name: "A", order: 0, outcome: .hits([
                candidate(item("1", "同名剧"), category: "短剧"),
            ])),
            batch(source: b, name: "B", order: 1, outcome: .hits([
                candidate(item("2", "同名剧"), category: "短剧"),
            ])),
        ]
        let (items, _) = ShortDramaMerger.merge(
            batches: batches, health: [a: healthA, b: healthB])
        XCTAssertEqual(items.first?.primaryEntry?.sourceId, b)
    }

    func testDiversifiedInterleavesSources() {
        let a = UUID(), b = UUID()
        let batches = [
            batch(source: a, name: "A", order: 0, outcome: .hits([
                candidate(item("1", "剧一"), category: "短剧"),
                candidate(item("2", "剧二"), category: "短剧"),
                candidate(item("3", "剧三"), category: "短剧"),
            ])),
            batch(source: b, name: "B", order: 1, outcome: .hits([
                candidate(item("4", "剧四"), category: "短剧"),
            ])),
        ]
        let (items, _) = ShortDramaMerger.merge(batches: batches)
        let diversified = ShortDramaMerger.diversified(items)
        XCTAssertEqual(diversified.count, 4)
        // 首两条不应同源霸屏（A 三条 + B 一条轮转）。
        XCTAssertNotEqual(diversified[0].primaryEntry?.sourceId,
                          diversified[1].primaryEntry?.sourceId)
    }

    // MARK: 集引用

    func testEpisodeRefsPickFullestLineAndParseNumbers() {
        let detail = MediaDetail(
            item: item("7", "测试剧"),
            lines: [
                PlayLine(id: "l1", name: "线路一", episodes: [
                    PlayEpisode(id: "a", title: "第1集", urlHint: "x"),
                ]),
                PlayLine(id: "l2", name: "线路二", episodes: [
                    PlayEpisode(id: "b1", title: "第1集", urlHint: "x"),
                    PlayEpisode(id: "b2", title: "第十二集", urlHint: "x"),
                    PlayEpisode(id: "b3", title: "EP13", urlHint: "x"),
                ]),
            ])
        let sourceId = UUID()
        let refs = ShortDramaEpisodeRef.refs(sourceId: sourceId, detail: detail)
        XCTAssertEqual(refs.count, 3)
        XCTAssertEqual(refs.map(\.episodeNumber), [1, 12, 13])
        XCTAssertEqual(refs.first?.lineId, "l2")
        XCTAssertFalse(refs[0].key.contains("x")) // key 不含 urlHint
    }

    func testEpisodeNumberParsing() {
        XCTAssertEqual(ShortDramaEpisodeRef.episodeNumber(fromTitle: "第108集"), 108)
        XCTAssertEqual(ShortDramaEpisodeRef.episodeNumber(fromTitle: "第一百零八集"), 108)
        XCTAssertEqual(ShortDramaEpisodeRef.episodeNumber(fromTitle: "12"), 12)
        XCTAssertNil(ShortDramaEpisodeRef.episodeNumber(fromTitle: "预告片花絮版"))
    }

    // MARK: 状态机 / 失败跳过 / 预取 / 缓存

    func testFeedStateMachineEmptyReasons() {
        XCTAssertEqual(
            ShortDramaFeedStateMachine.reduce(.idle, .start(sourceCount: 0)),
            .empty(.noSources))
        XCTAssertEqual(
            ShortDramaFeedStateMachine.reduce(
                .loading(previousCount: 0),
                .finished(itemCount: 0, failedSources: 3, totalSources: 3,
                          hasMore: false)),
            .empty(.allFailed))
        XCTAssertEqual(
            ShortDramaFeedStateMachine.reduce(
                .loading(previousCount: 0),
                .finished(itemCount: 0, failedSources: 0, totalSources: 3,
                          hasMore: false)),
            .empty(.noSupply))
        // 刷新失败保留已有内容不闪空。
        XCTAssertEqual(
            ShortDramaFeedStateMachine.reduce(
                .loading(previousCount: 5), .failed(message: "网络错误")),
            .ready(count: 5, hasMore: false, failedSourceCount: 0))
    }

    func testFailureTrackerSkipsAndStops() {
        let a = UUID()
        let batches = [batch(source: a, name: "A", order: 0, outcome: .hits([
            candidate(item("1", "剧一"), category: "短剧"),
            candidate(item("2", "剧二"), category: "短剧"),
            candidate(item("3", "剧三"), category: "短剧"),
        ]))]
        let (items, _) = ShortDramaMerger.merge(batches: batches)
        var tracker = ShortDramaFailureTracker()
        tracker.recordItemFailure(items[1])
        XCTAssertEqual(tracker.nextPlayableIndex(in: items, after: 0), 2)
        XCTAssertNil(tracker.nextPlayableIndex(in: items, after: 2))
        tracker.recordItemFailure(items[2])
        tracker.recordItemFailure(items[0])
        XCTAssertTrue(tracker.shouldStopAutoAdvance)
        tracker.recordSuccess()
        XCTAssertFalse(tracker.shouldStopAutoAdvance)
    }

    func testPrefetchPlannerNetworkDepths() {
        let a = UUID()
        let hits = (1...10).map {
            candidate(item("\($0)", "剧\($0)号"), category: "短剧")
        }
        let (items, _) = ShortDramaMerger.merge(batches: [
            batch(source: a, name: "A", order: 0, outcome: .hits(hits)),
        ])
        let wifi = ShortDramaPrefetchPlanner.plan(
            items: items, currentIndex: 0, network: .wifi)
        XCTAssertEqual(wifi.detailIndices.count, 2)
        XCTAssertEqual(wifi.playResolveIndices.count, 1)
        XCTAssertEqual(wifi.posterIndices.count, 6)
        let low = ShortDramaPrefetchPlanner.plan(
            items: items, currentIndex: 0, network: .lowData)
        XCTAssertEqual(low.detailIndices.count, 0)
        XCTAssertEqual(low.playResolveIndices.count, 0)
        // 已预取/已失败跳过详情与播放解析，海报仍可预拉。
        let skipped = ShortDramaPrefetchPlanner.plan(
            items: items, currentIndex: 0,
            prefetchedItemKeys: [items[1].dedupKey],
            failedItemKeys: [items[2].dedupKey],
            network: .wifi)
        XCTAssertFalse(skipped.detailIndices.contains(1))
        XCTAssertFalse(skipped.detailIndices.contains(2))
        XCTAssertTrue(skipped.posterIndices.contains(1))
    }

    func testCachePolicyDecisions() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let snapshot = ShortDramaFeedSnapshot(
            items: [ShortDramaItem(
                dedupKey: "k", title: "剧", posterURL: nil, remarks: nil,
                year: nil, episodeCount: nil, isFinished: false, score: 60,
                signals: [], entries: [], firstSeenIndex: 0)],
            summary: ShortDramaFeedSummary(),
            storedAt: now.addingTimeInterval(-600),
            sourceSetFingerprint: "fp")
        let policy = ShortDramaCachePolicy()
        XCTAssertEqual(policy.decision(snapshot: snapshot, now: now,
                                       sourceSetFingerprint: "fp"), .fresh)
        XCTAssertEqual(policy.decision(
            snapshot: snapshot, now: now.addingTimeInterval(3600),
            sourceSetFingerprint: "fp"), .stale)
        XCTAssertEqual(policy.decision(snapshot: snapshot, now: now,
                                       sourceSetFingerprint: "other"), .miss)
        XCTAssertEqual(policy.decision(snapshot: nil, now: now,
                                       sourceSetFingerprint: "fp"), .miss)
        // 封面几乎全缺的大快照是坏快照：fresh 期内也强制重召回。
        var broken = snapshot
        broken.items = (0..<30).map {
            ShortDramaItem(dedupKey: "k\($0)", title: "剧\($0)",
                           posterURL: nil, remarks: nil, year: nil,
                           episodeCount: nil, isFinished: false, score: 60,
                           signals: [], entries: [], firstSeenIndex: $0)
        }
        XCTAssertEqual(policy.decision(snapshot: broken, now: now,
                                       sourceSetFingerprint: "fp"), .miss)
        broken.items[0].posterURL = "https://pic.example.com/a.jpg"
        broken.items[1].posterURL = "https://pic.example.com/b.jpg"
        broken.items[2].posterURL = "https://pic.example.com/c.jpg"
        XCTAssertEqual(policy.decision(snapshot: broken, now: now,
                                       sourceSetFingerprint: "fp"), .fresh)
    }

    // MARK: 聚合器（合成提供方）

    private final class FakeProvider: ShortDramaSourceProviding {
        var homes: [String: (categories: [MediaCategory], items: [MediaItem])] = [:]
        var categoryItems: [String: [MediaItem]] = [:] // "源名|分类id"
        var searchItems: [String: [MediaItem]] = [:]
        var failingSources: Set<String> = []
        var topicsBySource: [String: [HGTopic]] = [:]
        var topicItemsBySlug: [String: [MediaItem]] = [:]
        var details: [String: MediaDetail] = [:]
        var playShouldFail = false
        /// 合成慢源：home 前延迟秒数（够量即出/后补单测用）。
        var homeDelaySeconds: [String: Double] = [:]
        var categoryCallCount = 0
        var topicCallCount = 0

        func home(config: SourceConfig) async throws
            -> (categories: [MediaCategory], items: [MediaItem]) {
            if let delay = homeDelaySeconds[config.name], delay > 0 {
                try await Task.sleep(
                    nanoseconds: UInt64(delay * 1_000_000_000))
            }
            if failingSources.contains(config.name) {
                throw EngineError.network("合成失败")
            }
            return homes[config.name] ?? ([], [])
        }

        func category(config: SourceConfig, categoryId: String, page: Int) async throws
            -> [MediaItem] {
            categoryCallCount += 1
            return page == 1 ? (categoryItems["\(config.name)|\(categoryId)"] ?? []) : []
        }

        func search(config: SourceConfig, keyword: String, page: Int) async throws
            -> [MediaItem] {
            searchItems[config.name] ?? []
        }

        func topics(config: SourceConfig) async throws -> [HGTopic] {
            topicCallCount += 1
            return topicsBySource[config.name] ?? []
        }

        func topicItems(config: SourceConfig, slug: String, page: Int) async throws
            -> [MediaItem] {
            topicItemsBySlug[slug] ?? []
        }

        func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
            guard let detail = details[itemId] else {
                throw EngineError.emptyResult("无详情")
            }
            return detail
        }

        func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
            if playShouldFail { throw EngineError.network("合成播放失败") }
            return PlayResult(url: "https://example.invalid/v.m3u8", format: "m3u8")
        }
    }

    func testAggregatorCategoryTopicAndSearchFallback() async {
        let provider = FakeProvider()
        provider.homes["配置源"] = (
            [MediaCategory(id: "1", name: "电影"),
             MediaCategory(id: "2", name: "短剧")],
            [item("h1", "首页长剧", remarks: "全40集")])
        provider.categoryItems["配置源|2"] = [
            item("s1", "分类短剧甲", remarks: "全60集"),
        ]
        provider.homes["插件源"] = ([MediaCategory(id: "ai", name: "AI短剧")], [])
        provider.categoryItems["插件源|ai"] = [item("p1", "插件短剧乙")]
        provider.topicsBySource["插件源"] = [
            HGTopic(slug: "hot", title: "热门短剧", cover: nil, intro: "",
                    videoCount: 1),
            HGTopic(slug: "other", title: "幕后花絮", cover: nil, intro: "",
                    videoCount: 1),
        ]
        provider.topicItemsBySlug["hot"] = [item("p2", "专题短剧丙")]
        provider.homes["无分类源"] = ([MediaCategory(id: "1", name: "电视剧")], [])
        provider.searchItems["无分类源"] = [
            item("q1", "搜到的剧", remarks: "更新至30集"),
        ]
        provider.failingSources = ["坏源"]

        let sources = [
            SourceConfig(name: "配置源", kind: .httpCms, api: "x", order: 0),
            SourceConfig(name: "插件源", kind: .hgPlugin, api: "x", order: 1),
            SourceConfig(name: "无分类源", kind: .httpCms, api: "x", order: 2),
            SourceConfig(name: "坏源", kind: .httpCms, api: "x", order: 3),
            SourceConfig(name: "禁用源", kind: .httpCms, api: "x",
                         enabled: false, order: 4),
        ]
        let result = await ShortDramaAggregator.aggregate(
            sources: sources, provider: provider)
        let titles = Set(result.items.map(\.title))
        XCTAssertTrue(titles.contains("分类短剧甲"))
        XCTAssertTrue(titles.contains("插件短剧乙"))
        XCTAssertTrue(titles.contains("专题短剧丙"))
        XCTAssertTrue(titles.contains("搜到的剧"))
        XCTAssertFalse(titles.contains("首页长剧")) // 集数单独不误判
        XCTAssertEqual(result.summary.totalSources, 4) // 禁用源不参与
        XCTAssertEqual(result.summary.failedSources, 1)
        XCTAssertNotNil(result.summary.partialFailureNotice)
        // 搜索兜底条目为 candidate 档，排在 confirmed 之后。
        XCTAssertEqual(result.items.last?.title, "搜到的剧")
        XCTAssertEqual(result.items.last?.tier, .candidate)
    }

    func testProbeReportRedactedAndPlaySampling() async {
        let provider = FakeProvider()
        provider.homes["配置源"] = ([MediaCategory(id: "2", name: "短剧")], [])
        provider.categoryItems["配置源|2"] = [
            item("s1", "抽样剧甲", remarks: "全60集", poster: "https://example.invalid/p.jpg"),
            item("s2", "抽样剧乙", remarks: "全40集"),
        ]
        provider.details["s1"] = MediaDetail(
            item: item("s1", "抽样剧甲"),
            lines: [PlayLine(id: "l", name: "线", episodes: [
                PlayEpisode(id: "e1", title: "第1集", urlHint: "hint"),
            ])])
        // s2 无详情：抽样失败计入分母，不中断。
        var config = ShortDramaProbeConfig()
        config.playSamplesPerSource = 2
        let report = await ShortDramaSupplyProbe.run(
            sources: [SourceConfig(name: "配置源", kind: .httpCms, api: "x")],
            provider: provider, config: config)
        XCTAssertEqual(report.summary.itemCount, 2)
        XCTAssertEqual(report.episodeCountMedian, 50)
        XCTAssertEqual(report.playSampledTotal, 1)
        XCTAssertEqual(report.playSucceededTotal, 1)
        XCTAssertEqual(report.playSuccessRate, 1.0)
        XCTAssertNil(report.aspect) // 竖屏未测，不声称
        let lines = report.redactedLines().joined(separator: "\n")
        XCTAssertFalse(lines.contains("抽样剧")) // 摘要不含标题
        XCTAssertFalse(lines.contains("example.invalid")) // 不含地址
        XCTAssertTrue(lines.contains("竖屏比未测"))
    }

    // MARK: 加载速度（线C：够量即出 / 超时后补 / 快照 / 预取）

    func testSpeedPolicyEmitDecisions() {
        let policy = ShortDramaSpeedPolicy()
        // 插件条目够量立即出，哪怕普通源未回、未过软截止。
        XCTAssertTrue(policy.shouldEmitEarly(
            itemCount: 12, pluginItemCount: 12, hasPluginSourceInBatch: true,
            completedSources: 1, totalSources: 8, elapsedSeconds: 1))
        // 总量够但插件一条未回且未过软截止：不出（防普通源抢首屏）。
        XCTAssertFalse(policy.shouldEmitEarly(
            itemCount: 40, pluginItemCount: 0, hasPluginSourceInBatch: true,
            completedSources: 3, totalSources: 8, elapsedSeconds: 2))
        // 过软截止后有条目即出，慢源后补。
        XCTAssertTrue(policy.shouldEmitEarly(
            itemCount: 40, pluginItemCount: 0, hasPluginSourceInBatch: true,
            completedSources: 3, totalSources: 8, elapsedSeconds: 6))
        XCTAssertTrue(policy.shouldEmitEarly(
            itemCount: 3, pluginItemCount: 0, hasPluginSourceInBatch: false,
            completedSources: 1, totalSources: 8, elapsedSeconds: 7))
        // 无条目永不提前出（防空 Feed 误判无供给）。
        XCTAssertFalse(policy.shouldEmitEarly(
            itemCount: 0, pluginItemCount: 0, hasPluginSourceInBatch: false,
            completedSources: 3, totalSources: 8, elapsedSeconds: 30))
        // 无插件源的批次总量够量即出。
        XCTAssertTrue(policy.shouldEmitEarly(
            itemCount: 30, pluginItemCount: 0, hasPluginSourceInBatch: false,
            completedSources: 2, totalSources: 8, elapsedSeconds: 1))
    }

    private func confirmedHomeItems(_ prefix: String, _ count: Int) -> [MediaItem] {
        (1...count).map {
            item("\(prefix)-\($0)", "\(prefix)剧\($0)号",
                 remarks: "全60集", typeName: "短剧")
        }
    }

    func testAggregateEarlyPluginEnoughDefersSlowSource() async {
        let provider = FakeProvider()
        provider.homes["插件源"] = ([], confirmedHomeItems("插件", 15))
        provider.homes["慢源"] = ([], confirmedHomeItems("慢", 5))
        provider.homeDelaySeconds["慢源"] = 2
        var policy = ShortDramaSpeedPolicy()
        policy.firstBatchSoftDeadlineSeconds = 5
        let started = Date()
        let early = await ShortDramaAggregator.aggregateEarly(
            sources: [
                SourceConfig(name: "插件源", kind: .hgPlugin, api: "x", order: 0),
                SourceConfig(name: "慢源", kind: .httpCms, api: "x", order: 1),
            ],
            provider: provider, policy: policy)
        // 插件够量即出：不等慢源 2 秒。
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        XCTAssertTrue(early.emittedEarly)
        XCTAssertEqual(early.deferredSources.map(\.name), ["慢源"])
        XCTAssertGreaterThanOrEqual(early.result.items.count, 12)

        // 超时/慢源后补：deferred 以完整召回重试，条目补回不丢。
        provider.homeDelaySeconds["慢源"] = 0
        let backfill = await ShortDramaAggregator.aggregate(
            sources: early.deferredSources, provider: provider)
        XCTAssertEqual(backfill.items.count, 5)
    }

    func testAggregateEarlySoftDeadlineEmitsPartial() async {
        let provider = FakeProvider()
        provider.homes["快源"] = ([], confirmedHomeItems("快", 3))
        provider.homes["慢源"] = ([], confirmedHomeItems("慢", 5))
        provider.homeDelaySeconds["慢源"] = 2
        var policy = ShortDramaSpeedPolicy()
        policy.firstBatchSoftDeadlineSeconds = 0.2
        let started = Date()
        let early = await ShortDramaAggregator.aggregateEarly(
            sources: [
                SourceConfig(name: "快源", kind: .httpCms, api: "x", order: 0),
                SourceConfig(name: "慢源", kind: .httpCms, api: "x", order: 1),
            ],
            provider: provider, policy: policy)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        XCTAssertTrue(early.emittedEarly)
        XCTAssertEqual(early.result.items.count, 3)
        XCTAssertEqual(early.deferredSources.map(\.name), ["慢源"])
    }

    func testPerSourceEnoughSkipsCategoryAndTopics() async {
        let provider = FakeProvider()
        // home 已召回 30 条 confirmed：分类/专题整段跳过。
        provider.homes["插件源"] = (
            [MediaCategory(id: "ai", name: "AI短剧")],
            confirmedHomeItems("插件", 30))
        provider.categoryItems["插件源|ai"] = confirmedHomeItems("分类", 5)
        provider.topicsBySource["插件源"] = [
            HGTopic(slug: "hot", title: "热门短剧", cover: nil, intro: "",
                    videoCount: 1),
        ]
        let result = await ShortDramaAggregator.aggregate(
            sources: [SourceConfig(name: "插件源", kind: .hgPlugin,
                                   api: "x", order: 0)],
            provider: provider)
        XCTAssertEqual(result.items.count, 30)
        XCTAssertEqual(provider.categoryCallCount, 0)
        XCTAssertEqual(provider.topicCallCount, 0)
    }

    func testSnapshotRoundTripKeepsNextOffset() throws {
        let snapshot = ShortDramaFeedSnapshot(
            items: [], summary: ShortDramaFeedSummary(),
            storedAt: Date(timeIntervalSince1970: 1_000_000),
            sourceSetFingerprint: "fp", nextOffset: 8)
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(
            ShortDramaFeedSnapshot.self, from: data)
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.nextOffset, 8)
    }

    func testPrewarmDepthsByNetwork() {
        let wifi = ShortDramaPrewarmCoordinator.depths(network: .wifi)
        XCTAssertEqual(wifi.detail, 2)
        XCTAssertEqual(wifi.play, 1)
        XCTAssertEqual(wifi.poster, 6)
        let cellular = ShortDramaPrewarmCoordinator.depths(network: .cellular)
        XCTAssertEqual(cellular.detail, 1)
        XCTAssertEqual(cellular.play, 1)
        XCTAssertEqual(cellular.poster, 3)
        let low = ShortDramaPrewarmCoordinator.depths(network: .lowData)
        XCTAssertEqual(low.detail, 0)
        XCTAssertEqual(low.play, 0)
        XCTAssertEqual(low.poster, 1)
    }

    func testAspectSummaryAndSnapshotDelta() {
        let aspect = ShortDramaAspectSummary.summarize([
            ShortDramaAspectSample(width: 720, height: 1280),
            ShortDramaAspectSample(width: 1080, height: 1920),
            ShortDramaAspectSample(width: 1920, height: 1080),
            ShortDramaAspectSample(width: 0, height: 0),
        ])
        XCTAssertEqual(aspect?.sampleCount, 3)
        XCTAssertEqual(aspect?.portraitCount, 2)

        func snapshot(keys: [String], at time: TimeInterval) -> ShortDramaFeedSnapshot {
            ShortDramaFeedSnapshot(
                items: keys.map {
                    ShortDramaItem(dedupKey: $0, title: $0, posterURL: nil,
                                   remarks: nil, year: nil, episodeCount: nil,
                                   isFinished: false, score: 60, signals: [],
                                   entries: [], firstSeenIndex: 0)
                },
                summary: ShortDramaFeedSummary(),
                storedAt: Date(timeIntervalSince1970: time),
                sourceSetFingerprint: "fp")
        }
        let delta = ShortDramaSupplyProbe.compareSnapshots(
            earlier: snapshot(keys: ["a", "b"], at: 0),
            later: snapshot(keys: ["b", "c", "d"], at: 24 * 3600))
        XCTAssertEqual(delta.newItems, 2)
        XCTAssertEqual(delta.removedItems, 1)
        XCTAssertEqual(delta.newItemsPerDay, 2)
    }
}
