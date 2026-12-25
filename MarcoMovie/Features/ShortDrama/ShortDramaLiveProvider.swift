import Foundation

/// 短剧真实供给：聚合现有源/插件短剧分类、专题与搜索兜底。
/// 源很多时按批召回（插件源与当前源优先），cursor 为下一批偏移；
/// 一条 Feed 项 = 一部剧（首集或历史续播集），选集抽屉内换集。
///
/// 加载速度（2026-12-23 线C，对标成熟短剧 Feed 秒开做法，
/// 只借鉴交互/信息架构）：
/// 1. 快照秒开（SWR）：首批结果落 LocalCache 快照（只含条目
///    元数据+源 id，无地址/ticket/直链）；再进 Tab 先出快照流，
///    后台静默刷新首批，刷新结果经 onBackgroundPage 回调追加/
///    替换（FeedModel 接线点见该回调注释），未接线时只更新
///    快照供下次进入。
/// 2. 够量即出：首批并行召回、达标即出流不等慢源
///    （ShortDramaAggregator.aggregateEarly + SpeedPolicy，
///    插件条目够量优先出、软截止兜底）；首批单源硬超时收紧
///    至 policy.firstBatchPerSourceTimeoutSeconds，后续批次与
///    后补恢复默认 25 秒（超时分级）。
/// 3. 慢源后补：提前出流时未回的源进后补队列，后台以完整
///    超时召回，经 onBackgroundPage 追加；回调未接线时队列
///    保留，下一次 loadFeed（分页）先补这批再续拉，不丢源。
/// 4. 解析去重+短缓存：resolvePlayable 同条目在途合并（预解析
///    与用户滑到同条只解析一次）、结果内存缓存 120 秒；集表
///    episodes 同样缓存（选集抽屉/换集不重拉详情）。PlayResult
///    只在内存、绝不落盘/进日志。
final class ShortDramaLiveProvider: ShortDramaFeedProviding {
    /// 首批只召回少量快源尽快出条目（2026-12-23 实测 16 源等满
    /// 约 93 秒才出 Feed，CSP 慢源拖住整批）；后续批次再扩量。
    private let firstBatchSize = 8
    private let batchSize = 16
    private var cachedOrder: [UUID] = []
    private var fingerprint = ""
    private let policy = ShortDramaSpeedPolicy()
    private let cachePolicy = ShortDramaCachePolicy()

    /// 后台刷新/慢源后补的页面回调（主线接线点，线B FeedModel）：
    /// 在 loadFeed(cursor:nil) 返回快照秒开流之后、或首批够量
    /// 提前出流之后，后台召回完成时于主线程调用，页面条目与
    /// 首批同口径（插件优先交织）。FeedModel 应以 id 去重合并
    /// （ShortDramaFeedLogic.merged），不得重置 currentIndex/
    /// 正在播放条目；快照刷新页同理只合并新条目、不打断播放。
    /// 未接线（nil）时后台结果只更新快照/后补队列，不丢供给。
    var onBackgroundPage: ((ShortDramaFeedPage) -> Void)?

    /// 下一次 cursor=nil 强制走网络首批（下拉刷新语义）：
    /// FeedModel 刷新前置 true，消费后自动复位；不置位时
    /// cursor=nil 优先快照秒开+后台刷新。
    var forceRefreshNextLoad = false

    /// 提前出流时未回的源（后补队列）与后台任务单飞标记。
    private var deferredSources: [SourceConfig] = []
    private var backgroundRunning = false

    // MARK: 解析去重与短缓存（内存态）

    private var inFlightResolve: [String: Task<PlayResult, Error>] = [:]
    private var resolvedCache: [String: (result: PlayResult, at: Date)] = [:]
    private var resolvedOrder: [String] = []
    private var episodesCache: [String: [ShortDramaFeedEpisodeRef]] = [:]
    private var episodesOrder: [String] = []
    private let resolveCacheTTL: TimeInterval = 120
    private let resolveCacheCapacity = 8

