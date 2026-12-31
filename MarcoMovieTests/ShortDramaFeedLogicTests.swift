import XCTest
@testable import MarcoMovie

/// 短剧 Feed 纯逻辑单测：切条索引 / 预取 / 失败跳过 / 进度 /
/// 画幅适配 / 双击收藏取舍。全部合成数据，不碰真实源与直链。
final class ShortDramaFeedLogicTests: XCTestCase {

    private func makeItem(id: String) -> ShortDramaFeedItem {
        ShortDramaFeedItem(
            id: id,
            source: SourceConfig(name: "合成源", kind: .httpCms,
                                 api: "example.invalid"),
            item: MediaItem(id: id, title: "合成剧 \(id)"))
    }

    // MARK: 切条索引

    func testSwipeUpAdvancesOneOnly() {
        // 大幅上滑也只切一条，不连跳丢集。
        XCTAssertEqual(
            ShortDramaFeedLogic.targetIndex(
                current: 2, count: 10, translationY: -900,
                predictedTranslationY: -1600, pageHeight: 800), 3)
    }

    // MARK: 整屏翻页 / 通栏两段 / 评分

    func testPageTurnCompletesOnlyWhenTargetExists() {
        typealias L = ShortDramaFeedLogic
        // 推荐模式：有邻条整屏滑完，到头回弹。
        XCTAssertTrue(L.shouldCompletePageTurn(
            direction: 1, isSeriesMode: false, currentIndex: 0,
            itemCount: 3, episodeIndex: 0, totalEpisodes: nil))
        XCTAssertFalse(L.shouldCompletePageTurn(
            direction: 1, isSeriesMode: false, currentIndex: 2,
            itemCount: 3, episodeIndex: 0, totalEpisodes: nil))
        XCTAssertFalse(L.shouldCompletePageTurn(
            direction: -1, isSeriesMode: false, currentIndex: 0,
            itemCount: 3, episodeIndex: 0, totalEpisodes: nil))
        // 剧集模式：切集同口径，首集/最新集回弹，总数未知放行。
        XCTAssertTrue(L.shouldCompletePageTurn(
            direction: 1, isSeriesMode: true, currentIndex: 0,
            itemCount: 3, episodeIndex: 0, totalEpisodes: 10))
        XCTAssertFalse(L.shouldCompletePageTurn(
            direction: 1, isSeriesMode: true, currentIndex: 0,
            itemCount: 3, episodeIndex: 9, totalEpisodes: 10))
        XCTAssertFalse(L.shouldCompletePageTurn(
            direction: -1, isSeriesMode: true, currentIndex: 0,
            itemCount: 3, episodeIndex: 0, totalEpisodes: 10))
        XCTAssertTrue(L.shouldCompletePageTurn(
            direction: 1, isSeriesMode: true, currentIndex: 0,
            itemCount: 3, episodeIndex: 9, totalEpisodes: nil))
        XCTAssertFalse(L.shouldCompletePageTurn(
            direction: 0, isSeriesMode: false, currentIndex: 0,
            itemCount: 3, episodeIndex: 0, totalEpisodes: nil))
        XCTAssertEqual(L.pageTurnEndOffset(direction: 1,
                                           pageHeight: 800), -800)
        XCTAssertEqual(L.pageTurnEndOffset(direction: -1,
                                           pageHeight: 800), 800)
    }

    func testWatchFullBarTwoStepAction() {
        XCTAssertEqual(ShortDramaFeedLogic.watchFullBarAction(
            isSeriesMode: false), .enterSeriesMode)
        XCTAssertEqual(ShortDramaFeedLogic.watchFullBarAction(
            isSeriesMode: true), .openEpisodePanel)
    }

    func testRatingTextOnlyForRealRating() {
        XCTAssertEqual(ShortDramaFeedLogic.ratingText(rating: 8.54),
                       "8.5")
        XCTAssertEqual(ShortDramaFeedLogic.ratingText(rating: 10),
                       "10.0")
        XCTAssertNil(ShortDramaFeedLogic.ratingText(rating: nil))
        XCTAssertNil(ShortDramaFeedLogic.ratingText(rating: 0))
        XCTAssertNil(ShortDramaFeedLogic.ratingText(rating: -1))
        XCTAssertNil(ShortDramaFeedLogic.ratingText(rating: 11))
        XCTAssertNil(ShortDramaFeedLogic.ratingText(rating: .nan))
        XCTAssertEqual(MediaItem.parseRating(" 7.2 "), 7.2)
        XCTAssertNil(MediaItem.parseRating("暂无"))
        XCTAssertNil(MediaItem.parseRating(nil))
    }

    func testSwipeDownGoesPrevious() {
        XCTAssertEqual(
            ShortDramaFeedLogic.targetIndex(
                current: 2, count: 10, translationY: 300,
                predictedTranslationY: 320, pageHeight: 800), 1)
    }

    func testSmallDragSnapsBack() {
        XCTAssertEqual(
            ShortDramaFeedLogic.targetIndex(
                current: 2, count: 10, translationY: -60,
                predictedTranslationY: -80, pageHeight: 800), 2)
    }

    func testFlingVelocityCounts() {
        // 位移小但预测位移大（甩动）也要切。
        XCTAssertEqual(
            ShortDramaFeedLogic.targetIndex(
                current: 0, count: 5, translationY: -40,
                predictedTranslationY: -400, pageHeight: 800), 1)
    }

    func testSwipeClampsAtEnds() {
        XCTAssertEqual(
            ShortDramaFeedLogic.targetIndex(
                current: 0, count: 5, translationY: 500,
                predictedTranslationY: 500, pageHeight: 800), 0)
        XCTAssertEqual(
            ShortDramaFeedLogic.targetIndex(
                current: 4, count: 5, translationY: -500,
                predictedTranslationY: -500, pageHeight: 800), 4)
        XCTAssertEqual(
            ShortDramaFeedLogic.targetIndex(
                current: 0, count: 0, translationY: -500,
                predictedTranslationY: -500, pageHeight: 800), 0)
    }

    // MARK: 预取

    func testPrefetchOnlyNextPlayable() {
        XCTAssertEqual(
            ShortDramaFeedLogic.prefetchIndices(
                current: 1, count: 6, failed: [], cached: []), [2])
    }

    func testPrefetchSkipsFailedAndCached() {
        // 下一条已失败：预取再下一条。
        XCTAssertEqual(
            ShortDramaFeedLogic.prefetchIndices(
                current: 1, count: 6, failed: [2], cached: []), [3])
        // 下一条已缓存：不重复预解析。
        XCTAssertEqual(
            ShortDramaFeedLogic.prefetchIndices(
                current: 1, count: 6, failed: [], cached: [2]), [])
        // 已是最后一条：无预取。
        XCTAssertEqual(
            ShortDramaFeedLogic.prefetchIndices(
                current: 5, count: 6, failed: [], cached: []), [])
    }

    func testShouldLoadMoreNearEnd() {
        XCTAssertTrue(ShortDramaFeedLogic.shouldLoadMore(
            current: 8, count: 10, hasCursor: true))
        XCTAssertFalse(ShortDramaFeedLogic.shouldLoadMore(
            current: 3, count: 10, hasCursor: true))
        XCTAssertFalse(ShortDramaFeedLogic.shouldLoadMore(
            current: 9, count: 10, hasCursor: false))
    }

    func testMergedDedupesByIDKeepingOrder() {
        let existing = [makeItem(id: "a"), makeItem(id: "b")]
        let page = [makeItem(id: "b"), makeItem(id: "c"), makeItem(id: "c")]
        let merged = ShortDramaFeedLogic.merged(existing: existing, page: page)
        XCTAssertEqual(merged.items.map { $0.id }, ["a", "b", "c"])
        XCTAssertEqual(merged.added, 1)
    }

    // MARK: 失败跳过

    func testFailureAutoSkipsToNextPlayable() {
        XCTAssertEqual(
            ShortDramaFeedLogic.failureAction(
                current: 1, count: 6, failed: [1, 2],
                consecutiveAutoSkips: 0, manual: false),
            .autoSkip(to: 3))
    }

    func testFailureStaysWhenManualOrChainExhaustedOrNoNext() {
        // 用户手动滑回失败条：停在错误卡给重试。
        XCTAssertEqual(
            ShortDramaFeedLogic.failureAction(
                current: 1, count: 6, failed: [1],
                consecutiveAutoSkips: 0, manual: true),
            .stayWithError)
        // 连续自动跳过达上限：停下展示原因，不无限连跳。
        XCTAssertEqual(
            ShortDramaFeedLogic.failureAction(
                current: 3, count: 12, failed: [1, 2, 3],
                consecutiveAutoSkips: 8, manual: false),
            .stayWithError)
        // 后面全失败/已是最后一条。
        XCTAssertEqual(
            ShortDramaFeedLogic.failureAction(
                current: 5, count: 6, failed: [5],
                consecutiveAutoSkips: 0, manual: false),
            .stayWithError)
    }

    // MARK: 批次1三项（UX-01 / A02 / A03）

