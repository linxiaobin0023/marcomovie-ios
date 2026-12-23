import CryptoKit
import Foundation

// MARK: - 短剧聚合器（复用既有 SourceEngine，不新造网络栈）
//
// 召回路径（每源，失败隔离、单源超时、有限并发）：
// 1. home(config:) 拿分类 + 推荐条目；分类名命中短剧关键词的，
//    再 category(config:categoryId:page:) 分页拉取（默认每类 2 页）。
// 2. 插件源额外走 HGPluginService.topics/topic 专题召回
//    （专题名命中才拉条目）；专题失败只记 partialFailures，不拖垮整源。
// 3. 无任何分类/专题命中且源支持搜索时，search(config:keyword:"短剧")
//    兜底召回一页（弱信号分档，见 ShortDramaClassifier）。
// 准入隔离（定版线 B）：召回只含短剧插件源 + 普通源短剧分类/
// 专题/搜索兜底，条目经 ShortDramaIsolationPolicy 负向过滤与
// candidate 收紧，影视剧条目不进短剧 Tab。
// 五配置的几百个站点与插件源走同一入口：调用方传候选源列表
// （建议 store.sources 过滤 enabled && isEngineReady），本层不读
// AppStore、不决定 Tab/导航、不写缓存落盘（快照形态见 Models）。

/// 供给提供方抽象：生产实现包既有引擎，单测注入合成数据。
protocol ShortDramaSourceProviding {
    func home(config: SourceConfig) async throws
        -> (categories: [MediaCategory], items: [MediaItem])
    func category(config: SourceConfig, categoryId: String, page: Int) async throws
        -> [MediaItem]
    func search(config: SourceConfig, keyword: String, page: Int) async throws
        -> [MediaItem]
    /// 插件专题列表；非插件源返回空数组。
    func topics(config: SourceConfig) async throws -> [HGTopic]
    func topicItems(config: SourceConfig, slug: String, page: Int) async throws
        -> [MediaItem]
    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail
    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult
}

/// 生产提供方：全部转发既有 EngineRegistry / HGPluginService。
struct EngineShortDramaProvider: ShortDramaSourceProviding {
    func home(config: SourceConfig) async throws
        -> (categories: [MediaCategory], items: [MediaItem]) {
        try await EngineRegistry.shared.engine(for: config).home(config: config)
    }

    func category(config: SourceConfig, categoryId: String, page: Int) async throws
        -> [MediaItem] {
        try await EngineRegistry.shared.engine(for: config)
            .category(config: config, categoryId: categoryId, page: page)
    }

    func search(config: SourceConfig, keyword: String, page: Int) async throws
        -> [MediaItem] {
        try await EngineRegistry.shared.engine(for: config)
            .search(config: config, keyword: keyword, page: page)
    }

    func topics(config: SourceConfig) async throws -> [HGTopic] {
        guard config.kind == .hgPlugin else { return [] }
        return try await HGPluginService.shared.topics(config: config)
    }

    func topicItems(config: SourceConfig, slug: String, page: Int) async throws
        -> [MediaItem] {
        guard config.kind == .hgPlugin else { return [] }
        return try await HGPluginService.shared
            .topic(config: config, slug: slug, page: page).items
    }

    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        try await EngineRegistry.shared.engine(for: config)
            .detail(config: config, itemId: itemId)
    }

    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        try await EngineRegistry.shared.engine(for: config)
            .play(config: config, episode: episode)
    }
}

struct ShortDramaAggregatorConfig: Equatable {
    /// 同时召回的源数上限（CSP/插件运行时贵，默认保守）。
    var maxConcurrentSources: Int = 4
    /// 单源整轮召回超时（秒），超时按失败跳过不阻塞其余源。
    var perSourceTimeoutSeconds: Double = 25
    /// 每源最多拉几个命中的短剧分类。
    var maxCategoriesPerSource: Int = 3
    /// 每个命中分类拉几页（空页提前停）。
    var pagesPerCategory: Int = 2
    /// 插件源最多拉几个命中的专题。
    var maxTopicsPerSource: Int = 3
    /// 无分类/专题命中时是否用「短剧」关键词搜索兜底。
    var searchFallbackEnabled: Bool = true
    var searchFallbackKeyword: String = "短剧"
    /// 是否保留 candidate 档（供给不足时降级填充；关闭则只留 confirmed）。
    var includeCandidates: Bool = true
    /// 单源够量跳过阈值：home/分类已召回达到此数，跳过其余
    /// 分类/专题拉取（原硬编码 30，2026-12-23 线C 抽为配置，
    /// 与 ShortDramaSpeedPolicy.perSourceEnoughCount 同口径）。
    var perSourceEnoughCount: Int = 30

    init() {}
}