    func loadFeed(cursor: String?) async throws -> ShortDramaFeedPage {
        let store = AppStore.shared
        var all = ShortDramaAggregator.candidateSources(from: store.sources)
        // 验收直达：-MMShortOnlyHuangguo 只召回该插件源测供给/播放，
        // 正常启动无此参数不动作。
        if ProcessInfo.processInfo.arguments.contains("-MMShortOnlyHuangguo") {
            all = all.filter { $0.kind == .hgPlugin && $0.name.contains("黄果") }
        }
        guard !all.isEmpty else { return ShortDramaFeedPage(items: []) }
        let fp = ShortDramaAggregator.sourceSetFingerprint(for: all)
        if fp != fingerprint {
            fingerprint = fp
            deferredSources = []
            let currentId = store.currentSourceId
            cachedOrder = all.sorted { a, b in
                func rank(_ s: SourceConfig) -> Int {
                    // 插件源最优先（用户装短剧插件源即预期 Feed 以它
                    // 为主，2026-12-23 纠正：此前排 CMS/JS 后，首屏
                    // 落普通源，顶栏显示与用户预期不符）；当前源次之，
                    // 快源在前、CSP/Python 慢运行时靠后。
                    if ShortDramaFeedLogic.sourceTier(s) == 0 { return 0 }
                    if s.kind == .hgPlugin { return 1 }
                    if s.id == currentId { return 2 }
                    switch s.kind {
                    case .hgPlugin: return 0
                    case .httpCms: return 3
                    case .quickJS, .nodeDrpy: return 4
                    case .webView: return 5
                    case .python: return 6
                    case .cspJar: return 7
                    }
                }
                let (ra, rb) = (rank(a), rank(b))
                if ra != rb { return ra < rb }
                return (a.order, a.name) < (b.order, b.name)
            }.map(\.id)
        }
        let byId = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        let ordered = cachedOrder.compactMap { byId[$0] }

        // 快照秒开：首开（cursor=nil）且非强制刷新时，先出快照流，
        // 后台刷新首批（SWR）。快照条目按当前源集合重建 Feed 项，
        // 源已删除的条目自然跳过。
        if cursor == nil, !forceRefreshNextLoad {
            let lookup = await LocalCache.shared.lookupAsync(
                namespace: "short-drama", key: fp,
                as: ShortDramaFeedSnapshot.self)
            if let snapshot = lookup.value,
               cachePolicy.decision(snapshot: snapshot, now: Date(),
                                    sourceSetFingerprint: fp) != .miss {
                let items = feedItems(from: snapshot.items, byId: byId)
                if !items.isEmpty {
                    // fresh（30min 内）秒开不刷新；stale 秒开+后台
                    // 静默刷新（SWR），不每次进 Tab 都打一轮源站。
                    let needsRefresh: Bool
                    if case .stale = lookup { needsRefresh = true }
                    else { needsRefresh = false }
                    AppLogger.shared.log("SHORT",
                        "供给快照秒开 条目=\(items.count) 后台刷新=\(needsRefresh ? "是" : "否")")
                    if needsRefresh {
                        scheduleBackgroundFirstBatch(ordered: ordered,
                                                     byId: byId,
                                                     fingerprint: fp)
                    }
                    let next = snapshot.nextOffset
                    return ShortDramaFeedPage(
                        items: items,
                        nextCursor: next < ordered.count ? String(next) : nil)
                }
            }
        }
        if cursor == nil { forceRefreshNextLoad = false }

        // 慢源后补优先：回调未接线时后补队列在此先补（完整超时），
        // 补完再续拉 cursor 批次；cursor 原样带回不跳源。
        if cursor != nil, !deferredSources.isEmpty {
            let deferred = deferredSources
            deferredSources = []
            let page = await fetchBatch(deferred, byId: byId,
                                        timeoutSeconds: nil, early: false)
            return ShortDramaFeedPage(items: page.items, nextCursor: cursor)
        }

        let offset = min(max(Int(cursor ?? "0") ?? 0, 0), ordered.count)
        guard offset < ordered.count else { return ShortDramaFeedPage(items: []) }
        let size = offset == 0 ? firstBatchSize : batchSize
        let batch = Array(ordered[offset..<min(offset + size, ordered.count)])
        let next = offset + batch.count
        let nextCursor = next < ordered.count ? String(next) : nil

        if offset == 0 {
            // 首批：超时分级（硬超时收紧）+ 够量即出 + 慢源后补，
            // 结果落快照供下次秒开。
            let early = await fetchFirstBatch(batch, byId: byId)
            storeSnapshot(cards: early.cards, summary: early.summary,
                          nextOffset: next, fingerprint: fp)
            if !early.deferred.isEmpty {
                scheduleDeferred(early.deferred, ordered: ordered,
                                 byId: byId, fingerprint: fp,
                                 snapshotCards: early.cards,
                                 snapshotSummary: early.summary,
                                 nextOffset: next)
            }
            return ShortDramaFeedPage(items: early.items,
                                      nextCursor: nextCursor)
        }
        let page = await fetchBatch(batch, byId: byId,
                                    timeoutSeconds: nil, early: false)
        return ShortDramaFeedPage(items: page.items, nextCursor: nextCursor)
    }