    func testResumePlacementKeepsEpisodeAndSecondsTogether() {
        typealias L = ShortDramaFeedLogic
        // 历史第30集90秒：集号与秒数同集续播。
        XCTAssertEqual(
            L.resumePlacement(episodeTitle: "第30集",
                              positionSeconds: 90,
                              totalEpisodes: 80),
            .init(episodeIndex: 29, resumeSeconds: 90))
        // 集名解析不到：回首集且秒数归零，不错位 seek。
        XCTAssertEqual(
            L.resumePlacement(episodeTitle: "正片",
                              positionSeconds: 90,
                              totalEpisodes: 80),
            .init(episodeIndex: 0, resumeSeconds: 0))
        XCTAssertEqual(
            L.resumePlacement(episodeTitle: nil,
                              positionSeconds: 90,
                              totalEpisodes: nil),
            .init(episodeIndex: 0, resumeSeconds: 0))
        // 集号超出已知总集数（供给变更）：同样回首集零秒。
        XCTAssertEqual(
            L.resumePlacement(episodeTitle: "第90集",
                              positionSeconds: 90,
                              totalEpisodes: 80),
            .init(episodeIndex: 0, resumeSeconds: 0))
        // 无历史秒数：集号保留、秒数零。
        XCTAssertEqual(
            L.resumePlacement(episodeTitle: "第12集",
                              positionSeconds: nil,
                              totalEpisodes: nil),
            .init(episodeIndex: 11, resumeSeconds: 0))
    }

    func testAutoSkipChainResolveSuccessDoesNotResetCap() {
        typealias L = ShortDramaFeedLogic
        // 连续「解析成功+播放失败」：解析不清零，跳满8次后
        // 第9条失败停错误卡，不连跳整页。
        var skips = 0
        var failed: Set<Int> = []
        for index in 0..<9 {
            skips = L.consecutiveAutoSkips(after: .resolved,
                                           current: skips)
            failed.insert(index)
            let action = L.failureAction(
                current: index, count: 20, failed: failed,
                consecutiveAutoSkips: skips, manual: false)
            if index < 8 {
                XCTAssertEqual(action, .autoSkip(to: index + 1),
                               "第\(index + 1)条失败应自动跳过")
                skips = L.consecutiveAutoSkips(after: .autoSkipped,
                                               current: skips)
            } else {
                XCTAssertEqual(action, .stayWithError,
                               "跳满上限后应停错误卡")
            }
        }
        XCTAssertEqual(skips, 8)
        // 首帧确认与手动切条才清零。
        XCTAssertEqual(
            L.consecutiveAutoSkips(after: .firstFrame, current: skips), 0)
        XCTAssertEqual(
            L.consecutiveAutoSkips(after: .manualNavigation,
                                   current: skips), 0)
        XCTAssertEqual(
            L.consecutiveAutoSkips(after: .resolved, current: skips), 8)
    }

    func testEmptyFirstPageContinuesThenPreservesExisting() {
        typealias L = ShortDramaFeedLogic
        // 首批空且有 cursor：自动续拉后续批次。
        XCTAssertEqual(
            L.emptyFirstPageAction(itemCount: 0, nextCursor: "8",
                                   hasExistingItems: false,
                                   fetchAttempts: 1),
            .fetchNext(cursor: "8"))
        // 续拉到有供给：用该页。
        XCTAssertEqual(
            L.emptyFirstPageAction(itemCount: 12, nextCursor: "24",
                                   hasExistingItems: false,
                                   fetchAttempts: 2),
            .usePage)
        // 耗尽仍为空：已有内容保留旧 Feed，本无内容才空态。
        XCTAssertEqual(
            L.emptyFirstPageAction(itemCount: 0, nextCursor: nil,
                                   hasExistingItems: true,
                                   fetchAttempts: 3),
            .preserveExisting)
        XCTAssertEqual(
            L.emptyFirstPageAction(itemCount: 0, nextCursor: nil,
                                   hasExistingItems: false,
                                   fetchAttempts: 3),
            .showEmpty)
        // cursor 不推进也防无限续拉：达上限按耗尽处置。
        XCTAssertEqual(
            L.emptyFirstPageAction(itemCount: 0, nextCursor: "8",
                                   hasExistingItems: true,
                                   fetchAttempts: 32),
            .preserveExisting)
    }

    func testEndedAdvancesOrLoops() {
        XCTAssertEqual(
            ShortDramaFeedLogic.endedAction(current: 1, count: 4, failed: [2]),
            .advance(to: 3))
        XCTAssertEqual(
            ShortDramaFeedLogic.endedAction(current: 3, count: 4, failed: []),
            .loopCurrent)
    }

    // MARK: 进度

    func testProgressFractionClamps() {
        XCTAssertEqual(ShortDramaFeedLogic.progressFraction(
            position: 30, duration: 60), 0.5, accuracy: 0.0001)
        XCTAssertEqual(ShortDramaFeedLogic.progressFraction(
            position: 90, duration: 60), 1, accuracy: 0.0001)
        XCTAssertEqual(ShortDramaFeedLogic.progressFraction(
            position: -5, duration: 60), 0, accuracy: 0.0001)
        XCTAssertEqual(ShortDramaFeedLogic.progressFraction(
            position: 10, duration: 0), 0, accuracy: 0.0001)
        XCTAssertEqual(ShortDramaFeedLogic.progressFraction(
            position: .nan, duration: 60), 0, accuracy: 0.0001)
    }

    func testSeekSecondsClampsBeforeEnd() {
        XCTAssertEqual(ShortDramaFeedLogic.seekSeconds(
            fraction: 0.5, duration: 60), 30, accuracy: 0.0001)
        XCTAssertEqual(ShortDramaFeedLogic.seekSeconds(
            fraction: 1, duration: 60), 59.75, accuracy: 0.0001)
        XCTAssertEqual(ShortDramaFeedLogic.seekSeconds(
            fraction: 2, duration: 60), 59.75, accuracy: 0.0001)
        XCTAssertEqual(ShortDramaFeedLogic.seekSeconds(
            fraction: 0.5, duration: 0), 0, accuracy: 0.0001)
    }

    func testResumePositionRules() {
        XCTAssertEqual(ShortDramaFeedLogic.resumePosition(
            saved: 2, duration: 60), 0)
        XCTAssertEqual(ShortDramaFeedLogic.resumePosition(
            saved: 30, duration: 60), 30)
        // 已看完（>=95%）从头播。
        XCTAssertEqual(ShortDramaFeedLogic.resumePosition(
            saved: 58, duration: 60), 0)
        // 时长未知时信任供给层续播点。
        XCTAssertEqual(ShortDramaFeedLogic.resumePosition(
            saved: 30, duration: 0), 30)
    }

    func testTimeLabel() {
        XCTAssertEqual(ShortDramaFeedLogic.timeLabel(0), "0:00")
        XCTAssertEqual(ShortDramaFeedLogic.timeLabel(65), "1:05")
        XCTAssertEqual(ShortDramaFeedLogic.timeLabel(600), "10:00")
        XCTAssertEqual(ShortDramaFeedLogic.timeLabel(.nan), "0:00")
    }

    // MARK: 画幅适配

    func testLandscapeVideoAlwaysFitNoCrop() {
        // 16:9 横屏片在竖屏容器里完整装框，不裁左右。
        XCTAssertEqual(
            ShortDramaFeedLogic.surfaceFit(
                videoWidth: 1920, videoHeight: 1080,
                containerWidth: 390, containerHeight: 844), .fit)
        let size = ShortDramaFeedLogic.surfaceSize(
            videoWidth: 1920, videoHeight: 1080,
            containerWidth: 390, containerHeight: 844)
        XCTAssertEqual(size.width, 390, accuracy: 0.5)
        XCTAssertEqual(size.height, 219.4, accuracy: 0.5)
    }

    func testPortraitVideoFillsWhenCropAcceptable() {
        // 9:16 竖屏片铺满 390x844 只裁一点点。
        XCTAssertEqual(
            ShortDramaFeedLogic.surfaceFit(
                videoWidth: 1080, videoHeight: 1920,
                containerWidth: 390, containerHeight: 844), .fill)
        let size = ShortDramaFeedLogic.surfaceSize(
            videoWidth: 1080, videoHeight: 1920,
            containerWidth: 390, containerHeight: 844)
        XCTAssertGreaterThanOrEqual(size.width, 390)
        XCTAssertGreaterThanOrEqual(size.height, 844)
    }

    func testSquareishVideoFitsInsteadOfHeavyCrop() {
        // 4:5 片铺满竖屏要裁太多，改 fit 保完整画面。
        XCTAssertEqual(
            ShortDramaFeedLogic.surfaceFit(
                videoWidth: 1080, videoHeight: 1350,
                containerWidth: 390, containerHeight: 844), .fit)
    }

    func testLandscapeLayoutMovesUpIntoUsableRegion() {
        // 横版片不能整屏居中：画面须落在顶栏与底部信息之间，
        // 顶部不留大片空白、底部不被标题/通栏遮住。
        let layout = ShortDramaFeedLogic.surfaceLayout(
            videoWidth: 1920, videoHeight: 1080,
            containerWidth: 393, containerHeight: 852,
            safeTop: 59, safeBottom: 34, chromeVisible: true)
        XCTAssertEqual(layout.width, 393, accuracy: 0.5)
        XCTAssertEqual(layout.height, 221, accuracy: 1)
        let top = layout.centerY - layout.height / 2
        let bottom = layout.centerY + layout.height / 2
        XCTAssertGreaterThan(top, 140)
        XCTAssertLessThan(top, 240)
        XCTAssertLessThan(bottom, 852 - 254)
        XCTAssertLessThan(layout.centerY, 852 / 2)
    }

    func testPortraitFillLayoutStaysFullScreen() {
        let layout = ShortDramaFeedLogic.surfaceLayout(
            videoWidth: 1080, videoHeight: 1920,
            containerWidth: 393, containerHeight: 852,
            safeTop: 59, safeBottom: 34, chromeVisible: true)
        XCTAssertGreaterThanOrEqual(layout.height, 852)
        XCTAssertEqual(layout.centerY, 426, accuracy: 0.5)
    }