struct ShortDramaAggregationResult {
    var items: [ShortDramaItem]
    var summary: ShortDramaFeedSummary
    /// 每源原始批次（审计/调试用；含条目标题，勿整包打日志）。
    var batches: [ShortDramaSourceBatch]
}

enum ShortDramaAggregator {
    /// 候选源过滤建议：启用 + 引擎已接入。搜索兜底再看 searchable。
    static func candidateSources(from sources: [SourceConfig]) -> [SourceConfig] {
        sources.filter { $0.enabled && $0.isEngineReady }
            .sorted { ($0.order, $0.name) < ($1.order, $1.name) }
    }

    /// 源集合指纹（缓存 key 用）：只含源 id/kind/order 的哈希，
    /// 不含地址与凭证，可安全进日志比对。
    static func sourceSetFingerprint(for sources: [SourceConfig]) -> String {
        let joined = sources
            .map { "\($0.id.uuidString)|\($0.kind.rawValue)|\($0.order)" }
            .sorted()
            .joined(separator: ";")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// 全量聚合：有限并发分波召回，单源失败/超时跳过，
    /// 结果经 ShortDramaMerger 跨源去重排序。existing 传入上一轮
    /// 结果以稳定已展示顺序（刷新时用）。
    static func aggregate(sources: [SourceConfig],
                          provider: ShortDramaSourceProviding = EngineShortDramaProvider(),
                          config: ShortDramaAggregatorConfig = ShortDramaAggregatorConfig(),
                          health: [UUID: SourceHealth] = [:],
                          existing: [ShortDramaItem] = []) async
        -> ShortDramaAggregationResult {
        let candidates = candidateSources(from: sources)
        var batches: [ShortDramaSourceBatch] = []
        let waveSize = max(1, config.maxConcurrentSources)
        var start = 0
        while start < candidates.count {
            let wave = Array(candidates[start..<min(start + waveSize, candidates.count)])
            let waveBatches = await withTaskGroup(of: ShortDramaSourceBatch.self) { group in
                for source in wave {
                    group.addTask {
                        await fetchSource(source, provider: provider, config: config)
                    }
                }
                var collected: [ShortDramaSourceBatch] = []
                for await batch in group { collected.append(batch) }
                return collected
            }
            batches.append(contentsOf: waveBatches)
            start += waveSize
        }
        let merged = ShortDramaMerger.merge(batches: batches, health: health,
                                            existing: existing)
        return ShortDramaAggregationResult(items: merged.items,
                                           summary: merged.summary,
                                           batches: batches)
    }

    /// 够量即出结果：result 为提前出流的那批，deferredSources
    /// 为出流时尚未回的源（调用方以完整超时后补，见
    /// ShortDramaLiveProvider 后补队列）；emittedEarly=false 表示
    /// 等满整批才出（无可后补）。
    struct EarlyResult {
        var result: ShortDramaAggregationResult
        var deferredSources: [SourceConfig]
        var emittedEarly: Bool
    }

    /// 首批召回（够量即出，2026-12-23 线C）：整批并行启动，
    /// 任一源回批即按 ShortDramaSpeedPolicy 评估，达标立即出流
    /// 不等慢源；软截止到点有条目也出流。未回源不丢弃——以
    /// deferredSources 交回调用方后补（完整超时重试后追加）。
    /// 与 aggregate 的区别只在出流时机与后补清单，召回路径、
    /// 去重排序完全一致。取消语义：出流时取消未回源的等待
    /// （fetchSource 经 AsyncTimeout 取消即回），底层引擎请求
    /// 可能在后台自然结束、结果丢弃，后补时重新召回。
    static func aggregateEarly(sources: [SourceConfig],
                               provider: ShortDramaSourceProviding = EngineShortDramaProvider(),
                               config: ShortDramaAggregatorConfig = ShortDramaAggregatorConfig(),
                               policy: ShortDramaSpeedPolicy = ShortDramaSpeedPolicy(),
                               health: [UUID: SourceHealth] = [:],
                               existing: [ShortDramaItem] = []) async
        -> EarlyResult {
        let candidates = candidateSources(from: sources)
        guard !candidates.isEmpty else {
            let merged = ShortDramaMerger.merge(batches: [], health: health,
                                                existing: existing)
            return EarlyResult(
                result: ShortDramaAggregationResult(items: merged.items,
                                                    summary: merged.summary,
                                                    batches: []),
                deferredSources: [], emittedEarly: false)
        }
        let started = Date()
        let hasPlugin = candidates.contains { $0.kind == .hgPlugin }
        var batches: [ShortDramaSourceBatch] = []
        var emittedEarly = false

        await withTaskGroup(of: ShortDramaSourceBatch?.self) { group in
            for source in candidates {
                group.addTask {
                    await fetchSource(source, provider: provider, config: config)
                }
            }
            // 软截止哨兵：到点唤醒评估（无新批次到达时也能出流）。
            group.addTask {
                try? await Task.sleep(
                    nanoseconds: UInt64(max(policy.firstBatchSoftDeadlineSeconds, 0)
                                        * 1_000_000_000))
                return nil
            }
            var pendingSources = candidates.count
            while pendingSources > 0 {
                guard let next = await group.next() else { break }
                if let batch = next {
                    batches.append(batch)
                    pendingSources -= 1
                }
                // 哨兵（next == nil）不减 pending，只触发评估。
                let merged = ShortDramaMerger.merge(batches: batches,
                                                    health: health,
                                                    existing: existing)
                let pluginItems = batches
                    .filter { $0.sourceKind == .hgPlugin }
                    .reduce(0) { sum, batch in
                        if case .hits(let hits) = batch.outcome {
                            return sum + hits.count
                        }
                        return sum
                    }
                if policy.shouldEmitEarly(
                    itemCount: merged.items.count,
                    pluginItemCount: pluginItems,
                    hasPluginSourceInBatch: hasPlugin,
                    completedSources: batches.count,
                    totalSources: candidates.count,
                    elapsedSeconds: Date().timeIntervalSince(started)) {
                    emittedEarly = pendingSources > 0
                    group.cancelAll()
                    // 收割取消回批：期间自然完成的 hits 保留并从
                    // 后补清单划掉；取消失败批丢弃（后补重试）。
                    while let drained = await group.next() {
                        if let batch = drained,
                           case .hits = batch.outcome,
                           !batches.contains(where: { $0.sourceId == batch.sourceId }) {
                            batches.append(batch)
                        }
                    }
                    break
                }
                if next == nil, pendingSources == 0 { break }
            }
            group.cancelAll()
        }

        let completedIds = Set(batches.map(\.sourceId))
        let deferred = emittedEarly
            ? candidates.filter { !completedIds.contains($0.id) }
            : []
        let merged = ShortDramaMerger.merge(batches: batches, health: health,
                                            existing: existing)
        return EarlyResult(
            result: ShortDramaAggregationResult(items: merged.items,
                                                summary: merged.summary,
                                                batches: batches),
            deferredSources: deferred,
            emittedEarly: emittedEarly)
    }

    /// 单源召回（公开供探针逐源跑、也供线C 单源刷新）。
    /// 任何一步抛错都收敛为 .failed 批次，不向外抛。
    static func fetchSource(_ source: SourceConfig,
                            provider: ShortDramaSourceProviding,
                            config: ShortDramaAggregatorConfig) async
        -> ShortDramaSourceBatch {
        let started = Date()
        var metrics = ShortDramaSourceMetrics()
        do {
            let fetched = try await AsyncTimeout.run(
                seconds: config.perSourceTimeoutSeconds
            ) {
                try await fetchCandidates(source, provider: provider, config: config)
            }
            let candidates = fetched.candidates
            metrics = fetched.metrics
            metrics.latencySeconds = Date().timeIntervalSince(started)
            metrics.keptItems = candidates.count
            metrics.confirmedItems = candidates.filter {
                $0.classification.tier == .confirmed
            }.count
            metrics.candidateItems = candidates.filter {
                $0.classification.tier == .candidate
            }.count
            return ShortDramaSourceBatch(
                sourceId: source.id, sourceName: source.name,
                sourceKind: source.kind, sourceOrder: source.order,
                outcome: candidates.isEmpty ? .empty : .hits(candidates),
                metrics: metrics)
        } catch {
            metrics.latencySeconds = Date().timeIntervalSince(started)
            return ShortDramaSourceBatch(
                sourceId: source.id, sourceName: source.name,
                sourceKind: source.kind, sourceOrder: source.order,
                outcome: .failed(error.localizedDescription),
                metrics: metrics)
        }
    }

    // MARK: 单源召回细节

    private static func fetchCandidates(_ source: SourceConfig,
                                        provider: ShortDramaSourceProviding,
                                        config: ShortDramaAggregatorConfig) async throws
        -> (candidates: [ShortDramaCandidate], metrics: ShortDramaSourceMetrics) {
        var metrics = ShortDramaSourceMetrics()
        var kept: [String: ShortDramaCandidate] = [:]
        var keptOrder: [String] = []

        func consider(_ item: MediaItem, categoryName: String?,
                      topicTitle: String? = nil, searchKeyword: String? = nil) {
            metrics.scannedItems += 1
            let classification = ShortDramaClassifier.classify(
                item: item, categoryName: categoryName,
                topicTitle: topicTitle, searchKeyword: searchKeyword)
            // 资源隔离准入（定版线 B）：负向形态（typeName 明示
            // 电影/电视剧等）一律否决，candidate 须有货架证据/
            // 专用源背书/搜索+集数证据，防影视剧混入短剧 Tab。
            // includeCandidates 关闭时 candidate 仍整档不收。
            guard ShortDramaIsolationPolicy.acceptsForShortDramaFeed(
                item: item, classification: classification, source: source)
            else { return }
            if classification.tier == .candidate,
               !config.includeCandidates {
                return
            }
            let candidate = ShortDramaCandidate(
                item: item, categoryName: categoryName ?? topicTitle,
                classification: classification)
            if let existing = kept[item.id] {
                if classification.score > existing.classification.score {
                    kept[item.id] = candidate
                }
            } else {
                kept[item.id] = candidate
                keptOrder.append(item.id)
            }
        }

        let home = try await provider.home(config: source)
        metrics.categoriesTotal = home.categories.count
        for item in home.items { consider(item, categoryName: nil) }

        let matchedCategories = home.categories
            .filter { ShortDramaClassifier.isShortCategory($0.name) }
        metrics.matchedCategoryNames = matchedCategories.map(\.name)
        // home 已够量时跳过分类拉取（插件源 home+分类+专题串行
        // 易超单源超时整批失败，2026-12-23 实测）。未够量时命中
        // 分类并行拉取（原逐类逐页串行是单源耗时主因之一，
        // 2026-12-23 线C）：类内分页仍串行（空页提前停），类间
        // 并行；结果按分类原序回放 consider，排序确定性不变。
        if kept.count < config.perSourceEnoughCount {
            let categories = Array(matchedCategories
                .prefix(max(0, config.maxCategoriesPerSource)))
            let fetched = await withTaskGroup(
                of: (index: Int, items: [MediaItem], failures: Int).self
            ) { group in
                for (index, category) in categories.enumerated() {
                    group.addTask {
                        var items: [MediaItem] = []
                        var failures = 0
                        var page = 1
                        while page <= max(1, config.pagesPerCategory) {
                            do {
                                let pageItems = try await provider.category(
                                    config: source, categoryId: category.id,
                                    page: page)
                                if pageItems.isEmpty { break }
                                items.append(contentsOf: pageItems)
                            } catch {
                                failures += 1
                                break
                            }
                            page += 1
                        }
                        return (index, items, failures)
                    }
                }
                var collected: [(index: Int, items: [MediaItem], failures: Int)] = []
                for await entry in group { collected.append(entry) }
                return collected.sorted { $0.index < $1.index }
            }
            for entry in fetched {
                metrics.partialFailures += entry.failures
                for item in entry.items {
                    consider(item, categoryName: categories[entry.index].name)
                }
            }
        }

        // home/分类已召回够量时跳过专题拉取（插件专题慢，
        // 2026-12-23 实测整源 25 秒超时整批失败）。未够量时命中
        // 专题并行拉取，结果按专题原序回放。
        if source.kind == .hgPlugin, kept.count < config.perSourceEnoughCount {
            do {
                let topics = try await provider.topics(config: source)
                metrics.topicsTotal = topics.count
                let matched = topics.filter {
                    ShortDramaClassifier.keywordLevel($0.title) != nil
                }
                metrics.matchedTopicCount = matched.count
                let selected = Array(matched
                    .prefix(max(0, config.maxTopicsPerSource)))
                let fetched = await withTaskGroup(
                    of: (index: Int, items: [MediaItem], failed: Bool).self
                ) { group in
                    for (index, topic) in selected.enumerated() {
                        group.addTask {
                            do {
                                let items = try await provider.topicItems(
                                    config: source, slug: topic.slug, page: 1)
                                return (index, items, false)
                            } catch {
                                return (index, [], true)
                            }
                        }
                    }
                    var collected: [(index: Int, items: [MediaItem], failed: Bool)] = []
                    for await entry in group { collected.append(entry) }
                    return collected.sorted { $0.index < $1.index }
                }
                for entry in fetched {
                    if entry.failed { metrics.partialFailures += 1 }
                    for item in entry.items {
                        consider(item, categoryName: nil,
                                 topicTitle: selected[entry.index].title)
                    }
                }
            } catch {
                metrics.partialFailures += 1
            }
        }

        let hasMatchedChannel = !matchedCategories.isEmpty
            || metrics.matchedTopicCount > 0
        if !hasMatchedChannel, config.searchFallbackEnabled,
           source.searchable != false {
            metrics.searchFallbackUsed = true
            do {
                let items = try await provider.search(
                    config: source, keyword: config.searchFallbackKeyword, page: 1)
                for item in items {
                    consider(item, categoryName: nil,
                             searchKeyword: config.searchFallbackKeyword)
                }
            } catch {
                metrics.partialFailures += 1
            }
        }

        return (keptOrder.compactMap { kept[$0] }, metrics)
    }
}