    // MARK: 首批/批次召回

    private struct BatchOutcome {
        var items: [ShortDramaFeedItem]
        var cards: [ShortDramaItem]
        var summary: ShortDramaFeedSummary
        var deferred: [SourceConfig]
    }

    private func fetchFirstBatch(_ batch: [SourceConfig],
                                 byId: [UUID: SourceConfig]) async -> BatchOutcome {
        var config = ShortDramaAggregatorConfig()
        config.perSourceTimeoutSeconds = policy.firstBatchPerSourceTimeoutSeconds
        config.maxConcurrentSources = max(batch.count, 1)
        config.perSourceEnoughCount = policy.perSourceEnoughCount
        let early = await ShortDramaAggregator.aggregateEarly(
            sources: batch, config: config, policy: policy)
        logBatch(early.result, offset: 0, sourceCount: batch.count, byId: byId)
        if early.emittedEarly {
            AppLogger.shared.log("SHORT",
                "供给够量即出 条目=\(early.result.summary.itemCount) 后补源=\(early.deferredSources.count)")
        }
        return BatchOutcome(
            items: feedItems(from: early.result.items, byId: byId),
            cards: early.result.items,
            summary: early.result.summary,
            deferred: early.deferredSources)
    }

    private func fetchBatch(_ batch: [SourceConfig],
                            byId: [UUID: SourceConfig],
                            timeoutSeconds: Double?,
                            early: Bool) async -> BatchOutcome {
        var config = ShortDramaAggregatorConfig()
        if let timeoutSeconds {
            config.perSourceTimeoutSeconds = timeoutSeconds
        }
        config.perSourceEnoughCount = policy.perSourceEnoughCount
        let result = await ShortDramaAggregator.aggregate(
            sources: batch, config: config)
        logBatch(result, offset: -1, sourceCount: batch.count, byId: byId)
        return BatchOutcome(
            items: feedItems(from: result.items, byId: byId),
            cards: result.items,
            summary: result.summary,
            deferred: [])
    }