    func testSquareishLayoutFitsUsableRegionHeight() {
        // 4:5 完整装框片缩进可用区，不被底部信息遮主体。
        let layout = ShortDramaFeedLogic.surfaceLayout(
            videoWidth: 1080, videoHeight: 1350,
            containerWidth: 393, containerHeight: 852,
            safeTop: 59, safeBottom: 34, chromeVisible: true)
        let bottom = layout.centerY + layout.height / 2
        XCTAssertLessThanOrEqual(bottom, 852 - 254 + 0.5)
        XCTAssertLessThan(layout.width, 393)
    }

    func testUnknownVideoSizeFallsBackToContainer() {
        let size = ShortDramaFeedLogic.surfaceSize(
            videoWidth: 0, videoHeight: 0,
            containerWidth: 390, containerHeight: 844)
        XCTAssertEqual(size.width, 390)
        XCTAssertEqual(size.height, 844)
    }

    // MARK: 双击收藏取舍

    func testDoubleTapOnlyAddsFavorite() {
        XCTAssertEqual(ShortDramaFeedLogic.doubleTapAction(isFavorite: false),
                       .addFavorite)
        XCTAssertEqual(ShortDramaFeedLogic.doubleTapAction(isFavorite: true),
                       .alreadyFavorite)
    }

    // MARK: 集数文案 / 选线

    func testEpisodeLabel() {
        var item = makeItem(id: "a")
        item.episodeIndex = 2
        XCTAssertEqual(item.episodeLabel, "第 3 集")
        item.totalEpisodes = 80
        XCTAssertEqual(item.episodeLabel, "第 3 集 · 共 80 集")
    }

    // MARK: 来源优先级与筛选

    private func makeSourcedItem(id: String, kind: SourceKind,
                                 name: String) -> ShortDramaFeedItem {
        ShortDramaFeedItem(
            id: id,
            source: SourceConfig(name: name, kind: kind,
                                 api: "example.invalid"),
            item: MediaItem(id: id, title: "合成剧 \(id)"))
    }

    func testPluginFirstPutsPluginItemsAheadWithOrdinaryInterleaved() {
        let items = [
            makeSourcedItem(id: "o1", kind: .httpCms, name: "普通源"),
            makeSourcedItem(id: "p1", kind: .hgPlugin, name: "插件源"),
            makeSourcedItem(id: "o2", kind: .httpCms, name: "普通源"),
            makeSourcedItem(id: "p2", kind: .hgPlugin, name: "插件源"),
            makeSourcedItem(id: "p3", kind: .hgPlugin, name: "插件源"),
            makeSourcedItem(id: "p4", kind: .hgPlugin, name: "插件源"),
        ]
        let ordered = ShortDramaFeedLogic.pluginFirst(items)
        XCTAssertEqual(ordered.map(\.id), ["p1", "p2", "p3", "o1", "p4", "o2"])
        // 顶栏标签取当前条目真实来源：首条必须是插件源名。
        XCTAssertEqual(ordered.first?.source.name, "插件源")
    }

    func testDedicatedShortDramaPluginBeatsOtherPlugins() {
        let items = [
            makeSourcedItem(id: "c1", kind: .hgPlugin, name: "采集插件源"),
            makeSourcedItem(id: "d1", kind: .hgPlugin, name: "黄果短剧"),
            makeSourcedItem(id: "o1", kind: .httpCms, name: "普通源"),
            makeSourcedItem(id: "d2", kind: .hgPlugin, name: "黄果短剧"),
        ]
        let ordered = ShortDramaFeedLogic.pluginFirst(items)
        XCTAssertEqual(ordered.first?.id, "d1")
        XCTAssertEqual(ordered.first?.source.name, "黄果短剧")
    }

    func testPluginFirstWithoutPluginKeepsOrder() {
        let items = [makeItem(id: "a"), makeItem(id: "b")]
        XCTAssertEqual(ShortDramaFeedLogic.pluginFirst(items).map(\.id),
                       ["a", "b"])
    }

    func testPluginFirstOnlyPluginDoesNotCrash() {
        let items = [makeSourcedItem(id: "p1", kind: .hgPlugin, name: "插件源")]
        XCTAssertEqual(ShortDramaFeedLogic.pluginFirst(items).map(\.id), ["p1"])
    }

    func testSourceFilterMatches() {
        let plugin = makeSourcedItem(id: "p1", kind: .hgPlugin, name: "插件源")
        let ordinary = makeSourcedItem(id: "o1", kind: .httpCms, name: "普通源")
        let items = [plugin, ordinary]
        XCTAssertEqual(
            ShortDramaFeedLogic.filtered(items, by: .all).count, 2)
        XCTAssertEqual(
            ShortDramaFeedLogic.filtered(items, by: .pluginOnly).map(\.id),
            ["p1"])
        XCTAssertEqual(
            ShortDramaFeedLogic.filtered(
                items, by: .source(ordinary.source.id)).map(\.id), ["o1"])
    }

    func testSelectLinePrefersNamedThenFirstNonEmpty() {
        let empty = PlayLine(id: "l0", name: "空线", episodes: [])
        let lineA = PlayLine(id: "l1", name: "线路一", episodes: [
            PlayEpisode(id: "e1", title: "第1集", urlHint: "x")])
        let lineB = PlayLine(id: "l2", name: "线路二", episodes: [
            PlayEpisode(id: "e2", title: "第1集", urlHint: "y")])
        XCTAssertEqual(
            ShortDramaEngineResolver.selectLine(
                lines: [empty, lineA, lineB], preferredName: "线路二")?.id, "l2")
        XCTAssertEqual(
            ShortDramaEngineResolver.selectLine(
                lines: [empty, lineA, lineB], preferredName: nil)?.id, "l1")
        XCTAssertNil(
            ShortDramaEngineResolver.selectLine(
                lines: [empty], preferredName: "空线"))
    }
}

/// Feed 模型行为测：供给/解析全失败时自动跳过链有上限、
/// 最终停在错误卡；空供给进空态。解析恒抛错，不触碰真实引擎拉流。
@MainActor
final class ShortDramaFeedModelTests: XCTestCase {

    private final class FailingProvider: ShortDramaFeedProviding {
        let count: Int
        private(set) var resolveCalls = 0
        init(count: Int) { self.count = count }
        func loadFeed(cursor: String?) async throws -> ShortDramaFeedPage {
            let source = SourceConfig(name: "合成源", kind: .httpCms,
                                      api: "example.invalid")
            let items = (0..<count).map { index in
                ShortDramaFeedItem(
                    id: "item-\(index)", source: source,
                    item: MediaItem(id: "item-\(index)", title: "合成剧\(index)"),
                    episode: PlayEpisode(id: "ep-\(index)", title: "第1集",
                                         urlHint: "preview"))
            }
            return ShortDramaFeedPage(items: items)
        }
        func resolvePlayable(_ item: ShortDramaFeedItem) async throws
            -> PlayResult {
            resolveCalls += 1
            throw EngineError.network("synthetic")
        }
    }

    private func makeModel(provider: ShortDramaFeedProviding)
        -> ShortDramaFeedModel {
        ShortDramaFeedModel(
            provider: provider,
            actions: ShortDramaActions(
                isFavorite: { _ in false },
                toggleFavorite: { _ in true },
                openPosterPicker: nil, importSource: nil,
                recordProgress: { _, _, _ in }))
    }

    func testEmptyProviderShowsEmptyState() async {
        let model = makeModel(provider: ShortDramaUnavailableProvider())
        model.startIfNeeded()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.feedState, .empty)
        XCTAssertTrue(model.items.isEmpty)
    }

    func testAllFailingFeedAutoSkipsWithCapThenStays() async {
        let provider = FailingProvider(count: 12)
        let model = makeModel(provider: provider)
        model.startIfNeeded()
        // 等自动跳过链跑完（上限 8 次后停在第 9 条错误卡）。
        for _ in 0..<50 where model.itemError == nil {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(model.feedState, .ready)
        XCTAssertEqual(model.currentIndex, 8)
        XCTAssertNotNil(model.itemError)
    }
}

// MARK: - 可见性记账（切 Tab/退后台/浮层分别解除，防串音）

final class ShortDramaVisibilityGateTests: XCTestCase {

    /// 真机 bug 复现序：短剧在播 → 切到剧集 Tab → 退后台 →
    /// 回前台。回前台只解除 scene，tab 仍隐藏，不得续播。
    func testForegroundDoesNotResumeWhenTabHidden() {
        var gate = ShortDramaVisibilityGate()
        XCTAssertTrue(gate.hide(.tab))
        XCTAssertFalse(gate.hide(.scene))
        XCTAssertFalse(gate.show(.scene))
        XCTAssertTrue(gate.isHidden)
        XCTAssertTrue(gate.show(.tab))
        XCTAssertFalse(gate.isHidden)
    }

    func testCoverAndSceneStackIndependently() {
        var gate = ShortDramaVisibilityGate()
        XCTAssertTrue(gate.hide(.cover))
        XCTAssertFalse(gate.hide(.scene))
        XCTAssertFalse(gate.show(.cover))
        XCTAssertTrue(gate.isHidden)
        XCTAssertTrue(gate.show(.scene))
    }

    func testRepeatedHideShowIdempotent() {
        var gate = ShortDramaVisibilityGate()
        XCTAssertTrue(gate.hide(.tab))
        XCTAssertFalse(gate.hide(.tab))
        XCTAssertTrue(gate.show(.tab))
        XCTAssertFalse(gate.show(.tab))
        XCTAssertFalse(gate.isHidden)
    }

