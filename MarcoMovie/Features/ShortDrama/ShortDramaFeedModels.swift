import Foundation

// MARK: - 短剧 Feed 数据契约（线 C 视图层 / 线 A 数据层之间的接口）
//
// 设计约束（与 AGENTS.md / docs/subsystems/播放.md 一致）：
// - 纯本地、不打包任何内容源；供给完全由注入的 provider 决定，
//   本文件不认识任何具体源站、分类名或插件格式。
// - 一条 Feed 项 = 「一部剧的某一集」的可播单元。推荐模式上下滑
//   切不同短剧；停留达阈值自动锁定当前剧集进入剧集模式，上下滑
//   改为同剧上一集/下一集，退出后恢复推荐流位置（见下方状态机）。
// - PlayResult（可能含 ticket / 直链 / cookie 请求头）只在内存里
//   短暂缓存，绝不落盘、绝不进日志；本层所有日志只记计数与下标。

/// 一条短剧 Feed 项。
struct ShortDramaFeedItem: Identifiable, Equatable {
    /// Feed 内稳定唯一 id。建议线 A 用 "\(source.id)|\(item.id)|\(episode.id)"
    /// 拼装；同一集在分页刷新后 id 不变，视图层据此去重与保留位置。
    let id: String
    /// 所属源（收藏 / 历史 / 选集都以它为准）。
    let source: SourceConfig
    /// 剧目信息（标题 / 海报 / 简介复用现有 MediaItem）。
    let item: MediaItem
    /// 当前集（0 基下标）。episode 为 nil 表示供给层只给了剧目，
    /// 视图层会先经 provider.episodes(for:) 取集表再播第一集/续播集。
    var episodeIndex: Int
    var episode: PlayEpisode?
    /// 当前集所属线路名（详情竞速/失败记忆按线路隔离，须透传）。
    var lineName: String?
    /// 全剧集数（未知为 nil，UI 只显示「第 N 集」不编造总数）。
    var totalEpisodes: Int?
    /// 续播点（秒）。0 = 从头播；供给层可填历史进度，
    /// 视图层也会在切走/暂停时把进度写回历史。
    var resumeSeconds: Double

    init(id: String,
         source: SourceConfig,
         item: MediaItem,
         episodeIndex: Int = 0,
         episode: PlayEpisode? = nil,
         lineName: String? = nil,
         totalEpisodes: Int? = nil,
         resumeSeconds: Double = 0) {
        self.id = id
        self.source = source
        self.item = item
        self.episodeIndex = max(episodeIndex, 0)
        self.episode = episode
        self.lineName = lineName
        self.totalEpisodes = totalEpisodes
        self.resumeSeconds = resumeSeconds.isFinite ? max(resumeSeconds, 0) : 0
    }

    /// 「第 3 集 / 共 80 集」；总数未知时只报当前集。
    var episodeLabel: String {
        if let totalEpisodes, totalEpisodes > 0 {
            return "第 \(episodeIndex + 1) 集 · 共 \(totalEpisodes) 集"
        }
        return "第 \(episodeIndex + 1) 集"
    }
}

/// 选集抽屉里的一集（同剧同线路的集表项）。
struct ShortDramaFeedEpisodeRef: Identifiable, Equatable {
    /// 0 基集下标（与 ShortDramaFeedItem.episodeIndex 同口径）。
    let index: Int
    let episode: PlayEpisode
    let lineName: String?
    var id: String { "\(index)|\(episode.id)" }
}

/// 一集的已播进度（本会话内，选集格「已播 0:24 / 已看」
/// 标记用）：位置与播放器进度同源保存，切集后不丢；
/// 只含秒数，不含直链/凭据。
struct ShortDramaEpisodeProgress: Equatable {
    var positionSeconds: Double
    var durationSeconds: Double

    /// 看至九成即已看（与切走记已看同口径）。
    var isNearEnd: Bool {
        durationSeconds.isFinite && durationSeconds > 0
            && positionSeconds.isFinite
            && positionSeconds / durationSeconds >= 0.9
    }
}

/// 一页 Feed。nextCursor 为 nil 表示没有更多（视图层不再预取分页）。
struct ShortDramaFeedPage: Equatable {
    var items: [ShortDramaFeedItem]
    var nextCursor: String?

    init(items: [ShortDramaFeedItem], nextCursor: String? = nil) {
        self.items = items
        self.nextCursor = nextCursor
    }
}

/// 短剧供给协议：线 A 实现，线 C 只消费。
///
/// 线程约定：三个方法都可从任意队列被调用，实现内部自行切回
/// 所需队列；视图层在 MainActor 上 await 结果。抛出的错误只会
/// 以人话文案展示（error.localizedDescription），实现方不要把
/// ticket / 直链 / cookie 拼进错误文案。
protocol ShortDramaFeedProviding: AnyObject {
    /// 拉一页 Feed。cursor 为 nil = 第一页（首开/下拉刷新）。
    /// 无供给（没导入源 / 源里没有短剧）返回空 items，不要抛错：
    /// 空态与失败态在 UI 上是两种引导。
    func loadFeed(cursor: String?) async throws -> ShortDramaFeedPage

    /// 把一条 Feed 项解析成可播结果（走现有源引擎 play()，
    /// 网盘线自然吃多连接加速；不要在这里新造播放器或服务端解析）。
    /// item.episode 为 nil 时实现方应先取详情选集再解析。
    func resolvePlayable(_ item: ShortDramaFeedItem) async throws -> PlayResult

    /// 同剧集表（选集抽屉用）。默认实现走源引擎 detail()，
    /// 见 ShortDramaEngineResolver；供给层有更便宜的集表可覆盖。
    func episodes(for item: ShortDramaFeedItem) async throws -> [ShortDramaFeedEpisodeRef]
}

extension ShortDramaFeedProviding {
    func episodes(for item: ShortDramaFeedItem) async throws -> [ShortDramaFeedEpisodeRef] {
        try await ShortDramaEngineResolver.episodes(for: item)
    }
}

/// 视图层对外部的动作注入（收藏 / 海报选片 / 导入源 / 写历史）。
/// 默认值接现有 AppStore。短剧不跳影视海报详情页：剧集信息与
/// 选集都在 Feed 内以信息浮层 + 底部选集面板呈现（2026-12-23
/// 用户纠正：要增加的是海报选片入口，不是去掉它）。
struct ShortDramaActions {
    var isFavorite: (ShortDramaFeedItem) -> Bool
    /// 返回切换后的收藏状态。
    var toggleFavorite: (ShortDramaFeedItem) -> Bool
    /// 海报选片入口（顶栏网格按钮）。非 nil 时由外部（线 A 海报
    /// 选片页）负责呈现，视图层把「点选某剧」回调交给它：外部
    /// 在选片页关闭时调用该回调，Feed 随即进入该剧剧集模式播放；
    /// 未选片直接关闭则不要调用。nil = 视图层用已加载条目海报
    /// 网格兜底呈现，主线整合时注入线 A 页面替换即可。
    var openPosterPicker: ((@escaping (ShortDramaFeedItem) -> Void) -> Void)?
    /// 空态「导入源」引导。nil = 只展示文案（整合时务必接上）。
    var importSource: (() -> Void)?
    /// 进度写回（切条/暂停/离页时调用），供详情续播与「接着看」。
    var recordProgress: (ShortDramaFeedItem, Double, Double) -> Void