    private func logBatch(_ result: ShortDramaAggregationResult,
                          offset: Int, sourceCount: Int,
                          byId: [UUID: SourceConfig]) {
        AppLogger.shared.log("SHORT", "供给批次 插件条目=\(result.items.filter { $0.primaryEntry.map { byId[$0.sourceId]?.kind == .hgPlugin } ?? false }.count) offset=\(offset) 源=\(sourceCount) 命中源=\(result.summary.hitSources) 条目=\(result.summary.itemCount) confirmed=\(result.summary.confirmedCount) candidate=\(result.summary.candidateCount) 失败源=\(result.summary.failedSources)")
        for batchResult in result.batches {
            if case .failed(let reason) = batchResult.outcome {
                // 只记源名与错误类型文案，不记地址/凭证。
                AppLogger.shared.log("SHORT",
                    "供给失败 源=\(batchResult.sourceName) 原因=\(reason.prefix(80))")
            }
        }
    }

    private func feedItems(from cards: [ShortDramaItem],
                           byId: [UUID: SourceConfig]) -> [ShortDramaFeedItem] {
        let store = AppStore.shared
        return ShortDramaFeedLogic.pluginFirst(
            ShortDramaMerger.diversified(cards).compactMap { card -> ShortDramaFeedItem? in
                guard let entry = card.primaryEntry,
                      let source = byId[entry.sourceId] else { return nil }
                // 资源隔离复核（定版线 B）：新召回已在聚合器准入
                // 过滤，此处挡旧版本快照里收紧前召回的影视条目，
                // 秒开上屏前按同一规则复核，不混入短剧 Tab。
                guard ShortDramaIsolationPolicy.acceptsFeedCard(
                    item: entry.item, score: card.score,
                    signals: card.signals, source: source)
                else { return nil }
                let history = store.historyRecord(itemId: entry.item.id,
                                                  sourceId: source.id)
                // 续播集号与秒数同源定位（UX-01）：Feed 首条与
                // 剧场海报共用本组装，解析不到集号回首集零秒。
                let resume = ShortDramaFeedLogic.resumePlacement(
                    episodeTitle: history?.episodeTitle,
                    positionSeconds: history?.positionSeconds,
                    totalEpisodes: card.episodeCount)
                return ShortDramaFeedItem(
                    id: "\(source.id.uuidString)|\(entry.item.id)",
                    source: source,
                    item: entry.item,
                    episodeIndex: resume.episodeIndex,
                    totalEpisodes: card.episodeCount,
                    resumeSeconds: resume.resumeSeconds)
            })
    }

    // MARK: 快照与后台刷新/后补

    private func storeSnapshot(cards: [ShortDramaItem],
                               summary: ShortDramaFeedSummary,
                               nextOffset: Int, fingerprint fp: String) {
        guard !cards.isEmpty else { return }
        let snapshot = ShortDramaFeedSnapshot(
            items: cards, summary: summary, storedAt: Date(),
            sourceSetFingerprint: fp, nextOffset: nextOffset)
        LocalCache.shared.store(snapshot, namespace: "short-drama", key: fp,
                                ttl: cachePolicy.freshTTL,
                                staleTTL: cachePolicy.staleTTL)
    }