    func testPosterPickerAndInfoSheetStackIndependently() {
        var gate = ShortDramaVisibilityGate()
        XCTAssertTrue(gate.hide(.posterPicker))
        XCTAssertFalse(gate.hide(.infoSheet))
        XCTAssertFalse(gate.show(.posterPicker))
        XCTAssertTrue(gate.isHidden)
        XCTAssertTrue(gate.show(.infoSheet))
        XCTAssertFalse(gate.isHidden)
    }
}

// MARK: - 剧集锁定状态机（推荐 → 锁定 → 切集 → 退出）

final class ShortDramaSeriesLockMachineTests: XCTestCase {

    private func tick(_ machine: inout ShortDramaSeriesLockMachine,
                      delta: Double = 0.5,
                      position: Double = 0,
                      duration: Double = 120,
                      playing: Bool = true,
                      firstFrame: Bool = true,
                      buffering: Bool = false,
                      itemID: String = "drama-a",
                      episode: Int = 0,
                      total: Int? = 80) -> ShortDramaLockTrigger? {
        machine.observeTick(
            itemID: itemID, episodeIndex: episode, totalEpisodes: total,
            deltaSeconds: delta, positionSeconds: position,
            durationSeconds: duration, isPlaying: playing,
            hasFirstFrame: firstFrame, isBuffering: buffering)
    }

    func testDwellThresholdBoundary() {
        var machine = ShortDramaSeriesLockMachine()
        // 连续播放 14.5 秒不锁，满 15 秒（含边界）锁定。
        for _ in 0..<29 {
            XCTAssertNil(tick(&machine))
        }
        XCTAssertEqual(machine.continuousSeconds, 14.5, accuracy: 0.001)
        XCTAssertEqual(tick(&machine), .dwell)
    }

    func testProgressThresholdBoundaryFirstWins() {
        var machine = ShortDramaSeriesLockMachine()
        // 120 秒集：35.9 秒（<30%）不锁，36 秒（=30%）锁定，
        // 且远早于 15 秒连续计时之外的判定顺序不影响结果。
        XCTAssertNil(tick(&machine, delta: 0.5, position: 35.9))
        XCTAssertEqual(tick(&machine, delta: 0.5, position: 36), .progress)
    }

    func testShortEpisodeProgressLocksBeforeDwell() {
        var machine = ShortDramaSeriesLockMachine()
        // 40 秒短集：12 秒即达 30%，先于 15 秒连续计时锁定。
        XCTAssertNil(tick(&machine, position: 11.9, duration: 40))
        XCTAssertEqual(tick(&machine, position: 12, duration: 40), .progress)
    }

    func testPauseBufferingAndNoFirstFrameDoNotAccumulate() {
        var machine = ShortDramaSeriesLockMachine()
        for _ in 0..<40 {
            XCTAssertNil(tick(&machine, playing: false))
            XCTAssertNil(tick(&machine, buffering: true))
            XCTAssertNil(tick(&machine, firstFrame: false))
        }
        XCTAssertEqual(machine.continuousSeconds, 0, accuracy: 0.001)
    }

    func testResetDwellOnPauseAndItemChange() {
        var machine = ShortDramaSeriesLockMachine()
        for _ in 0..<20 { _ = tick(&machine) }
        XCTAssertEqual(machine.continuousSeconds, 10, accuracy: 0.001)
        machine.resetDwell()
        XCTAssertEqual(machine.continuousSeconds, 0, accuracy: 0.001)
        for _ in 0..<20 { _ = tick(&machine) }
        // 切到别的剧：计时从零开始，不继承上一部的停留。
        XCTAssertNil(tick(&machine, itemID: "drama-b"))
        XCTAssertEqual(machine.continuousSeconds, 0.5, accuracy: 0.001)
    }

    func testHugeTickDeltaClamped() {
        var machine = ShortDramaSeriesLockMachine()
        // 后台回来一 tick 跳 60 秒只算 2 秒，不误锁。
        XCTAssertNil(tick(&machine, delta: 60))
        XCTAssertEqual(machine.continuousSeconds, 2, accuracy: 0.001)
    }

    func testUnknownDurationFallsBackToDwellOnly() {
        var machine = ShortDramaSeriesLockMachine()
        XCTAssertNil(tick(&machine, position: 999, duration: 0))
        for _ in 0..<28 { XCTAssertNil(tick(&machine, duration: 0)) }
        XCTAssertEqual(tick(&machine, duration: 0), .dwell)
    }

    func testLockSwipeExitAndSuppression() {
        var machine = ShortDramaSeriesLockMachine()
        machine.lock(itemID: "drama-a", feedIndex: 5,
                     episodeIndex: 0, totalEpisodes: 3)
        XCTAssertTrue(machine.isSeries)
        XCTAssertEqual(machine.returnFeedIndex, 5)
        // 剧集模式上下滑切集，首集上滑到头。
        XCTAssertEqual(machine.seriesSwipeAction(direction: -1),
                       .alreadyFirst)
        XCTAssertEqual(machine.seriesSwipeAction(direction: 1),
                       .goToEpisode(1))
        machine.episodeChanged(episodeIndex: 2, totalEpisodes: 3)
        XCTAssertEqual(machine.seriesSwipeAction(direction: 1),
                       .alreadyLatest)
        XCTAssertEqual(machine.seriesSwipeAction(direction: -1),
                       .goToEpisode(1))
        // 退出恢复推荐流位置；同集进度已过阈值也不自动重锁。
        XCTAssertEqual(machine.exitSeries(), 5)
        XCTAssertFalse(machine.isSeries)
        XCTAssertNil(tick(&machine, position: 100, episode: 2, total: 3))
        // 刷去别的剧再回来：抑制解除，重新按停留判定。
        _ = tick(&machine, itemID: "drama-b", episode: 0, total: 3)
        XCTAssertEqual(tick(&machine, position: 100, episode: 2, total: 3),
                       .progress)
    }

    func testSeriesSwipeNeedsEpisodeListWhenTotalUnknown() {
        var machine = ShortDramaSeriesLockMachine()
        machine.lock(itemID: "drama-a", feedIndex: 0,
                     episodeIndex: 4, totalEpisodes: nil)
        XCTAssertEqual(machine.seriesSwipeAction(direction: 1),
                       .needEpisodeList)
        XCTAssertEqual(machine.seriesSwipeAction(direction: -1),
                       .goToEpisode(3))
        machine.updateTotalEpisodes(5)
        XCTAssertEqual(machine.seriesSwipeAction(direction: 1),
                       .alreadyLatest)
    }

    func testEndedActionsAcrossModes() {
        var machine = ShortDramaSeriesLockMachine()
        // 推荐模式播完且有下一集：锁定并自动下一集（短集兜底）。
        machine.beginRecommendItem(itemID: "drama-a", episodeIndex: 0,
                                   totalEpisodes: 3)
        XCTAssertEqual(machine.endedAction(itemID: "drama-a",
                                           episodeListKnown: false),
                       .lockAndAdvance(toEpisode: 1))
        // 推荐模式末集播完：回推荐流下一条。
        machine.beginRecommendItem(itemID: "drama-a", episodeIndex: 2,
                                   totalEpisodes: 3)
        XCTAssertEqual(machine.endedAction(itemID: "drama-a",
                                           episodeListKnown: false),
                       .advanceFeed)
        // 总集数未知：先拉集表判定。
        machine.beginRecommendItem(itemID: "drama-a", episodeIndex: 0,
                                   totalEpisodes: nil)
        // totalEpisodes 已被上一轮写入 3，重置后才是未知。
        machine.resetToRecommend()
        machine.beginRecommendItem(itemID: "drama-a", episodeIndex: 0,
                                   totalEpisodes: nil)
        XCTAssertEqual(machine.endedAction(itemID: "drama-a",
                                           episodeListKnown: false),
                       .needEpisodeList)
        XCTAssertEqual(machine.endedAction(itemID: "drama-a",
                                           episodeListKnown: true),
                       .advanceFeed)
        // 剧集模式播完自动下一集；最新集停住提示。
        machine.lock(itemID: "drama-a", feedIndex: 0,
                     episodeIndex: 1, totalEpisodes: 3)
        XCTAssertEqual(machine.endedAction(itemID: "drama-a",
                                           episodeListKnown: true),
                       .advance(toEpisode: 2))
        machine.episodeChanged(episodeIndex: 2, totalEpisodes: 3)
        XCTAssertEqual(machine.endedAction(itemID: "drama-a",
                                           episodeListKnown: true),
                       .alreadyLatest)
    }

    func testExitedEpisodeEndedDoesNotRelock() {
        var machine = ShortDramaSeriesLockMachine()
        machine.lock(itemID: "drama-a", feedIndex: 2,
                     episodeIndex: 0, totalEpisodes: 3)
        _ = machine.exitSeries()
        machine.beginRecommendItem(itemID: "drama-a", episodeIndex: 0,
                                   totalEpisodes: 3)
        XCTAssertEqual(machine.endedAction(itemID: "drama-a",
                                           episodeListKnown: true),
                       .advanceFeed)
    }

    func testPolicySanitizesExtremeValues() {
        let policy = ShortDramaSeriesLockPolicy(
            dwellSeconds: .nan, progressFraction: 5)
        XCTAssertEqual(policy.dwellSeconds, 15)
        XCTAssertEqual(policy.progressFraction, 0.95, accuracy: 0.001)
        XCTAssertEqual(ShortDramaSeriesLockPolicy.default.dwellSeconds, 15)
        XCTAssertEqual(ShortDramaSeriesLockPolicy.default.progressFraction,
                       0.30, accuracy: 0.001)
    }