    static var live: ShortDramaActions {
        ShortDramaActions(
            isFavorite: { feedItem in
                AppStore.shared.isFavorite(item: feedItem.item,
                                           sourceId: feedItem.source.id)
            },
            toggleFavorite: { feedItem in
                AppStore.shared.toggleFavorite(item: feedItem.item,
                                               source: feedItem.source)
            },
            openPosterPicker: nil,
            importSource: nil,
            recordProgress: { feedItem, position, duration in
                // 推荐模式条目 episode 常为 nil（解析在供给层
                // 内部选集）：不能因此丢弃进度写回，否则旧
                // 历史永不覆盖、重进总续到旧集（S6）。集名按
                // 当前集号合成，episode 本体可空。
                AppStore.shared.recordHistory(
                    item: feedItem.item,
                    source: feedItem.source,
                    episodeTitle: ShortDramaFeedLogic
                        .historyEpisodeTitle(
                            episodeTitle: feedItem.episode?.title,
                            episodeIndex: feedItem.episodeIndex),
                    episode: feedItem.episode,
                    lineName: feedItem.lineName,
                    positionSeconds: position,
                    durationSeconds: duration,
                    playbackMode: .shortDrama)
            })
    }
}

// MARK: - 纯逻辑（单测覆盖：切条 / 预取 / 失败跳过 / 进度 / 画幅）

enum ShortDramaFeedLogic {

    // MARK: 切条

    /// 手势方向（translationY < 0 = 上滑，> 0 = 下滑）：+1 = 上滑（下一条/下一集），-1 = 下滑（上一条/
    /// 上一集），0 = 未越阈值回弹。推荐与剧集模式共用同一判定，
    /// 保证两种模式手感一致、一次手势最多切一格。
    static func swipeDirection(translationY: Double,
                               predictedTranslationY: Double,
                               pageHeight: Double) -> Int {
        guard pageHeight > 0 else { return 0 }
        let threshold = pageHeight * 0.18
        let effective = abs(predictedTranslationY) > abs(translationY)
            ? predictedTranslationY : translationY
        if effective <= -threshold { return 1 }
        if effective >= threshold { return -1 }
        return 0
    }

    /// 拖拽结束时落到哪一条：位移或预测位移越过阈值才切，
    /// 一次手势最多切一条（短剧流不连跳，避免误滑连丢好几集）。
    static func targetIndex(current: Int,
                            count: Int,
                            translationY: Double,
                            predictedTranslationY: Double,
                            pageHeight: Double) -> Int {
        guard count > 0, pageHeight > 0 else { return 0 }
        let clampedCurrent = min(max(current, 0), count - 1)
        let direction = swipeDirection(
            translationY: translationY,
            predictedTranslationY: predictedTranslationY,
            pageHeight: pageHeight)
        return min(max(clampedCurrent + direction, 0), count - 1)
    }

    // MARK: 整屏翻页 / 通栏两段 / 评分 / 静默锁定

    /// 松手后是否整屏滑完翻页（当前页滑走、邻页滑入，
    /// 红果式整屏滑动）：目标存在才滑完；到头（首条/末条/
    /// 首集/最新集）回弹并由 handleSwipe 提示。总集数未知
    /// 时放行滑完，集表判定没有下一集再提示。
    static func shouldCompletePageTurn(
        direction: Int, isSeriesMode: Bool,
        currentIndex: Int, itemCount: Int,
        episodeIndex: Int, totalEpisodes: Int?) -> Bool {
        guard direction != 0 else { return false }
        if isSeriesMode {
            if direction < 0 { return episodeIndex > 0 }
            guard let totalEpisodes, totalEpisodes > 0 else { return true }
            return episodeIndex + 1 < totalEpisodes
        }
        let target = currentIndex + direction
        return target >= 0 && target < itemCount
    }

    /// 整屏翻页终点偏移：上滑（direction +1）当前页滑到
    /// -pageHeight，邻页正好滑入占满；下滑反之。
    static func pageTurnEndOffset(direction: Int,
                                  pageHeight: Double) -> Double {
        -Double(direction) * max(pageHeight, 0)
    }

    /// 底部通栏点按处置（2026-12-23 真机反馈）：未锁定时
    /// 第一次点只静默进入剧集模式（等同加载新页面，左上
    /// 返回钮出现），已锁定时再点才打开选集面板。
    enum WatchFullBarAction: Equatable {
        case enterSeriesMode
        case openEpisodePanel
    }

    static func watchFullBarAction(isSeriesMode: Bool)
        -> WatchFullBarAction {
        isSeriesMode ? .openEpisodePanel : .enterSeriesMode
    }

    /// 顶栏左上按钮处置（2026-12-23 21:50 用户澄清）：
    /// 未锁定是切源钮；剧集模式等同加载了一个新页面，
    /// 左上角换成返回钮，点它退出剧集模式。右上角不放
    /// 返回钮，第二行不放来源名下拉（与切源重复）。
    enum TopBarLeadingAction: Equatable {
        case sourcePicker
        case exitSeriesMode
    }

    static func topBarLeadingAction(isSeriesMode: Bool)
        -> TopBarLeadingAction {
        isSeriesMode ? .exitSeriesMode : .sourcePicker
    }

    /// 剧名旁评分文案：只显示数据源真实评分（一位小数），
    /// 无评分返回 nil 不显示、不伪造。
    static func ratingText(rating: Double?) -> String? {
        MediaItem.validRating(rating).map {
            String(format: "%.1f", $0)
        }
    }

    /// 下一条可播下标（跳过已失败项）；没有返回 nil。
    static func nextPlayableIndex(after current: Int,
                                  count: Int,
                                  failed: Set<Int>) -> Int? {
        guard count > 0 else { return nil }
        var index = current + 1
        while index < count {
            if !failed.contains(index) { return index }
            index += 1
        }
        return nil
    }

    /// 上一条可播下标（跳过已失败项）；没有返回 nil。
    static func previousPlayableIndex(before current: Int,
                                      count: Int,
                                      failed: Set<Int>) -> Int? {
        guard count > 0 else { return nil }
        var index = current - 1
        while index >= 0 {
            if !failed.contains(index) { return index }
            index -= 1
        }
        return nil
    }

    // MARK: 来源优先级与筛选

    /// 来源筛选：全部 / 只看插件源 / 只看某个源。
    enum SourceFilter: Equatable {
        case all
        case pluginOnly
        case source(UUID)