    /// 快照秒开后的后台首批刷新（单飞）：结果更新快照，并经
    /// onBackgroundPage 交 FeedModel 合并；未接线只更新快照。
    private func scheduleBackgroundFirstBatch(ordered: [SourceConfig],
                                              byId: [UUID: SourceConfig],
                                              fingerprint fp: String) {
        guard !backgroundRunning else { return }
        backgroundRunning = true
        let batch = Array(ordered.prefix(firstBatchSize))
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.fetchFirstBatch(batch, byId: byId)
            self.storeSnapshot(cards: outcome.cards, summary: outcome.summary,
                               nextOffset: batch.count, fingerprint: fp)
            self.backgroundRunning = false
            if !outcome.deferred.isEmpty {
                self.scheduleDeferred(outcome.deferred, ordered: ordered,
                                      byId: byId, fingerprint: fp,
                                      snapshotCards: outcome.cards,
                                      snapshotSummary: outcome.summary,
                                      nextOffset: batch.count)
            }
            if let callback = self.onBackgroundPage, !outcome.items.isEmpty {
                await MainActor.run {
                    callback(ShortDramaFeedPage(items: outcome.items))
                }
            }
        }
    }

    /// 慢源后补：回调已接线则后台完整超时召回并追加页面，
    /// 同时把后补卡并入快照；未接线则留队列待下次分页先补。
    private func scheduleDeferred(_ deferred: [SourceConfig],
                                  ordered: [SourceConfig],
                                  byId: [UUID: SourceConfig],
                                  fingerprint fp: String,
                                  snapshotCards: [ShortDramaItem],
                                  snapshotSummary: ShortDramaFeedSummary,
                                  nextOffset: Int) {
        guard onBackgroundPage != nil else {
            deferredSources = deferred
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.fetchBatch(deferred, byId: byId,
                                                timeoutSeconds: nil,
                                                early: false)
            if !outcome.cards.isEmpty {
                // 后补卡并入快照（按 dedupKey 去重，已有卡保留原序）。
                var seen = Set(snapshotCards.map(\.dedupKey))
                var mergedCards = snapshotCards
                for card in outcome.cards where !seen.contains(card.dedupKey) {
                    seen.insert(card.dedupKey)
                    mergedCards.append(card)
                }
                self.storeSnapshot(cards: mergedCards,
                                   summary: snapshotSummary,
                                   nextOffset: nextOffset, fingerprint: fp)
            }
            if let callback = self.onBackgroundPage, !outcome.items.isEmpty {
                await MainActor.run {
                    callback(ShortDramaFeedPage(items: outcome.items))
                }
            }
        }
    }

    // MARK: 解析（去重 + 短缓存）

    func resolvePlayable(_ item: ShortDramaFeedItem) async throws -> PlayResult {
        let key = "\(item.id)|\(item.episode?.id ?? String(item.episodeIndex))"
        if let cached = resolvedCache[key],
           Date().timeIntervalSince(cached.at) <= resolveCacheTTL {
            return cached.result
        }
        if let inFlight = inFlightResolve[key] {
            return try await inFlight.value
        }
        let task: Task<PlayResult, Error> = Task { [weak self] in
            guard let self else {
                throw EngineError.emptyResult("供给已释放")
            }
            return try await self.resolveUncached(item)
        }
        inFlightResolve[key] = task
        do {
            let result = try await task.value
            inFlightResolve[key] = nil
            if resolvedCache[key] == nil { resolvedOrder.append(key) }
            resolvedCache[key] = (result, Date())
            while resolvedOrder.count > resolveCacheCapacity {
                let oldest = resolvedOrder.removeFirst()
                resolvedCache[oldest] = nil
            }
            return result
        } catch {
            inFlightResolve[key] = nil
            throw error
        }
    }

    private func resolveUncached(_ item: ShortDramaFeedItem) async throws -> PlayResult {
        let engine = EngineRegistry.shared.engine(for: item.source)
        if let episode = item.episode {
            return try await engine.play(config: item.source, episode: episode)
        }
        // 集表走缓存：预解析下一条时拉的详情，滑到/开抽屉复用，
        // 不再 detail→play 串行重拉一遍。
        let refs = try await episodes(for: item)
        guard !refs.isEmpty else {
            throw EngineError.emptyResult("没有可播放的剧集")
        }
        let index = min(max(item.episodeIndex, 0), refs.count - 1)
        return try await engine.play(config: item.source,
                                     episode: refs[index].episode)
    }

    func episodes(for item: ShortDramaFeedItem) async throws
        -> [ShortDramaFeedEpisodeRef] {
        if let cached = episodesCache[item.id] { return cached }
        let refs = try await ShortDramaEngineResolver.episodes(for: item)
        if !refs.isEmpty {
            if episodesCache[item.id] == nil { episodesOrder.append(item.id) }
            episodesCache[item.id] = refs
            while episodesOrder.count > resolveCacheCapacity {
                let oldest = episodesOrder.removeFirst()
                episodesCache[oldest] = nil
            }
        }
        return refs
    }
}