    func testSwipeDirectionSharedByBothModes() {
        XCTAssertEqual(ShortDramaFeedLogic.swipeDirection(
            translationY: -200, predictedTranslationY: -200,
            pageHeight: 800), 1)
        XCTAssertEqual(ShortDramaFeedLogic.swipeDirection(
            translationY: 200, predictedTranslationY: 200,
            pageHeight: 800), -1)
        XCTAssertEqual(ShortDramaFeedLogic.swipeDirection(
            translationY: -50, predictedTranslationY: -60,
            pageHeight: 800), 0)
    }

    func testEpisodeGroups() {
        let groups = ShortDramaFeedLogic.episodeGroups(totalEpisodes: 80)
        XCTAssertEqual(groups.count, 3)
        XCTAssertEqual(groups[0].start, 0)
        XCTAssertEqual(groups[0].end, 29)
        XCTAssertEqual(groups[1].start, 30)
        XCTAssertEqual(groups[1].end, 59)
        XCTAssertEqual(groups[2].start, 60)
        XCTAssertEqual(groups[2].end, 79)
        XCTAssertEqual(ShortDramaFeedLogic.episodeGroupLabel(
            start: groups[1].start, end: groups[1].end), "31-60")
        // 打开面板定位当前集所在组。
        XCTAssertEqual(ShortDramaFeedLogic.episodeGroupIndex(
            episodeIndex: 0, totalEpisodes: 80), 0)
        XCTAssertEqual(ShortDramaFeedLogic.episodeGroupIndex(
            episodeIndex: 45, totalEpisodes: 80), 1)
        XCTAssertEqual(ShortDramaFeedLogic.episodeGroupIndex(
            episodeIndex: 79, totalEpisodes: 80), 2)
        XCTAssertTrue(ShortDramaFeedLogic.episodeGroups(
            totalEpisodes: 0).isEmpty)
        XCTAssertEqual(ShortDramaFeedLogic.episodeGroups(
            totalEpisodes: 30).count, 1)
    }
}

// MARK: - 模型层剧集模式行为（合成供给，解析恒失败不触网）

@MainActor
final class ShortDramaSeriesModeModelTests: XCTestCase {

    private final class SeriesProvider: ShortDramaFeedProviding {
        let source = SourceConfig(name: "合成源", kind: .httpCms,
                                  api: "example.invalid")
        func loadFeed(cursor: String?) async throws -> ShortDramaFeedPage {
            let items = (0..<3).map { index in
                ShortDramaFeedItem(
                    id: "drama-\(index)", source: source,
                    item: MediaItem(id: "drama-\(index)",
                                    title: "合成剧\(index)"),
                    episode: PlayEpisode(id: "ep-0", title: "第1集",
                                         urlHint: "preview"),
                    totalEpisodes: 3)
            }
            return ShortDramaFeedPage(items: items)
        }
        func resolvePlayable(_ item: ShortDramaFeedItem) async throws
            -> PlayResult {
            // 延迟失败模拟正常播放中切集：恒即时失败会触发
            // 同剧连败脱困（复按 B1 新行为），导航断言无从测。
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            throw EngineError.network("synthetic")
        }
        func episodes(for item: ShortDramaFeedItem) async throws
            -> [ShortDramaFeedEpisodeRef] {
            (0..<3).map { index in
                ShortDramaFeedEpisodeRef(
                    index: index,
                    episode: PlayEpisode(id: "ep-\(index)",
                                         title: "第\(index + 1)集",
                                         urlHint: "preview"),
                    lineName: "合成线路")
            }
        }
    }

    private func makeModel() -> ShortDramaFeedModel {
        ShortDramaFeedModel(
            provider: SeriesProvider(),
            actions: ShortDramaActions(
                isFavorite: { _ in false },
                toggleFavorite: { _ in true },
                openPosterPicker: nil, importSource: nil,
                recordProgress: { _, _, _ in }))
    }

    private func waitReady(_ model: ShortDramaFeedModel) async {
        model.startIfNeeded()
        for _ in 0..<50 where model.feedState != .ready {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(model.feedState, .ready)
    }

    func testPosterPickEntersSeriesAndExitRestoresRecommend() async {
        let model = makeModel()
        await waitReady(model)
        XCTAssertEqual(model.playbackMode, .recommend)
        // 海报选片点选 Feed 外的剧：插入当前位置并进剧集模式。
        let picked = ShortDramaFeedItem(
            id: "picked-1",
            source: SourceConfig(name: "合成源", kind: .httpCms,
                                 api: "example.invalid"),
            item: MediaItem(id: "picked-1", title: "选片剧"),
            episode: PlayEpisode(id: "ep-0", title: "第1集",
                                 urlHint: "preview"),
            totalEpisodes: 3)
        model.enterSeriesFromPosterPick(picked)
        XCTAssertEqual(model.playbackMode, .series)
        XCTAssertEqual(model.currentItem?.item.title, "选片剧")
        let pickedIndex = model.currentIndex
        // 剧集模式上滑切下一集（不切去别的剧）。
        model.handleSwipe(direction: 1)
        for _ in 0..<50 where model.currentItem?.episodeIndex != 1 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(model.currentItem?.episodeIndex, 1)
        XCTAssertEqual(model.currentIndex, pickedIndex)
        XCTAssertEqual(model.currentItem?.episodeLabel, "第 2 集 · 共 3 集")
        // 下滑回上一集，首集再下滑提示已是第一集不切走。
        model.handleSwipe(direction: -1)
        for _ in 0..<50 where model.currentItem?.episodeIndex != 0 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        model.handleSwipe(direction: -1)
        XCTAssertEqual(model.currentItem?.episodeIndex, 0)
        XCTAssertEqual(model.toast, "已是第一集")
        // 退出回推荐，停在选片剧的推荐流位置。
        model.exitSeriesMode()
        XCTAssertEqual(model.playbackMode, .recommend)
        XCTAssertEqual(model.currentIndex, pickedIndex)
    }

    func testSilentLockExitButtonAndExitKeepsEpisode() async {
        let model = makeModel()
        await waitReady(model)
        // 未锁定：左上是切源钮、无返回钮。（合成供给解析
        // 恒失败会弹跳过 toast，与锁定无关；静默断言看
        // 进出前后 toast 不变。）
        XCTAssertFalse(model.showsSeriesExitButton)
        XCTAssertEqual(
            ShortDramaFeedLogic.topBarLeadingAction(
                isSeriesMode: model.isSeriesMode), .sourcePicker)
        let toastBefore = model.toast
        // 停留锁定静默进入（等同点通栏/加载新页面）：
        // 不弹新 toast，左上切源钮换成返回钮。
        model.enterSeriesMode(trigger: .dwell)
        XCTAssertTrue(model.isSeriesMode)
        XCTAssertTrue(model.showsSeriesExitButton)
        XCTAssertEqual(
            ShortDramaFeedLogic.topBarLeadingAction(
                isSeriesMode: model.isSeriesMode), .exitSeriesMode)
        XCTAssertEqual(model.toast, toastBefore)
        let index = model.currentIndex
        let episode = model.currentItem?.episodeIndex
        // 点返回退出：解除锁定、返回钮消失、集号/位置不变、
        // 不弹 toast（当前集继续播，模型层不重解析）。
        model.exitSeriesMode()
        XCTAssertFalse(model.isSeriesMode)
        XCTAssertFalse(model.showsSeriesExitButton)
        XCTAssertEqual(
            ShortDramaFeedLogic.topBarLeadingAction(
                isSeriesMode: model.isSeriesMode), .sourcePicker)
        XCTAssertEqual(model.currentIndex, index)
        XCTAssertEqual(model.currentItem?.episodeIndex, episode)
        XCTAssertEqual(model.toast, toastBefore)
    }

    func testTopBarLeadingActionBySeriesMode() {
        // 未锁定左上切源，剧集模式左上返回（新页面语义）；
        // 右上无返回钮、第二行无来源下拉为 View 结构，
        // 由模拟器截图验收，逻辑层只断言左上处置映射。
        XCTAssertEqual(
            ShortDramaFeedLogic.topBarLeadingAction(
                isSeriesMode: false), .sourcePicker)
        XCTAssertEqual(
            ShortDramaFeedLogic.topBarLeadingAction(
                isSeriesMode: true), .exitSeriesMode)
    }

    func testMuteStateKeptAcrossEpisodeAndEngineSwitch() async {
        let model = makeModel()
        await waitReady(model)
        model.toggleMute()
        XCTAssertTrue(model.player.isMuted)
        // AV 原生静音真实置位（不只图标）。
        XCTAssertTrue(model.player.session.avEngine.player.isMuted)
        XCTAssertTrue(model.player.session.mpvEngine.isMuted)
        // 切集后静音保持。
        model.enterSeriesMode(trigger: .manualSelection)
        model.handleSwipe(direction: 1)
        for _ in 0..<50 where model.currentItem?.episodeIndex != 1 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(model.player.isMuted)
        XCTAssertTrue(model.player.session.avEngine.player.isMuted)
        // 取消静音恢复。
        model.toggleMute()
        XCTAssertFalse(model.player.isMuted)
        XCTAssertFalse(model.player.session.avEngine.player.isMuted)
        XCTAssertFalse(model.player.session.mpvEngine.isMuted)
    }

    func testSelectEpisodeEntersSeriesMode() async {
        let model = makeModel()
        await waitReady(model)
        let ref = ShortDramaFeedEpisodeRef(
            index: 2,
            episode: PlayEpisode(id: "ep-2", title: "第3集",
                                 urlHint: "preview"),
            lineName: "合成线路")
        model.selectEpisode(ref)
        XCTAssertEqual(model.playbackMode, .series)
        XCTAssertEqual(model.currentItem?.episodeIndex, 2)
        // 末集上滑提示已是最新集。
        model.handleSwipe(direction: 1)
        XCTAssertEqual(model.toast, "已是最新集 · 点左上角返回回推荐")
        XCTAssertEqual(model.currentItem?.episodeIndex, 2)
    }
}

/// 首段分片预拉策略与健康门控（2026-12-24）。
final class ShortDramaSegmentPrefetchTests: XCTestCase {
    func testPolicyByNetworkClass() {
        let wifi = ShortDramaSegmentPrefetchPolicy.plan(network: .wifi)
        XCTAssertEqual(wifi?.maxSegments, 3)
        XCTAssertEqual(wifi?.byteCap, 4 * 1024 * 1024)
        let cell = ShortDramaSegmentPrefetchPolicy.plan(network: .cellular)
        XCTAssertEqual(cell?.maxSegments, 1)
        XCTAssertEqual(cell?.byteCap, 1024 * 1024)
        XCTAssertEqual(ShortDramaSegmentPrefetchPolicy.plan(network: .unknown),
                       cell)
        XCTAssertNil(ShortDramaSegmentPrefetchPolicy.plan(network: .lowData))
    }