        func matches(_ item: ShortDramaFeedItem) -> Bool {
            switch self {
            case .all: return true
            case .pluginOnly: return item.source.kind == .hgPlugin
            case .source(let id): return item.source.id == id
            }
        }
    }

    static func filtered(_ items: [ShortDramaFeedItem],
                         by filter: SourceFilter) -> [ShortDramaFeedItem] {
        items.filter { filter.matches($0) }
    }

    /// 插件源优先排前（用户 2026-12-23 预期：装了短剧插件源，
    /// Feed 应以它为主），普通源作补充按 3:1 交织，避免普通源
    /// 被压到永远刷不到；组内保持供给层原序（确定性）。
    /// 来源层级：专用短剧插件源（名称含短剧/黄果/红果）最优先，
    /// 其余插件源次之，普通源补充。装了多个插件源时不能让
    /// 采集类插件抢专用短剧插件的首屏（2026-12-23 实测）。
    static func sourceTier(_ source: SourceConfig) -> Int {
        guard source.kind == .hgPlugin else { return 2 }
        let dedicated = ["短剧", "黄果", "红果"].contains {
            source.name.contains($0)
        }
        return dedicated ? 0 : 1
    }

    static func pluginFirst(_ items: [ShortDramaFeedItem]) -> [ShortDramaFeedItem] {
        let bestTier = items.map { sourceTier($0.source) }.min() ?? 2
        guard bestTier < 2 else { return items }
        let plugin = items.filter { sourceTier($0.source) == bestTier }
        let ordinary = items.filter { sourceTier($0.source) != bestTier }
        var result: [ShortDramaFeedItem] = []
        var pi = 0, oi = 0
        while pi < plugin.count || oi < ordinary.count {
            for _ in 0..<3 where pi < plugin.count {
                result.append(plugin[pi]); pi += 1
            }
            if oi < ordinary.count {
                result.append(ordinary[oi]); oi += 1
            }
            if pi >= plugin.count {
                if oi < ordinary.count {
                    result.append(contentsOf: ordinary[oi...])
                }
                break
            }
        }
        return result
    }

    /// 分页合并去重：保留已有顺序，只追加新 id；返回合并结果与新增数。
    static func merged(existing: [ShortDramaFeedItem],
                       page: [ShortDramaFeedItem]) -> (items: [ShortDramaFeedItem], added: Int) {
        var seen = Set(existing.map { $0.id })
        var result = existing
        var added = 0
        for item in page where !seen.contains(item.id) {
            seen.insert(item.id)
            result.append(item)
            added += 1
        }
        return (result, added)
    }

    // MARK: 预取

    /// 需要预解析的下标：只预下一条（与详情纪律一致，备选只预解析、
    /// 不预拉媒体流，不抢当前集带宽/网盘加速会话）。
    /// 已失败/已缓存的下标不重复预取。
    static func prefetchIndices(current: Int,
                                count: Int,
                                failed: Set<Int>,
                                cached: Set<Int>) -> [Int] {
        guard let next = nextPlayableIndex(after: current, count: count, failed: failed),
              !cached.contains(next) else { return [] }
        return [next]
    }

    /// 是否该拉下一页：滑到倒数第二条且还有 cursor 时提前补页，
    /// 避免滑到底才等网络。
    static func shouldLoadMore(current: Int, count: Int, hasCursor: Bool) -> Bool {
        hasCursor && count > 0 && current >= count - 2
    }

    // MARK: 续播定位 / 首批空页 / 失败跳过

    /// 历史续播定位：集号与秒数必须来自同一集。历史集名解析
    /// 不出、或集号已超出已知总集数时回首集且秒数归零，禁止
    /// 「第 1 集 + 历史集秒数」的错位 seek（UX-01）。
    struct ResumePlacement: Equatable {
        var episodeIndex: Int
        var resumeSeconds: Double
    }

    static func resumePlacement(episodeTitle: String?,
                                positionSeconds: Double?,
                                totalEpisodes: Int?) -> ResumePlacement {
        guard let index = ShortDramaFormPolicy.watchedEpisodeIndex(
            episodeTitle: episodeTitle) else {
            return ResumePlacement(episodeIndex: 0, resumeSeconds: 0)
        }
        if let totalEpisodes, totalEpisodes > 0, index >= totalEpisodes {
            return ResumePlacement(episodeIndex: 0, resumeSeconds: 0)
        }
        let seconds = positionSeconds.flatMap {
            $0.isFinite ? max($0, 0) : nil
        } ?? 0
        return ResumePlacement(episodeIndex: index,
                               resumeSeconds: seconds)
    }

    /// 首批/刷新空页处置（A03）：空页且还有 cursor 时自动续拉
    /// 后续批次；续拉耗尽后已有内容保留旧 Feed，只有本无内容
    /// 才进空态。fetchAttempts 上限防供给层 cursor 不推进时
    /// 无限循环（慢源后补会合法地同 cursor 返回一次，故不用
    /// 「cursor 见过即停」）。
    enum EmptyFirstPageAction: Equatable {
        case usePage
        case fetchNext(cursor: String)
        case preserveExisting
        case showEmpty
    }

    static func emptyFirstPageAction(itemCount: Int,
                                     nextCursor: String?,
                                     hasExistingItems: Bool,
                                     fetchAttempts: Int,
                                     maxFetchAttempts: Int = 32)
        -> EmptyFirstPageAction {
        if itemCount > 0 { return .usePage }
        if let nextCursor, fetchAttempts < maxFetchAttempts {
            return .fetchNext(cursor: nextCursor)
        }
        return hasExistingItems ? .preserveExisting : .showEmpty
    }

    /// 连续自动跳过计数事件（A02）：解析成功不算播通、不清零；
    /// 首帧确认或用户手动切条才清零；每次自动跳过加一。否则
    /// 「解析成功+播放失败」会把计数永远打回 0→1，连跳整页。
    enum AutoSkipEvent: Equatable {
        case resolved
        case firstFrame
        case manualNavigation
        case autoSkipped
    }

    static func consecutiveAutoSkips(after event: AutoSkipEvent,
                                     current: Int) -> Int {
        switch event {
        case .resolved:
            return max(current, 0)
        case .firstFrame, .manualNavigation:
            return 0
        case .autoSkipped:
            return max(current, 0) + 1
        }
    }

    enum FailureAction: Equatable {
        /// 自动跳到该下标，并给用户一句已跳过的提示。
        case autoSkip(to: Int)
        /// 停在当前条展示错误卡（重试 / 手动跳过）。
        case stayWithError
    }

    /// 单条失败后的处置：有下一条可播且连续自动跳过未超上限才自动跳，
    /// 防止整页供给全坏时无限连跳把用户甩到页尾还看不到原因。
    /// 用户手动滑回已失败条时 chain 已清零，但调用方须传 manual=true
    /// 停在错误卡上给重试机会，不再自动跳走。
    static func failureAction(current: Int,
                              count: Int,
                              failed: Set<Int>,
                              consecutiveAutoSkips: Int,
                              manual: Bool,
                              maxConsecutiveAutoSkips: Int = 8) -> FailureAction {
        if manual { return .stayWithError }
        guard consecutiveAutoSkips < maxConsecutiveAutoSkips,
              let next = nextPlayableIndex(after: current, count: count, failed: failed)
        else { return .stayWithError }
        return .autoSkip(to: next)
    }

