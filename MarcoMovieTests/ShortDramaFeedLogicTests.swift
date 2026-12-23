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