    func testHealthGate() throws {
        let plan = try XCTUnwrap(
            ShortDramaSegmentPrefetchPolicy.plan(network: .wifi))
        XCTAssertFalse(ShortDramaSegmentPrefetchPolicy.shouldStart(
            plan: plan, hasFirstFrame: false, isBuffering: false,
            isPlaying: true, healthySeconds: 10))
        XCTAssertFalse(ShortDramaSegmentPrefetchPolicy.shouldStart(
            plan: plan, hasFirstFrame: true, isBuffering: true,
            isPlaying: true, healthySeconds: 10))
        XCTAssertFalse(ShortDramaSegmentPrefetchPolicy.shouldStart(
            plan: plan, hasFirstFrame: true, isBuffering: false,
            isPlaying: false, healthySeconds: 10))
        XCTAssertFalse(ShortDramaSegmentPrefetchPolicy.shouldStart(
            plan: plan, hasFirstFrame: true, isBuffering: false,
            isPlaying: true, healthySeconds: 1.9))
        XCTAssertTrue(ShortDramaSegmentPrefetchPolicy.shouldStart(
            plan: plan, hasFirstFrame: true, isBuffering: false,
            isPlaying: true, healthySeconds: 2))
    }

    @MainActor
    func testCoordinatorWaitsForHealthAndCancelStops() async throws {
        let coordinator = ShortDramaPrewarmCoordinator(
            resolve: { _ in PlayResult(url: "https://cdn.example.com/a.m3u8") },
            episodes: { _ in [] })
        var fired: [String] = []
        var cancelled = 0
        coordinator.segmentPrefetcher = { result, _ in fired.append(result.url) }
        coordinator.segmentPrefetchCanceller = { cancelled += 1 }
        // 当前集缓冲中：健康门控不放行。
        coordinator.healthProvider = {
            (hasFirstFrame: true, isBuffering: true, isPlaying: true)
        }
        coordinator.scheduleSegmentPrefetch(
            result: PlayResult(url: "https://cdn.example.com/a.m3u8"),
            network: .wifi)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertTrue(fired.isEmpty, "卡顿时不应启动分片预拉")
        // 取消后即使恢复健康也不再启动。
        coordinator.cancelSegmentPrefetch()
        XCTAssertEqual(cancelled, 1)
        coordinator.healthProvider = {
            (hasFirstFrame: true, isBuffering: false, isPlaying: true)
        }
        try await Task.sleep(nanoseconds: 2_600_000_000)
        XCTAssertTrue(fired.isEmpty, "取消后不应再启动")
        // 健康持续达标后启动一次；低数据永不启动。
        coordinator.scheduleSegmentPrefetch(
            result: PlayResult(url: "https://cdn.example.com/b.m3u8"),
            network: .wifi)
        try await Task.sleep(nanoseconds: 2_800_000_000)
        XCTAssertEqual(fired, ["https://cdn.example.com/b.m3u8"])
        coordinator.scheduleSegmentPrefetch(
            result: PlayResult(url: "https://cdn.example.com/c.m3u8"),
            network: .lowData)
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(fired.count, 1, "低数据不应分片预拉")
    }
}

// MARK: - B1 整批供给失败换源 / 重试有界 / S4 失败态 / S6 续播

final class ShortDramaSupplyEscapeLogicTests: XCTestCase {

    func testSupplyEscapeJumpsToDifferentSourceAfterThreeFailures() {
        typealias L = ShortDramaFeedLogic
        let a = UUID(), b = UUID()
        // 同源连败 3 条：第 4 条同源不跳，直接跳异源条目。
        XCTAssertEqual(
            L.supplyEscapeAction(
                current: 2, sourceIDs: [a, a, a, a, b],
                failed: [0, 1, 2], sameSourceStreak: 3,
                consecutiveAutoSkips: 2, hasNextCursor: true),
            .jumpToDifferentSource(4))
        // 异源条目已失败则跳过它找下一个异源。
        XCTAssertEqual(
            L.supplyEscapeAction(
                current: 2, sourceIDs: [a, a, a, b, b],
                failed: [0, 1, 2, 3], sameSourceStreak: 3,
                consecutiveAutoSkips: 2, hasNextCursor: false),
            .jumpToDifferentSource(4))
        // 向前无异源时回绕到前面未试过的异源条目。
        XCTAssertEqual(
            L.supplyEscapeAction(
                current: 3, sourceIDs: [b, a, a, a],
                failed: [1, 2, 3], sameSourceStreak: 3,
                consecutiveAutoSkips: 2, hasNextCursor: false),
            .jumpToDifferentSource(0))
    }

    func testSupplyEscapeLoadsNextBatchWhenNoDifferentSourceLoaded() {
        typealias L = ShortDramaFeedLogic
        let a = UUID()
        XCTAssertEqual(
            L.supplyEscapeAction(
                current: 2, sourceIDs: [a, a, a, a],
                failed: [0, 1, 2], sameSourceStreak: 3,
                consecutiveAutoSkips: 2, hasNextCursor: true),
            .loadNextBatch)
        // 拉批次数有界：达上限不再召回。
        XCTAssertEqual(
            L.supplyEscapeAction(
                current: 2, sourceIDs: [a, a, a, a],
                failed: [0, 1, 2], sameSourceStreak: 3,
                consecutiveAutoSkips: 2, hasNextCursor: true,
                batchAttempts: L.maxSupplyEscapeBatchAttempts),
            .none)
        // 无下一批且无异源：走原自动跳过/错误卡，不空转。
        XCTAssertEqual(
            L.supplyEscapeAction(
                current: 2, sourceIDs: [a, a, a, a],
                failed: [0, 1, 2], sameSourceStreak: 3,
                consecutiveAutoSkips: 2, hasNextCursor: false),
            .none)
    }

    func testSupplyEscapeRespectsThresholdAndAutoSkipCap() {
        typealias L = ShortDramaFeedLogic
        let a = UUID(), b = UUID()
        // 连败未达阈值不换供给（单条坏集走普通跳过）。
        XCTAssertEqual(
            L.supplyEscapeAction(
                current: 1, sourceIDs: [a, a, b],
                failed: [0, 1], sameSourceStreak: 2,
                consecutiveAutoSkips: 1, hasNextCursor: true),
            .none)
        // 连续自动跳过达上限 8：换供给也不再推进，停错误卡。
        XCTAssertEqual(
            L.supplyEscapeAction(
                current: 2, sourceIDs: [a, a, a, b],
                failed: [0, 1, 2], sameSourceStreak: 3,
                consecutiveAutoSkips: 8, hasNextCursor: true),
            .none)
    }

    func testManualRetryIsBounded() {
        typealias L = ShortDramaFeedLogic
        XCTAssertEqual(L.retryDecision(attemptsSoFar: 0), .retry(attempt: 1))
        XCTAssertEqual(L.retryDecision(attemptsSoFar: 1), .retry(attempt: 2))
        XCTAssertEqual(
            L.retryDecision(attemptsSoFar: L.maxManualRetriesPerItem),
            .giveUpAndEscape)
        // 解析超时 + 首帧总期限有界，不再约 20 秒回错误卡。
        XCTAssertLessThan(
            L.retryResolveTimeoutSeconds
                + L.retryFirstFrameDeadlineSeconds, 20)
    }

    func testEpisodeStatusTextIsHonestWhenFailed() {
        typealias L = ShortDramaFeedLogic
        // 失败态：不写播放中（S4 选集面板假状态）。
        XCTAssertEqual(
            L.episodeStatusText(isCurrent: true, isWatched: false,
                                hasError: true, isPlaying: false,
                                hasFirstFrame: false, isResolving: false),
            "播放失败")
        XCTAssertEqual(
            L.episodeAccessibilitySuffix(
                isCurrent: true, isWatched: false, hasError: true,
                isPlaying: false, hasFirstFrame: false,
                isResolving: false),
            "，播放失败")
        // 真正在播才写播放中；暂停/加载如实写。
        XCTAssertEqual(
            L.episodeStatusText(isCurrent: true, isWatched: false,
                                hasError: false, isPlaying: true,
                                hasFirstFrame: true, isResolving: false),
            "播放中")
        // 当前集已出首帧暂停在开头：写已暂停，不写未播放。
        XCTAssertEqual(
            L.episodeStatusText(isCurrent: true, isWatched: false,
                                hasError: false, isPlaying: false,
                                hasFirstFrame: true, isResolving: false),
            "已暂停")
        XCTAssertEqual(
            L.episodeStatusText(isCurrent: true, isWatched: false,
                                hasError: false, isPlaying: false,
                                hasFirstFrame: false, isResolving: true),
            "加载中")
        XCTAssertEqual(
            L.episodeStatusText(isCurrent: false, isWatched: true,
                                hasError: true, isPlaying: false,
                                hasFirstFrame: false, isResolving: false),
            "已看")
        // 失败/时长未知不展示假进度。
        XCTAssertFalse(L.shouldShowPlaybackProgress(
            hasError: true, duration: 120))
        XCTAssertFalse(L.shouldShowPlaybackProgress(
            hasError: false, duration: 0))
        XCTAssertTrue(L.shouldShowPlaybackProgress(
            hasError: false, duration: 120))
    }