    // MARK: 整批供给失败换源（B1）

    /// 同源连续失败达到该阈值即判定「这一批源播不了」，
    /// 不再逐条往下跳同源坏条目（Blind Press 实按：同源连
    /// 续 5 条全失败，手动跳过也只是落到下一条同源坏条目）。
    static let supplyEscapeThreshold = 3
    /// 一轮连败里最多自动拉几批新供给找异源条目，防 cursor
    /// 不推进/每批同源时无限召回。
    static let maxSupplyEscapeBatchAttempts = 2

    enum SupplyEscapeAction: Equatable {
        /// 跳到已加载的异源未失败条目（先向前找，再回绕）。
        case jumpToDifferentSource(Int)
        /// 已加载条目里没有异源可播项：拉下一批召回再找。
        case loadNextBatch
        /// 未达阈值/已达自动跳过上限/无异源且无下一批：
        /// 走原 failureAction（自动跳过或停错误卡）。
        case none
    }

    /// 同源连败换供给判定。仍受连续自动跳过上限 8 约束：
    /// 换供给本身也算一次自动推进，达上限停错误卡不空转。
    static func supplyEscapeAction(
        current: Int,
        sourceIDs: [UUID],
        failed: Set<Int>,
        sameSourceStreak: Int,
        consecutiveAutoSkips: Int,
        hasNextCursor: Bool,
        batchAttempts: Int = 0,
        threshold: Int = supplyEscapeThreshold,
        maxConsecutiveAutoSkips: Int = 8,
        maxBatchAttempts: Int = maxSupplyEscapeBatchAttempts)
        -> SupplyEscapeAction {
        guard sourceIDs.indices.contains(current),
              sameSourceStreak >= threshold,
              consecutiveAutoSkips < maxConsecutiveAutoSkips
        else { return .none }
        let failedSource = sourceIDs[current]
        // 先向前找异源未失败条目，再回绕到前面没试过的异源条目。
        let order = Array((current + 1)..<sourceIDs.count)
            + Array(0..<current)
        if let target = order.first(where: {
            !failed.contains($0) && sourceIDs[$0] != failedSource
        }) {
            return .jumpToDifferentSource(target)
        }
        if hasNextCursor, batchAttempts < maxBatchAttempts {
            return .loadNextBatch
        }
        return .none
    }

    // MARK: 手动重试有界（B1）

    /// 单条手动重试上限：超过后不再原地重解析，改走换供给/
    /// 跳过，避免用户反复点重试每次等约 20 秒回同一张错误卡。
    static let maxManualRetriesPerItem = 2
    /// 重试解析超时（秒）：详情+播放解析串行卡住时到点按
    /// 失败处理，不无限等供给层自身超时。
    static let retryResolveTimeoutSeconds: Double = 5
    /// 重试首帧总期限（秒，含换引擎兜底）：双引擎看门狗
    /// 共用这一期限，不再 12 秒×2 叠加。
    static let retryFirstFrameDeadlineSeconds: Double = 10
    /// 重试单引擎首帧看门狗（秒）。
    static let retryFirstFrameWatchdogSeconds: Double = 6

    enum RetryDecision: Equatable {
        case retry(attempt: Int)
        case giveUpAndEscape
    }

    static func retryDecision(attemptsSoFar: Int) -> RetryDecision {
        let attempts = max(attemptsSoFar, 0)
        guard attempts < maxManualRetriesPerItem else {
            return .giveUpAndEscape
        }
        return .retry(attempt: attempts + 1)
    }

    // MARK: 剧集模式失败脱困（Blind Press 复按 B1）

    /// 剧集模式同剧连续失败达该数即判定这部剧播不了，退出
    /// 剧集模式换供给。复按实证：全 2 集的剧第 1、2 集连败，
    /// 旧逻辑剧集模式不计连败、不换供给，末集跳过只弹
    /// toast，用户卡死只能手动刷新/换频道。
    static let seriesFailureEscapeThreshold = 2

    /// 是否已知末集：总集数已知且当前集是最后一集。
    static func isLastEpisode(episodeIndex: Int,
                              totalEpisodes: Int?) -> Bool {
        guard let totalEpisodes, totalEpisodes > 0 else { return false }
        return episodeIndex >= totalEpisodes - 1
    }

    /// 剧集模式一集失败后是否自动脱困换供给：同剧连败达
    /// 阈值（含连败 2 集正好到末集）才自动换；单集失败仍
    /// 停错误卡给重试/跳过，不擅自把用户甩出剧集模式。
    static func shouldEscapeSeriesOnFailure(
        seriesFailureStreak: Int) -> Bool {
        seriesFailureStreak >= seriesFailureEscapeThreshold
    }

    /// 失败态点「跳过这一集」/上滑的处置：已知末集且当前
    /// 集已失败时跳过必须脱困换供给（永远有反应）；末集
    /// 正常播放时仍只提示已是最新集（锁定行为不变）；
    /// 非末集照常切下一集。总集数未知时返回切集，由集表
    /// 确认无下一集后再脱困。
    enum SeriesSkipAction: Equatable {
        case nextEpisode
        case escapeToSupply
        case alreadyLatest
    }

    static func seriesSkipAction(episodeIndex: Int,
                                 totalEpisodes: Int?,
                                 hasError: Bool) -> SeriesSkipAction {
        guard isLastEpisode(episodeIndex: episodeIndex,
                            totalEpisodes: totalEpisodes)
        else { return .nextEpisode }
        return hasError ? .escapeToSupply : .alreadyLatest
    }

    // MARK: 失败态如实文案（S4）+ 已播进度（Blind Press 复按）

    /// 选集格状态文案：当前集只有真正在播（有首帧且在播）
    /// 才写「播放中」；失败写「播放失败」，加载中/暂停如实
    /// 写，不给假播放状态。positionSeconds 与播放进度同源
    /// （当前集取播放器实时位置、切走的集取模型保存的同一
    /// 位置）：已播到 0:24 后暂停/切走都写「已播 0:24」，
    /// 不能因为 isPlaying=false 就写「未播放」；看至九成
    /// 写「已看」。当前集已选中尝试播放，永不写「未播放」。
    static func episodeStatusText(isCurrent: Bool,
                                  isWatched: Bool,
                                  hasError: Bool,
                                  isPlaying: Bool,
                                  hasFirstFrame: Bool,
                                  isResolving: Bool,
                                  positionSeconds: Double = 0,
                                  durationSeconds: Double = 0) -> String {
        let played = positionSeconds.isFinite && positionSeconds >= 1
        let nearEnd = played && durationSeconds.isFinite
            && durationSeconds > 0
            && positionSeconds / durationSeconds >= 0.9
        if isCurrent {
            if hasError { return "播放失败" }
            if isPlaying, hasFirstFrame { return "播放中" }
            if nearEnd || isWatched { return "已看" }
            if played { return "已播 \(timeLabel(positionSeconds))" }
            if isResolving || !hasFirstFrame { return "加载中" }
            return "已暂停"
        }
        if isWatched || nearEnd { return "已看" }
        if played { return "已播 \(timeLabel(positionSeconds))" }
        return " "
    }