    func testEpisodeStatusTextShowsPlayedProgress() {
        typealias L = ShortDramaFeedLogic
        // 复按实证：当前集已播 0:24 打开选集写「未播放」。
        // 暂停后必须按播放进度写已播秒数。
        XCTAssertEqual(
            L.episodeStatusText(isCurrent: true, isWatched: false,
                                hasError: false, isPlaying: false,
                                hasFirstFrame: true, isResolving: false,
                                positionSeconds: 24,
                                durationSeconds: 120),
            "已播 0:24")
        XCTAssertEqual(
            L.episodeAccessibilitySuffix(
                isCurrent: true, isWatched: false, hasError: false,
                isPlaying: false, hasFirstFrame: true,
                isResolving: false, positionSeconds: 24,
                durationSeconds: 120),
            "，已播 0:24")
        // 切走的集保留已播秒数；看至九成写已看。
        XCTAssertEqual(
            L.episodeStatusText(isCurrent: false, isWatched: false,
                                hasError: false, isPlaying: false,
                                hasFirstFrame: false, isResolving: false,
                                positionSeconds: 24,
                                durationSeconds: 120),
            "已播 0:24")
        XCTAssertEqual(
            L.episodeStatusText(isCurrent: false, isWatched: false,
                                hasError: false, isPlaying: false,
                                hasFirstFrame: false, isResolving: false,
                                positionSeconds: 114,
                                durationSeconds: 120),
            "已看")
        // 没播过的集仍空白；重播已看集解析中不回退未播放。
        XCTAssertEqual(
            L.episodeStatusText(isCurrent: false, isWatched: false,
                                hasError: false, isPlaying: false,
                                hasFirstFrame: false, isResolving: false),
            " ")
        XCTAssertEqual(
            L.episodeStatusText(isCurrent: true, isWatched: false,
                                hasError: false, isPlaying: false,
                                hasFirstFrame: false, isResolving: true,
                                positionSeconds: 24,
                                durationSeconds: 120),
            "已播 0:24")
        // 失败优先于已播秒数，不掩盖播放失败。
        XCTAssertEqual(
            L.episodeStatusText(isCurrent: true, isWatched: false,
                                hasError: true, isPlaying: false,
                                hasFirstFrame: true, isResolving: false,
                                positionSeconds: 24,
                                durationSeconds: 120),
            "播放失败")
    }

    func testMergedEpisodeProgressFollowsLatestPosition() {
        typealias L = ShortDramaFeedLogic
        let first = L.mergedEpisodeProgress(
            existing: nil, positionSeconds: 24, durationSeconds: 120)
        XCTAssertEqual(first, .init(positionSeconds: 24,
                                    durationSeconds: 120))
        // 拖回开头：标签跟随最新位置；时长回 0 不冲掉已知时长。
        XCTAssertEqual(
            L.mergedEpisodeProgress(existing: first,
                                    positionSeconds: 3,
                                    durationSeconds: 0),
            .init(positionSeconds: 3, durationSeconds: 120))
        // 非法位置不覆盖已有记录。
        XCTAssertEqual(
            L.mergedEpisodeProgress(existing: first,
                                    positionSeconds: .nan,
                                    durationSeconds: 120),
            first)
        XCTAssertTrue(ShortDramaEpisodeProgress(
            positionSeconds: 114, durationSeconds: 120).isNearEnd)
        XCTAssertFalse(ShortDramaEpisodeProgress(
            positionSeconds: 24, durationSeconds: 120).isNearEnd)
    }

    func testRefreshOutcomePrefersNewSupplyAndNeverStaysOnSame() {
        typealias L = ShortDramaFeedLogic
        let a = UUID(), b = UUID()
        // 有真新条目：优先切新条目（异源新条目最优先）。
        XCTAssertEqual(
            L.refreshOutcome(oldIDs: ["1", "2"],
                             newIDs: ["1", "2", "3", "4"],
                             newSourceIDs: [a, a, a, b],
                             currentID: "1", currentSourceID: a,
                             isSeriesMode: false, hasError: false),
            .switchTo(index: 3, isNewSupply: true))
        // 供给完全没变（确定性首批同序）：轮换到另一部，
        // 不停同一剧；isNewSupply=false 供调用方明示。
        XCTAssertEqual(
            L.refreshOutcome(oldIDs: ["1", "2", "3"],
                             newIDs: ["1", "2", "3"],
                             newSourceIDs: [a, a, a],
                             currentID: "1", currentSourceID: a,
                             isSeriesMode: false, hasError: false),
            .switchTo(index: 1, isNewSupply: false))
        // 当前条失败且无新条目：优先异源脱困。
        XCTAssertEqual(
            L.refreshOutcome(oldIDs: ["1", "2", "3"],
                             newIDs: ["1", "2", "3"],
                             newSourceIDs: [a, a, b],
                             currentID: "1", currentSourceID: a,
                             isSeriesMode: false, hasError: true),
            .switchTo(index: 2, isNewSupply: false))
        // 当前剧不在新页：从新页首条开始。
        XCTAssertEqual(
            L.refreshOutcome(oldIDs: ["1"],
                             newIDs: ["9", "8"],
                             newSourceIDs: [a, a],
                             currentID: "1", currentSourceID: a,
                             isSeriesMode: false, hasError: false),
            .switchTo(index: 0, isNewSupply: true))
    }

    func testRefreshOutcomeKeepCasesGiveFeedback() {
        typealias L = ShortDramaFeedLogic
        let a = UUID()
        // 新页只有当前剧：停原地走「已是最新」反馈分支。
        XCTAssertEqual(
            L.refreshOutcome(oldIDs: ["1"],
                             newIDs: ["1"],
                             newSourceIDs: [a],
                             currentID: "1", currentSourceID: a,
                             isSeriesMode: false, hasError: false),
            .keepCurrentLatest)
        // 剧集模式正常播放：不甩出锁定剧集，后台换供给
        // 并明示；有无新条目如实区分。
        XCTAssertEqual(
            L.refreshOutcome(oldIDs: ["1", "2"],
                             newIDs: ["1", "2", "3"],
                             newSourceIDs: [a, a, a],
                             currentID: "1", currentSourceID: a,
                             isSeriesMode: true, hasError: false),
            .keepSeriesCurrent(hasNewSupply: true))
        XCTAssertEqual(
            L.refreshOutcome(oldIDs: ["1", "2"],
                             newIDs: ["1", "2"],
                             newSourceIDs: [a, a],
                             currentID: "1", currentSourceID: a,
                             isSeriesMode: true, hasError: false),
            .keepSeriesCurrent(hasNewSupply: false))
        // 剧集模式当前集已失败：刷新换条脱困，不保留锁定。
        XCTAssertEqual(
            L.refreshOutcome(oldIDs: ["1", "2"],
                             newIDs: ["1", "2"],
                             newSourceIDs: [a, a],
                             currentID: "1", currentSourceID: a,
                             isSeriesMode: true, hasError: true),
            .switchTo(index: 1, isNewSupply: false))
    }

    func testResumePlacementRejectsTotalEpisodeCountTitles() {
        typealias L = ShortDramaFeedLogic
        // 总集数文案不是当前集：不能续到最后一集（S6）。
        for title in ["全47集", "更新至47集", "共47集", "HD1080"] {
            XCTAssertEqual(
                L.resumePlacement(episodeTitle: title,
                                  positionSeconds: 30,
                                  totalEpisodes: 47),
                .init(episodeIndex: 0, resumeSeconds: 0),
                "\(title) 不应解析成集号")
        }
        // 真集号仍认：季号不抢先，裸集号/EP 形态保留。
        XCTAssertEqual(
            L.resumePlacement(episodeTitle: "第1季第47集",
                              positionSeconds: 30, totalEpisodes: 47),
            .init(episodeIndex: 46, resumeSeconds: 30))
        XCTAssertEqual(
            ShortDramaFormPolicy.watchedEpisodeIndex(
                episodeTitle: "47集"), 46)
        XCTAssertEqual(
            ShortDramaFormPolicy.watchedEpisodeIndex(
                episodeTitle: "EP47"), 46)
    }

    func testHistoryEpisodeTitleFallsBackToEpisodeIndex() {
        typealias L = ShortDramaFeedLogic
        // 推荐模式 episode 为 nil 时按集号合成，保证历史写回。
        XCTAssertEqual(
            L.historyEpisodeTitle(episodeTitle: nil, episodeIndex: 0),
            "第1集")
        XCTAssertEqual(
            L.historyEpisodeTitle(episodeTitle: "  ", episodeIndex: 46),
            "第47集")
        XCTAssertEqual(
            L.historyEpisodeTitle(episodeTitle: "第12集", episodeIndex: 0),
            "第12集")
        // 总集数文案不写进历史，按当前集号合成。
        XCTAssertEqual(
            L.historyEpisodeTitle(episodeTitle: "全47集", episodeIndex: 0),
            "第1集")
    }
}

/// B1 模型行为测：同源连败自动换异源/拉下一批、重试有界。
/// 解析恒抛错，不触碰真实引擎拉流。
@MainActor
final class ShortDramaSupplyEscapeModelTests: XCTestCase {