    /// 选集格无障碍后缀（与可见文案同口径）。
    static func episodeAccessibilitySuffix(isCurrent: Bool,
                                           isWatched: Bool,
                                           hasError: Bool,
                                           isPlaying: Bool,
                                           hasFirstFrame: Bool,
                                           isResolving: Bool,
                                           positionSeconds: Double = 0,
                                           durationSeconds: Double = 0)
        -> String {
        let text = episodeStatusText(
            isCurrent: isCurrent, isWatched: isWatched,
            hasError: hasError, isPlaying: isPlaying,
            hasFirstFrame: hasFirstFrame, isResolving: isResolving,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds)
            .trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? "" : "，\(text)"
    }

    /// 合并一集的已播进度（模型保存、选集格展示与播放
    /// 进度同源）：位置以最新一次为准（拖回开头标签跟随
    /// 回退，不留旧秒数冒充当前进度）；时长取已知最大值
    /// （引擎偶发回 0 不冲掉已知的总时长）；非法位置不
    /// 覆盖已有记录。
    static func mergedEpisodeProgress(
        existing: ShortDramaEpisodeProgress?,
        positionSeconds: Double,
        durationSeconds: Double) -> ShortDramaEpisodeProgress? {
        guard positionSeconds.isFinite, positionSeconds >= 0 else {
            return existing
        }
        let duration = durationSeconds.isFinite && durationSeconds > 0
            ? max(durationSeconds, existing?.durationSeconds ?? 0)
            : (existing?.durationSeconds ?? 0)
        return ShortDramaEpisodeProgress(
            positionSeconds: positionSeconds,
            durationSeconds: duration)
    }

    // MARK: 手动刷新换批（Blind Press 复按）

    /// 点刷新后的处置。旧逻辑刷新真召回了首批，但首批源
    /// 序/排序确定性、供给没变时新页与旧页几乎同序，又
    /// keepPosition 跟随当前剧 id、同条在播直接早退且无
    /// 提示——用户看到的就是点刷新停同一剧、像没反应。
    enum RefreshOutcome: Equatable {
        /// 切到新页该下标（保证不是当前剧）；isNewSupply
        /// 表示该条不在旧供给里（真新内容），false 表示
        /// 供给无新条目、轮换到供给内另一部，调用方应
        /// 明示「暂无新剧，已为你换一条」。
        case switchTo(index: Int, isNewSupply: Bool)
        /// 新页只有当前剧一部：停原地但必须给「已是
        /// 最新」反馈，不静默。
        case keepCurrentLatest
        /// 剧集模式正常播放中刷新：不把用户从锁定剧集
        /// 里甩走，供给在后台换新并明示当前剧继续播。
        case keepSeriesCurrent(hasNewSupply: Bool)
    }

    /// 刷新选条：推荐模式优先真新条目（不在旧供给里），
    /// 其次异源条目（当前源整批坏时刷新能脱困），供给
    /// 完全没变也轮换到另一部，绝不停在同一剧装刷新
    /// 成功。剧集模式且当前集正常时保留锁定；当前集已
    /// 失败时刷新按推荐模式换条脱困。当前剧不在新页时
    /// 从新页首条开始。
    static func refreshOutcome(oldIDs: [String],
                               newIDs: [String],
                               newSourceIDs: [UUID],
                               currentID: String?,
                               currentSourceID: UUID?,
                               isSeriesMode: Bool,
                               hasError: Bool) -> RefreshOutcome {
        guard !newIDs.isEmpty else { return .keepCurrentLatest }
        let oldSet = Set(oldIDs)
        guard let currentID, newIDs.contains(currentID) else {
            return .switchTo(index: 0,
                             isNewSupply: !oldSet.contains(newIDs[0]))
        }
        if isSeriesMode, !hasError {
            return .keepSeriesCurrent(
                hasNewSupply: newIDs.contains { !oldSet.contains($0) })
        }
        let candidates = newIDs.indices.filter { newIDs[$0] != currentID }
        guard !candidates.isEmpty else { return .keepCurrentLatest }
        func isNew(_ index: Int) -> Bool {
            !oldSet.contains(newIDs[index])
        }
        func isDifferentSource(_ index: Int) -> Bool {
            guard let currentSourceID,
                  newSourceIDs.indices.contains(index) else { return false }
            return newSourceIDs[index] != currentSourceID
        }
        let tiers: [(Int) -> Bool] = [
            { isNew($0) && isDifferentSource($0) },
            { isNew($0) },
            { isDifferentSource($0) },
            { _ in true },
        ]
        for tier in tiers {
            if let index = candidates.first(where: tier) {
                return .switchTo(index: index, isNewSupply: isNew(index))
            }
        }
        return .keepCurrentLatest
    }

    /// 进度条显隐：失败态或时长未知时不展示 0:00/0:00 假进度。
    static func shouldShowPlaybackProgress(hasError: Bool,
                                           duration: Double) -> Bool {
        !hasError && duration.isFinite && duration > 0
    }

    /// 历史集名：集表未到（推荐模式 episode 为 nil）时按当前
    /// 集号合成「第N集」，保证进度能写回历史；否则旧历史
    /// （如最后一集）永远不被覆盖、每次重进都续到旧集（S6）。
    static func historyEpisodeTitle(episodeTitle: String?,
                                    episodeIndex: Int) -> String {
        if let episodeTitle {
            let trimmed = episodeTitle.trimmingCharacters(
                in: .whitespacesAndNewlines)
            // 总集数文案不是集名，写进历史会被续播误读/拒绝，
            // 按当前集号合成。
            let isTotalCount = !trimmed.contains("第")
                && (trimmed.hasPrefix("全") || trimmed.hasPrefix("共")
                    || trimmed.contains("更新至"))
            if !trimmed.isEmpty, !isTotalCount {
                return episodeTitle
            }
        }
        return "第\(max(episodeIndex, 0) + 1)集"
    }

    // MARK: 播完

    enum EndedAction: Equatable {
        case advance(to: Int)
        /// 已是最后一条：循环重播当前集（Feed 语义，不黑屏停住）。
        case loopCurrent
    }

    static func endedAction(current: Int, count: Int, failed: Set<Int>) -> EndedAction {
        if let next = nextPlayableIndex(after: current, count: count, failed: failed) {
            return .advance(to: next)
        }
        return .loopCurrent
    }

    // MARK: 进度

    /// 进度比例 0...1；时长未知/非法返回 0（进度条不乱跳）。
    static func progressFraction(position: Double, duration: Double) -> Double {
        guard position.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return min(max(position / duration, 0), 1)
    }

    /// 拖进度条比例 -> 目标秒数；不拖到最后一帧（留 0.25s 防 ended 误触）。
    static func seekSeconds(fraction: Double, duration: Double) -> Double {
        guard fraction.isFinite, duration.isFinite, duration > 0 else { return 0 }
        let clamped = min(max(fraction, 0), 1)
        return min(clamped * duration, max(duration - 0.25, 0))
    }

    /// 续播点是否可用：>3s 且未看完（<95%）才续，太靠头/已看完从头播。
    static func resumePosition(saved: Double, duration: Double) -> Double {
        guard saved.isFinite, saved > 3 else { return 0 }
        if duration.isFinite, duration > 0, saved / duration >= 0.95 { return 0 }
        return saved
    }

    static func timeLabel(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let clamped = min(seconds, Double(Int.max / 2))
        let total = Int(clamped.rounded())
        let minutes = total / 60
        let rest = total % 60
        return String(format: "%d:%02d", minutes, rest)
    }

    // MARK: 画幅适配（横屏片不裁切关键画面）

    enum SurfaceFit: Equatable {
        /// 完整装进容器（横屏/方屏片：上下留白 + 海报模糊底衬）。
        case fit
        /// 铺满容器（竖屏片且裁切比例可接受）。
        case fill
    }

    /// 竖屏片只有在铺满裁掉的画面不超过 25% 时才 fill，
    /// 否则 fit 保完整画面；横屏片永远 fit，绝不裁左右关键画面。
    static func surfaceFit(videoWidth: Double,
                           videoHeight: Double,
                           containerWidth: Double,
                           containerHeight: Double) -> SurfaceFit {
        guard videoWidth.isFinite, videoHeight.isFinite,
              containerWidth.isFinite, containerHeight.isFinite,
              videoWidth > 0, videoHeight > 0,
              containerWidth > 0, containerHeight > 0 else { return .fit }
        let videoAspect = videoWidth / videoHeight
        let containerAspect = containerWidth / containerHeight
        guard videoAspect.isFinite, containerAspect.isFinite,
              videoAspect > 0, containerAspect > 0 else { return .fit }
        if videoAspect >= 1 { return .fit }
        // fill 时被裁掉的比例 = 1 - min(aspect比, 1/aspect比)。
        let ratio = videoAspect / containerAspect
        let cropped = 1 - min(ratio, 1 / ratio)
        return cropped <= 0.25 ? .fill : .fit
    }

    /// 播放表面在容器内的尺寸（居中摆放由视图层负责）。
    /// fit = 等比装进容器；fill = 等比铺满容器（超出部分被裁）。
    static func surfaceSize(videoWidth: Double,
                            videoHeight: Double,
                            containerWidth: Double,
                            containerHeight: Double) -> (width: Double, height: Double) {
        let safeCW = containerWidth.isFinite && containerWidth > 0 ? containerWidth : 0
        let safeCH = containerHeight.isFinite && containerHeight > 0 ? containerHeight : 0
        guard videoWidth.isFinite, videoHeight.isFinite,
              videoWidth > 0, videoHeight > 0,
              safeCW > 0, safeCH > 0 else {
            return (safeCW, safeCH)
        }
        let videoAspect = videoWidth / videoHeight
        guard videoAspect.isFinite, videoAspect > 0 else {
            return (safeCW, safeCH)
        }
        switch surfaceFit(videoWidth: videoWidth, videoHeight: videoHeight,
                          containerWidth: safeCW,
                          containerHeight: safeCH) {
        case .fit:
            if safeCW / safeCH > videoAspect {
                return (safeCH * videoAspect, safeCH)
            }
            return (safeCW, safeCW / videoAspect)
        case .fill:
            if safeCW / safeCH > videoAspect {
                return (safeCW, safeCW / videoAspect)
            }
            return (safeCH * videoAspect, safeCH)
        }
    }

    /// Feed 画面布局：完整装框的横版/方版片不能按整屏居中，
    /// 否则顶部留大片空白、画面又被底部标题/通栏/进度压住。
    /// 把画面放进顶栏与底部信息之间的可用区并略偏上；竖屏
    /// fill 片仍铺满整屏。返回尺寸与中心 Y，视图层只负责摆放。
    static func surfaceLayout(videoWidth: Double,
                              videoHeight: Double,
                              containerWidth: Double,
                              containerHeight: Double,
                              safeTop: Double,
                              safeBottom: Double,
                              chromeVisible: Bool)
        -> (width: Double, height: Double, centerY: Double) {
        let safeCW = containerWidth.isFinite && containerWidth > 0 ? containerWidth : 0
        let safeCH = containerHeight.isFinite && containerHeight > 0 ? containerHeight : 0
        let cleanTop = safeTop.isFinite ? safeTop : 0
        let cleanBottom = safeBottom.isFinite ? safeBottom : 0
        let size = surfaceSize(videoWidth: videoWidth,
                               videoHeight: videoHeight,
                               containerWidth: safeCW,
                               containerHeight: safeCH)
        guard safeCW > 0, safeCH > 0 else {
            return (size.width, size.height, safeCH / 2)
        }
        // 铺满型竖屏片保持整屏，不因操作层显隐跳位。
        if size.height >= safeCH - 1 {
            return (size.width, size.height, safeCH / 2)
        }
        let topBoundary = chromeVisible
            ? max(cleanTop, 47) + 92
            : max(cleanTop, 0) + 8
        // 底部预留：TabBar/安全区 + 进度 + 通栏 + 标题信息区。
        // 与 ShortDramaView.bottomChrome 的紧凑尺寸口径一致。
        let bottomBoundary = chromeVisible
            ? safeCH - (max(cleanBottom, 28) + 254)
            : safeCH - max(cleanBottom, 8) - 8
        let regionHeight = max(bottomBoundary - topBoundary, 120)
        // 完整装框片若比可用区还高，等比缩进可用区，
        // 不让标题/通栏遮住画面主体；横版片宽度通常先到顶，
        // 尺寸不变、只上移。
        var width = size.width
        var height = size.height
        if height > regionHeight, height > 0 {
            let scale = regionHeight / height
            width *= scale
            height = regionHeight
        }
        let slack = max(regionHeight - height, 0)
        // 略偏上（0.34）而不是可用区正中：顶部空白更少，
        // 画面与底部信息之间留呼吸感。
        let centerY = topBoundary + slack * 0.34 + height / 2
        return (width, height, centerY)
    }

    // MARK: 双击收藏取舍

    enum DoubleTapAction: Equatable {
        case addFavorite
        /// 已收藏时双击不取消：双击是高频误触手势，取消收藏只走
        /// 右侧心形按钮的明确点按，避免刷剧时把收藏刷没了还不知道。
        case alreadyFavorite
    }