    private final class PagedFailingProvider: ShortDramaFeedProviding {
        private(set) var resolvedIDs: [String] = []
        private(set) var loadCursors: [String?] = []
        let pages: [String?: [ShortDramaFeedItem]]
        let nextCursors: [String?: String?]

        init(pages: [String?: [ShortDramaFeedItem]],
             nextCursors: [String?: String?] = [:]) {
            self.pages = pages
            self.nextCursors = nextCursors
        }

        func loadFeed(cursor: String?) async throws -> ShortDramaFeedPage {
            loadCursors.append(cursor)
            return ShortDramaFeedPage(
                items: pages[cursor] ?? [],
                nextCursor: nextCursors[cursor] ?? nil)
        }

        func resolvePlayable(_ item: ShortDramaFeedItem) async throws
            -> PlayResult {
            resolvedIDs.append(item.id)
            throw EngineError.network("synthetic")
        }
    }

    private func items(prefix: String, count: Int,
                       source: SourceConfig) -> [ShortDramaFeedItem] {
        (0..<count).map { index in
            ShortDramaFeedItem(
                id: "\(prefix)-\(index)", source: source,
                item: MediaItem(id: "\(prefix)-\(index)",
                                title: "合成剧\(prefix)\(index)"),
                episode: PlayEpisode(id: "ep-\(prefix)-\(index)",
                                     title: "第1集", urlHint: "preview"))
        }
    }

    private func makeModel(provider: ShortDramaFeedProviding)
        -> ShortDramaFeedModel {
        ShortDramaFeedModel(
            provider: provider,
            actions: ShortDramaActions(
                isFavorite: { _ in false },
                toggleFavorite: { _ in true },
                openPosterPicker: nil, importSource: nil,
                recordProgress: { _, _, _ in }))
    }

    private func waitForError(_ model: ShortDramaFeedModel) async {
        for _ in 0..<100 where model.itemError == nil {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func testSameSourceStreakEscapesToDifferentSource() async {
        let sourceA = SourceConfig(name: "合成源A", kind: .httpCms,
                                   api: "a.example.invalid")
        let sourceB = SourceConfig(name: "合成源B", kind: .httpCms,
                                   api: "b.example.invalid")
        let provider = PagedFailingProvider(pages: [
            nil: items(prefix: "a", count: 6, source: sourceA)
                + items(prefix: "b", count: 6, source: sourceB),
        ])
        let model = makeModel(provider: provider)
        model.startIfNeeded()
        await waitForError(model)
        // 前 3 条同源连败后直接换异源，不逐条跳完同源 6 条。
        XCTAssertEqual(Array(provider.resolvedIDs.prefix(4)),
                       ["a-0", "a-1", "a-2", "b-0"])
        XCTAssertNotNil(model.itemError)
    }

    func testSameSourceStreakLoadsNextBatchForDifferentSource() async {
        let sourceA = SourceConfig(name: "合成源A", kind: .httpCms,
                                   api: "a.example.invalid")
        let sourceB = SourceConfig(name: "合成源B", kind: .httpCms,
                                   api: "b.example.invalid")
        let provider = PagedFailingProvider(
            pages: [
                nil: items(prefix: "a", count: 3, source: sourceA),
                "next": items(prefix: "b", count: 3, source: sourceB),
            ],
            nextCursors: [nil: "next"])
        let model = makeModel(provider: provider)
        model.startIfNeeded()
        await waitForError(model)
        // 首批全同源连败：自动拉下一批并换到异源条目。
        XCTAssertTrue(provider.loadCursors.contains("next"))
        XCTAssertTrue(provider.resolvedIDs.contains("b-0"))
    }

    func testManualRetryStopsAfterBound() async {
        let source = SourceConfig(name: "合成源", kind: .httpCms,
                                  api: "example.invalid")
        let provider = PagedFailingProvider(pages: [
            nil: items(prefix: "a", count: 1, source: source),
        ])
        let model = makeModel(provider: provider)
        model.startIfNeeded()
        await waitForError(model)
        XCTAssertEqual(provider.resolvedIDs.count, 1)
        for _ in 0..<ShortDramaFeedLogic.maxManualRetriesPerItem {
            model.retryCurrent()
            await waitForError(model)
        }
        let callsAfterRetries = provider.resolvedIDs.count
        XCTAssertEqual(
            callsAfterRetries,
            1 + ShortDramaFeedLogic.maxManualRetriesPerItem)
        // 超上限再点重试：不再原地重解析，停明确错误文案。
        model.retryCurrent()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(provider.resolvedIDs.count, callsAfterRetries)
        XCTAssertNotNil(model.itemError)
    }

    // MARK: 剧集模式末集失败脱困（Blind Press 复按 B1）

    func testSeriesSkipActionLogic() {
        typealias L = ShortDramaFeedLogic
        // 全 2 集：第 2 集（末集）失败跳过必须脱困。
        XCTAssertEqual(
            L.seriesSkipAction(episodeIndex: 1, totalEpisodes: 2,
                               hasError: true), .escapeToSupply)
        // 末集正常播放跳过/上滑仍只提示（锁定行为）。
        XCTAssertEqual(
            L.seriesSkipAction(episodeIndex: 1, totalEpisodes: 2,
                               hasError: false), .alreadyLatest)
        // 非末集失败照常切下一集。
        XCTAssertEqual(
            L.seriesSkipAction(episodeIndex: 0, totalEpisodes: 2,
                               hasError: true), .nextEpisode)
        // 总集数未知先切集，集表确认无下一集后再脱困。
        XCTAssertEqual(
            L.seriesSkipAction(episodeIndex: 5, totalEpisodes: nil,
                               hasError: true), .nextEpisode)
        XCTAssertFalse(L.shouldEscapeSeriesOnFailure(
            seriesFailureStreak: 1))
        XCTAssertTrue(L.shouldEscapeSeriesOnFailure(
            seriesFailureStreak: 2))
    }

    /// 解析延迟供给：给测试在首集失败前进入剧集模式的窗口，
    /// 集表全 2 集，复现复按「全 2 集连败到末集卡死」。
    private final class DelayedSeriesProvider: ShortDramaFeedProviding {
        private(set) var resolvedIDs: [String] = []
        let feedItems: [ShortDramaFeedItem]
        init(feedItems: [ShortDramaFeedItem]) {
            self.feedItems = feedItems
        }
        func loadFeed(cursor: String?) async throws
            -> ShortDramaFeedPage {
            ShortDramaFeedPage(items: feedItems, nextCursor: nil)
        }
        func resolvePlayable(_ item: ShortDramaFeedItem) async throws
            -> PlayResult {
            resolvedIDs.append("\(item.id)#\(item.episodeIndex)")
            try? await Task.sleep(nanoseconds: 150_000_000)
            throw EngineError.network("synthetic")
        }
        func episodes(for item: ShortDramaFeedItem) async throws
            -> [ShortDramaFeedEpisodeRef] {
            (0..<2).map { index in
                ShortDramaFeedEpisodeRef(
                    index: index,
                    episode: PlayEpisode(
                        id: "ep-\(item.id)-\(index)",
                        title: "第\(index + 1)集", urlHint: "preview"),
                    lineName: "合成线路")
            }
        }
    }

    func testSeriesTwoEpisodeStreakEscapesToDifferentSource() async {
        let sourceA = SourceConfig(name: "合成源A", kind: .httpCms,
                                   api: "a.example.invalid")
        let sourceB = SourceConfig(name: "合成源B", kind: .httpCms,
                                   api: "b.example.invalid")
        var feed = items(prefix: "a", count: 1, source: sourceA)
        feed[0].totalEpisodes = 2
        feed += items(prefix: "b", count: 2, source: sourceB)
        let provider = DelayedSeriesProvider(feedItems: feed)
        let model = makeModel(provider: provider)
        model.startIfNeeded()
        for _ in 0..<100 where model.currentItem == nil {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        // 首集解析完成前进入剧集模式（等同静默锁定）。
        model.enterSeriesMode(trigger: .dwell)
        await waitForError(model)
        XCTAssertTrue(model.isSeriesMode)
        XCTAssertEqual(model.currentItem?.episodeIndex, 0)
        // 跳过第 1 集到末集，末集再失败连败 2 自动脱困：
        // 退出剧集模式并换到异源条目，不卡死在末集错误卡。
        model.skipCurrent()
        for _ in 0..<100 where model.isSeriesMode {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(model.isSeriesMode)
        XCTAssertTrue(provider.resolvedIDs.contains("a-0#1"))
        XCTAssertTrue(provider.resolvedIDs.contains("b-0#0"))
    }

    func testDetailEpisodeCardNumberDedup() {
        typealias P = DetailEpisodeCardPolicy
        XCTAssertNil(P.gridSubtitle(title: "第1集", number: 1))
        XCTAssertNil(P.gridSubtitle(title: "第 2 集", number: 2))
        XCTAssertNil(P.gridSubtitle(title: "EP3", number: 3))
        XCTAssertNil(P.gridSubtitle(title: "04", number: 4))
        XCTAssertEqual(P.gridSubtitle(title: "大结局", number: 5),
                       "大结局")
        XCTAssertFalse(P.showsPosterNumberBadge(
            title: "第1集", number: 1))
        XCTAssertTrue(P.showsPosterNumberBadge(
            title: "大结局", number: 5))
        // 集号与位置不一致时不误判为重复（标题保留）。
        XCTAssertEqual(P.gridSubtitle(title: "第9集", number: 1),
                       "第9集")
    }
}