    static func doubleTapAction(isFavorite: Bool) -> DoubleTapAction {
        isFavorite ? .alreadyFavorite : .addFavorite
    }
}

// MARK: - 剧集锁定状态机（推荐 → 锁定 → 切集 → 退出，纯逻辑）
//
// 交互对标竖屏短剧主流做法（只借鉴信息架构，不复制素材/文案/代码）：
// 沉浸 Feed 上下滑刷不同短剧做推荐；在一部剧上停留够久，说明
// 已经看进去，自动进入该剧剧集模式，此后上下滑改为同剧上一集/
// 下一集，播完自动下一集；可随时退出回推荐流原位置继续刷。
//
// 阈值取舍（集中在 Policy 一处可调，单测钉边界）：
// - 连续播放 15 秒：短剧单集多为 1–3 分钟，刷走判定通常在
//   前几秒；15 秒已越过「瞟一眼」阶段，又不至于看完小半集
//   上下滑还切去别的剧。暂停/切条/失败重置连续计时，缓冲只暂停累计不清零
//   （弱网不惩罚），挂机停留不算看进去。
// - 或进度 30%：短集（<50 秒）等满 15 秒已过半，进度先到先锁；
//   主动拖进度到三成之后同样视为明确兴趣。时长未知时只靠计时。
// - 播完兜底：时长未知导致进度阈值无法判定、或极短集在计时
//   tick 间播完时，播完自动下一集并锁定，不把人甩去别的剧。

/// 锁定阈值参数（集中可调；非法值在 init 内钳制，不让配置
/// 把状态机带进永不锁定/一播就锁的极端）。
struct ShortDramaSeriesLockPolicy: Equatable {
    /// 连续播放秒数阈值（含边界触发）。
    var dwellSeconds: Double
    /// 播放进度比例阈值 0...1（含边界触发）。
    var progressFraction: Double

    static let `default` = ShortDramaSeriesLockPolicy(
        dwellSeconds: 15, progressFraction: 0.30)

    init(dwellSeconds: Double = 15, progressFraction: Double = 0.30) {
        self.dwellSeconds = dwellSeconds.isFinite
            ? min(max(dwellSeconds, 1), 600) : 15
        self.progressFraction = progressFraction.isFinite
            ? min(max(progressFraction, 0.05), 0.95) : 0.30
    }
}

enum ShortDramaPlaybackMode: Equatable {
    /// 推荐模式：上下滑切不同短剧。
    case recommend
    /// 剧集模式：上下滑切同剧上一集/下一集。
    case series
}

/// 进入剧集模式的触发来源（日志只记来源枚举，不记剧名/直链）。
enum ShortDramaLockTrigger: Equatable {
    case dwell
    case progress
    case episodeEnded
    /// 选集面板手动选集（明确兴趣，直接进/保持剧集模式）。
    case manualSelection
    /// 海报选片点选某剧（明确兴趣，直接进剧集模式）。
    case posterPick
}

/// 剧集模式一次上下滑的处置。
enum ShortDramaSeriesSwipeAction: Equatable {
    case goToEpisode(Int)
    case alreadyFirst
    case alreadyLatest
    /// 总集数未知且要往后切：先拉集表再判定有没有下一集。
    case needEpisodeList
}

/// 播完一集的处置（推荐/剧集两模式统一出口）。
enum ShortDramaEndedAction: Equatable {
    /// 推荐模式播完且有下一集：锁定并自动下一集。
    case lockAndAdvance(toEpisode: Int)
    /// 剧集模式播完自动下一集。
    case advance(toEpisode: Int)
    /// 总集数未知：先拉集表再判定（短集播完兜底锁定走这里）。
    case needEpisodeList
    /// 已是最新集：停住提示，可退出回推荐，不循环重播装没事。
    case alreadyLatest
    /// 推荐模式且确认没有下一集（单集/末集）：回推荐流下一条。
    case advanceFeed
}

struct ShortDramaSeriesLockMachine: Equatable {
    let policy: ShortDramaSeriesLockPolicy
    private(set) var mode: ShortDramaPlaybackMode = .recommend
    /// 锁定时的推荐流下标，退出恢复到这里继续刷。
    private(set) var returnFeedIndex: Int?
    private(set) var lockedItemID: String?
    private(set) var episodeIndex: Int = 0
    private(set) var totalEpisodes: Int?
    /// 当前集连续播放累计秒数（暂停/切条/失败清零）。
    private(set) var continuousSeconds: Double = 0
    /// 推荐模式下正在计时的条目+集，换了就重置计时。
    private var dwellItemID: String?
    private var dwellEpisodeIndex: Int = -1
    /// 用户明确退出剧集模式后，同集不再自动重锁（进度多半已
    /// 过 30%，不抑制会退出瞬间又被锁回去）；换剧/手动选集解除。
    private var suppressedItemID: String?
    private var suppressedEpisodeIndex: Int = -1

    init(policy: ShortDramaSeriesLockPolicy = .default) {
        self.policy = policy
    }

    var isSeries: Bool { mode == .series }

    /// 是否有已知下一集（总集数未知返回 nil 表示要拉集表判定）。
    var hasNextEpisode: Bool? {
        guard let totalEpisodes, totalEpisodes > 0 else { return nil }
        return episodeIndex + 1 < totalEpisodes
    }

    // MARK: 推荐模式计时与锁定判定

    /// 推荐模式切到一条（或同条换集）时登记：换条/换集重置
    /// 连续计时；切到别的剧时解除退出抑制（再刷回来算新兴趣）
    /// 并清除上一部剧的总集数，避免跨剧串总集数。
    mutating func beginRecommendItem(itemID: String, episodeIndex: Int,
                                     totalEpisodes: Int?) {
        let switchedDrama = dwellItemID != nil && dwellItemID != itemID
        if dwellItemID != itemID || dwellEpisodeIndex != episodeIndex {
            continuousSeconds = 0
            dwellItemID = itemID
            dwellEpisodeIndex = episodeIndex
        }
        if suppressedItemID != nil, suppressedItemID != itemID {
            suppressedItemID = nil
            suppressedEpisodeIndex = -1
        }
        if mode == .recommend {
            self.episodeIndex = max(episodeIndex, 0)
            if let totalEpisodes, totalEpisodes > 0 {
                self.totalEpisodes = totalEpisodes
            } else if switchedDrama {
                self.totalEpisodes = nil
            }
        }
    }

    /// 播放 tick（模型层约 0.5 秒一次）：只有真正在播（有首帧、
    /// 非缓冲）才累计连续时长；进度阈值与连续时长先到先锁。
    /// 返回非 nil 表示本次 tick 触发锁定，调用方负责进剧集模式
    /// 的副作用（提示浮层/预取下一集/拉集表）。
    mutating func observeTick(itemID: String, episodeIndex: Int,
                              totalEpisodes: Int?,
                              deltaSeconds: Double,
                              positionSeconds: Double,
                              durationSeconds: Double,
                              isPlaying: Bool, hasFirstFrame: Bool,
                              isBuffering: Bool) -> ShortDramaLockTrigger? {
        beginRecommendItem(itemID: itemID, episodeIndex: episodeIndex,
                           totalEpisodes: totalEpisodes)
        guard mode == .recommend else { return nil }
        guard isPlaying, hasFirstFrame, !isBuffering else { return nil }
        if suppressedItemID == itemID,
           suppressedEpisodeIndex == episodeIndex {
            return nil
        }
        if deltaSeconds.isFinite, deltaSeconds > 0 {
            // 单 tick 上限钳制：后台回来/定时器迟到的一大步
            // 不算连续观看，避免挂机后误锁。
            continuousSeconds += min(deltaSeconds, 2)
        }
        let fraction = ShortDramaFeedLogic.progressFraction(
            position: positionSeconds, duration: durationSeconds)
        if durationSeconds.isFinite, durationSeconds > 0,
           fraction >= policy.progressFraction {
            return .progress
        }
        if continuousSeconds >= policy.dwellSeconds {
            return .dwell
        }
        return nil
    }

    /// 暂停/切 Tab/失败：连续计时清零（进度阈值不受影响，
    /// 恢复播放后若进度已过阈值仍会锁定，属明确兴趣）。
    mutating func resetDwell() {
        continuousSeconds = 0
    }

    // MARK: 进出剧集模式

    mutating func lock(itemID: String, feedIndex: Int,
                       episodeIndex: Int, totalEpisodes: Int?) {
        let prevItemID = lockedItemID ?? dwellItemID
        let switchedDrama = prevItemID != nil && prevItemID != itemID
        mode = .series
        lockedItemID = itemID
        returnFeedIndex = max(feedIndex, 0)
        self.episodeIndex = max(episodeIndex, 0)
        if let totalEpisodes, totalEpisodes > 0 {
            self.totalEpisodes = totalEpisodes
        } else if switchedDrama {
            self.totalEpisodes = nil
        }
        continuousSeconds = 0
        dwellItemID = itemID
        dwellEpisodeIndex = self.episodeIndex
        suppressedItemID = nil
        suppressedEpisodeIndex = -1
    }

    /// 剧集模式内切集（上下滑/选集/播完自动下一集共用）：
    /// 保持剧集模式与返回位置，只更新集号并重置计时。
    mutating func episodeChanged(episodeIndex: Int,
                                 totalEpisodes: Int?) {
        self.episodeIndex = max(episodeIndex, 0)
        if let totalEpisodes, totalEpisodes > 0 {
            self.totalEpisodes = totalEpisodes
        }
        continuousSeconds = 0
        dwellEpisodeIndex = self.episodeIndex
    }

    /// 集表拉回来后补总集数（两种模式都可调用）。
    mutating func updateTotalEpisodes(_ total: Int) {
        guard total > 0 else { return }
        totalEpisodes = total
    }

    /// 退出剧集模式回推荐：返回应恢复的推荐流下标（无记录
    /// 返回 nil，调用方停在当前条）。同集抑制自动重锁。
    @discardableResult
    mutating func exitSeries() -> Int? {
        guard mode == .series else { return returnFeedIndex }
        let restore = returnFeedIndex
        suppressedItemID = lockedItemID
        suppressedEpisodeIndex = episodeIndex
        mode = .recommend
        lockedItemID = nil
        returnFeedIndex = nil
        continuousSeconds = 0
        return restore
    }

    /// 供给刷新/来源筛选等整页替换：状态机回推荐且清抑制，
    /// 新一页条目重新按停留判定。
    mutating func resetToRecommend() {
        mode = .recommend
        lockedItemID = nil
        returnFeedIndex = nil
        continuousSeconds = 0
        dwellItemID = nil
        dwellEpisodeIndex = -1
        suppressedItemID = nil
        suppressedEpisodeIndex = -1
        totalEpisodes = nil
    }

    // MARK: 切集与播完判定

    /// 剧集模式上下滑：direction +1 下一集，-1 上一集。
    func seriesSwipeAction(direction: Int) -> ShortDramaSeriesSwipeAction {
        if direction < 0 {
            return episodeIndex > 0
                ? .goToEpisode(episodeIndex - 1) : .alreadyFirst
        }
        switch hasNextEpisode {
        case .some(true): return .goToEpisode(episodeIndex + 1)
        case .some(false): return .alreadyLatest
        case .none: return .needEpisodeList
        }
    }

    /// 播完处置。episodeListKnown 表示集表已确认（总集数可信）；
    /// 推荐模式被退出抑制的同集播完不重锁，回推荐流下一条。
    func endedAction(itemID: String,
                     episodeListKnown: Bool) -> ShortDramaEndedAction {
        switch hasNextEpisode {
        case .some(true):
            if mode == .series {
                return .advance(toEpisode: episodeIndex + 1)
            }
            if suppressedItemID == itemID,
               suppressedEpisodeIndex == episodeIndex {
                return .advanceFeed
            }
            return .lockAndAdvance(toEpisode: episodeIndex + 1)
        case .some(false):
            return mode == .series ? .alreadyLatest : .advanceFeed
        case .none:
            if episodeListKnown {
                // 集表为空/只有当前集：按没有下一集处理。
                return mode == .series ? .alreadyLatest : .advanceFeed
            }
            if mode == .recommend,
               suppressedItemID == itemID,
               suppressedEpisodeIndex == episodeIndex {
                return .advanceFeed
            }
            return .needEpisodeList
        }
    }
}

// MARK: - 选集面板分组（纯逻辑）

extension ShortDramaFeedLogic {
    /// 选集面板每组集数：集数多时按 1-30 / 31-60 … 分组区间，
    /// 面板先选区间再选集，避免上百集一屏滚不到底。
    static let episodeGroupSize = 30

    /// 分组区间（0 基闭区间）；总数未知/非法返回空（溢出安全）。
    static func episodeGroups(totalEpisodes: Int,
                              groupSize: Int = episodeGroupSize)
        -> [(start: Int, end: Int)] {
        guard totalEpisodes > 0, groupSize > 0 else { return [] }
        var groups: [(start: Int, end: Int)] = []
        var start = 0
        while start < totalEpisodes {
            let step = min(groupSize, totalEpisodes - start)
            groups.append((start: start, end: start + step - 1))
            if step == totalEpisodes - start { break }
            start += step
        }
        return groups
    }

    /// 某集所在分组下标（打开面板定位当前集所在区间）。
    static func episodeGroupIndex(episodeIndex: Int,
                                  totalEpisodes: Int,
                                  groupSize: Int = episodeGroupSize) -> Int {
        guard totalEpisodes > 0, groupSize > 0 else { return 0 }
        let clamped = min(max(episodeIndex, 0), totalEpisodes - 1)
        return clamped / groupSize
    }

    /// 分组区间文案（1 基展示）：「1-30」。
    static func episodeGroupLabel(start: Int, end: Int) -> String {
        "\(start + 1)-\(end + 1)"
    }
}
