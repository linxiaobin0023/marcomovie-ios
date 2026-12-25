import Foundation

// MARK: - 短剧播放预热接口（2026-12-23 线C）
//
// 对标成熟短剧 Feed 的无黑屏切条/切集（只借鉴交互与信息架构）：
// 当前条起播后，下一条的详情+播放解析、下一集的播放解析提前
// 备好，用户滑到/播完切过去时只剩首帧本身；封面提前拉好作
// 占位底衬，首帧未出时画面不是黑的。
//
// 本文件只提供协调器与协议，不碰 ShortDramaView/FeedModel
// （线B 在改）。FeedModel 接线点（主线整合时按此接）：
// 1. 持有 ShortDramaPrewarmCoordinator，resolve/episodes 闭包
//    接 provider.resolvePlayable / provider.episodes，
//    onResolved 接 FeedModel 既有 resolvedCache 的 storeCache
//    （key 口径 "\(item.id)|\(episode?.id ?? "-")" 与现有一致时
//    直接存；下一集预解析的 item 须以 episode 已填充的
//    ShortDramaFeedItem 形态回传，见 prewarmNextEpisode）。
// 2. 当前条首帧出画后（不要在首帧前抢带宽）调用
//    scheduleNext(items:currentIndex:failedIDs:cachedIDs:)；
//    切条/切集/hide 时调用 cancel()（与现 prefetchTask 取消
//    时机一致，可直接替换现 schedulePrefetch 的单条预解析）。
// 3. 选集抽屉打开或当前集确定后调用 prewarmNextEpisode；
//    播完自动下一集前若已预解析，切集只剩首帧。
// 纪律：预解析+连接预热+封面；2026-12-24 用户选定加首段
// 分片预拉（下一集/下一条，健康门控+字节上限+并发 1，不抢
// 当前集带宽，见 ShortDramaSegmentPrefetchPolicy）；蜂窝/低数据收紧
// （NetworkPathGate 判定，低数据只预封面）；PlayResult 只经
// 回调进内存缓存，绝不落盘/进日志；不降画质、不动强制硬解。

/// 预热回调契约：FeedModel 实现或以闭包注入协调器均可。
protocol ShortDramaPrewarming: AnyObject {
    /// 下一条（及网络允许时的再下一条详情）预解析完成。
    /// item 为被预解析的 Feed 项，result 只进内存缓存。
    func shortDramaPrewarmResolved(item: ShortDramaFeedItem, result: PlayResult)
    /// 下一集预解析完成。item.episode 已填充为下一集，
    /// episodeIndex 为下一集下标，FeedModel 据此存缓存/切集。
    func shortDramaPrewarmNextEpisodeResolved(item: ShortDramaFeedItem,
                                              result: PlayResult)
}

/// 首段分片预拉策略（纯逻辑，单测覆盖）：当前集首帧后且缓冲
/// 健康持续达阈值才启动；Wi-Fi 拉首 3 片/4MB 软上限，蜂窝与
/// unknown 只拉首片/1MB，低数据不拉。HLS 经本地代理预建会话，
/// 播放接管后三引擎复用缓存；非 HLS 直链只 Range 拉头部热
/// CDN/连接，引擎不复用该数据（如实标注，不算分片命中）。
enum ShortDramaSegmentPrefetchPolicy {
    struct Plan: Equatable {
        let maxSegments: Int
        let byteCap: Int
        /// 启动前当前集须持续健康（已首帧、未缓冲、在播）的秒数。
        let healthySecondsRequired: Double
    }

    static func plan(network: ShortDramaNetworkClass) -> Plan? {
        switch network {
        case .wifi:
            return Plan(maxSegments: 3, byteCap: 4 * 1024 * 1024,
                        healthySecondsRequired: 2)
        case .cellular, .unknown:
            return Plan(maxSegments: 1, byteCap: 1024 * 1024,
                        healthySecondsRequired: 3)
        case .lowData:
            return nil
        }
    }

    /// 健康门控判定：首帧已出、未在缓冲、正在播，且健康持续
    /// 时长达标才放行分片预拉。
    static func shouldStart(plan: Plan, hasFirstFrame: Bool,
                            isBuffering: Bool, isPlaying: Bool,
                            healthySeconds: Double) -> Bool {
        hasFirstFrame && !isBuffering && isPlaying
            && healthySeconds >= plan.healthySecondsRequired
    }
}

/// 下一条/下一集预热协调器：去重在途、按网络档位定深度、
/// 解析成功后做连接预热（DNS/TCP/TLS 提前，Range 0-1 探针
/// 零媒体流量，复用既有 ConnectionWarmer）。
final class ShortDramaPrewarmCoordinator {
    typealias Resolve = (ShortDramaFeedItem) async throws -> PlayResult
    typealias Episodes = (ShortDramaFeedItem) async throws
        -> [ShortDramaFeedEpisodeRef]

    private let resolve: Resolve
    private let episodes: Episodes
    weak var delegate: ShortDramaPrewarming?
    /// 闭包形态回调（与 delegate 二选一，闭包优先）。
    var onResolved: ((ShortDramaFeedItem, PlayResult) -> Void)?
    var onNextEpisodeResolved: ((ShortDramaFeedItem, PlayResult) -> Void)?

    private var tasks: [String: Task<Void, Never>] = [:]
    /// 分片预拉并发 1：新目标替换旧目标的等待任务。
    private var segmentTask: Task<Void, Never>?
    private var lastSegmentRequest: (result: PlayResult,
                                     network: ShortDramaNetworkClass)?
    /// 当前集健康探针（FeedModel 注入）：首帧/缓冲/在播。
    var healthProvider: (() -> (hasFirstFrame: Bool, isBuffering: Bool, isPlaying: Bool))?
    /// 分片预拉执行器（可注入单测）；默认走 HLS 本地代理预建会话，
    /// 非 HLS 直链 Range 拉头部（只热连接/CDN，引擎不复用）。
    var segmentPrefetcher: (PlayResult, ShortDramaSegmentPrefetchPolicy.Plan) -> Void = { result, plan in
        if HLSPrefetchProxy.isEligibleHLS(result: result) {
            HLSPrefetchProxy.shared.prewarm(
                result: result, maxSegments: plan.maxSegments,
                byteCap: plan.byteCap)
        } else if let url = URL(string: result.url),
                  url.scheme == "http" || url.scheme == "https" {
            ShortDramaPrewarmCoordinator.pullDirectHead(url: url, headers: result.headers,
                                byteCap: min(plan.byteCap, 512 * 1024))
        }
    }
    /// 取消在途分片预拉（可注入单测）。
    var segmentPrefetchCanceller: () -> Void = {
        HLSPrefetchProxy.shared.cancelPrewarmInFlight()
    }

    /// 非 HLS 直链头部预拉：Range 拉一小段即停，只热连接/CDN
    /// 边缘缓存；数据不进任何引擎缓存，不宣称命中。
    private static func pullDirectHead(url: URL, headers: [String: String],
                                       byteCap: Int) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                             timeoutInterval: 10)
        req.setValue("bytes=0-\(max(byteCap - 1, 0))", forHTTPHeaderField: "Range")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let task = URLSession.shared.dataTask(with: req) { data, _, _ in
            AppLogger.shared.log(
                "SHORT",
                "直链头部预拉 host=\(url.host ?? "-") bytes=\(data?.count ?? 0) reuse=none")
        }
        task.priority = URLSessionTask.lowPriority
        task.resume()
    }

    /// 健康门控后启动分片预拉：等健康持续达标（轮询探针，
    /// 中途卡顿清零重计），超时 20 秒放弃；并发 1，新调度
    /// 取消旧等待。已拉缓存由代理 TTL/接管管理，不在此取消。
    func scheduleSegmentPrefetch(result: PlayResult,
                                 network: ShortDramaNetworkClass = ShortDramaPrewarmCoordinator.currentNetworkClass()) {
        guard let plan = ShortDramaSegmentPrefetchPolicy.plan(network: network),
              !result.url.isEmpty else { return }
        lastSegmentRequest = (result, network)
        segmentTask?.cancel()
        segmentTask = Task { [weak self] in
            guard let self else { return }
            var healthy: Double = 0
            var waited: Double = 0
            while !Task.isCancelled, waited < 20 {
                let h = self.healthProvider?()
                    ?? (hasFirstFrame: true, isBuffering: false, isPlaying: true)
                if ShortDramaSegmentPrefetchPolicy.shouldStart(
                    plan: plan, hasFirstFrame: h.hasFirstFrame,
                    isBuffering: h.isBuffering, isPlaying: h.isPlaying,
                    healthySeconds: healthy) {
                    self.segmentPrefetcher(result, plan)
                    return
                }
                healthy = (h.hasFirstFrame && !h.isBuffering && h.isPlaying)
                    ? healthy + 0.5 : 0
                waited += 0.5
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    /// 当前集卡顿/切条/hide：取消等待与在途分片拉取，
    /// 已拉缓存保留等接管或过期。
    func cancelSegmentPrefetch() {
        segmentTask?.cancel()
        segmentTask = nil
        lastSegmentRequest = nil
        segmentPrefetchCanceller()
    }

    /// 当前集卡顿：取消在途拉取并重新挂健康等待，缓冲恢复且
    /// 健康持续达标后自动续预拉（dwell tick 反复调用只重置
    /// 健康计时，不重复启动拉取）。
    func suspendSegmentPrefetchForBuffering() {
        guard let last = lastSegmentRequest else { return }
        segmentPrefetchCanceller()
        scheduleSegmentPrefetch(result: last.result, network: last.network)
    }

    init(resolve: @escaping Resolve, episodes: @escaping Episodes) {
        self.resolve = resolve
        self.episodes = episodes
    }

    /// 当前网络档位：蜂窝/热点/低数据统一收紧（与首帧竞速
    /// 蜂窝纪律同一判定源）。unknown 按 wifi 档但深度已在
    /// planner 内收紧一档。
    static func currentNetworkClass() -> ShortDramaNetworkClass {
        NetworkPathGate.shared.isExpensiveOrConstrained ? .cellular : .wifi
    }

    /// 纯逻辑深度（单测覆盖）：与 ShortDramaPrefetchPlanner
    /// 同口径——Wi-Fi 详情×2+播放解析×1+封面×6，蜂窝
    /// 详情×1+播放解析×1+封面×3，低数据只封面×1。
    static func depths(network: ShortDramaNetworkClass)
        -> (detail: Int, play: Int, poster: Int) {
        switch network {
        case .wifi: return (2, 1, 6)
        case .cellular, .unknown: return (1, 1, 3)
        case .lowData: return (0, 0, 1)
        }
    }

    /// 预热下一条：封面先行（占位底衬），紧邻下一条做详情+
    /// 播放预解析，再下一条只拉详情备集表（Wi-Fi）。已失败/
    /// 已缓存条目跳过解析（封面仍可预拉）。重复调度同条去重。
    func scheduleNext(items: [ShortDramaFeedItem],
                      currentIndex: Int,
                      failedIDs: Set<String> = [],
                      cachedIDs: Set<String> = [],
                      network: ShortDramaNetworkClass = ShortDramaPrewarmCoordinator.currentNetworkClass()) {
        let depth = Self.depths(network: network)
        guard currentIndex >= 0, currentIndex + 1 < items.count else { return }
        let upcoming = Array(items[(currentIndex + 1)...])

        // 封面占位：提前拉进海报缓存，切条瞬间有底衬不黑屏。
        if depth.poster > 0 {
            PosterImageLoader.shared.prefetch(
                urls: upcoming.prefix(depth.poster).map { $0.item.posterURL })
        }

        var detailBudget = depth.detail
        var playBudget = depth.play
        for item in upcoming {
            if detailBudget <= 0, playBudget <= 0 { break }
            if failedIDs.contains(item.id) || cachedIDs.contains(item.id) {
                continue
            }
            let wantPlay = playBudget > 0
            if wantPlay { playBudget -= 1 }
            if detailBudget > 0 { detailBudget -= 1 }
            schedule(item: item, resolvePlay: wantPlay, isNextEpisode: false, network: network)
        }
    }

    /// 预热下一集：集表已知时直接预解析下一集；集表未知时先
    /// 拉详情（provider 集表缓存命中则零网络）再预解析。
    /// 低数据档不预解析（只靠切集时现解析，避免蜂窝流量）。
    func prewarmNextEpisode(item: ShortDramaFeedItem,
                            knownEpisodes: [ShortDramaFeedEpisodeRef]? = nil,
                            network: ShortDramaNetworkClass = ShortDramaPrewarmCoordinator.currentNetworkClass()) {
        guard Self.depths(network: network).play > 0 else { return }
        let key = "next-episode|\(item.id)|\(item.episodeIndex)"
        guard tasks[key] == nil else { return }
        tasks[key] = Task { [weak self] in
            guard let self else { return }
            defer { self.tasks[key] = nil }
            let refs: [ShortDramaFeedEpisodeRef]
            if let knownEpisodes {
                refs = knownEpisodes
            } else if let fetched = try? await self.episodes(item) {
                refs = fetched
            } else {
                return
            }
            let nextIndex = item.episodeIndex + 1
            guard nextIndex < refs.count, !Task.isCancelled else { return }
            var nextItem = item
            nextItem.episodeIndex = nextIndex
            nextItem.episode = refs[nextIndex].episode
            nextItem.lineName = refs[nextIndex].lineName
            nextItem.resumeSeconds = 0
            guard let result = try? await self.resolve(nextItem),
                  !Task.isCancelled, !result.url.isEmpty else { return }
            ConnectionWarmer.warm(urlString: result.url,
                                  headers: result.headers)
            self.scheduleSegmentPrefetch(result: result, network: network)
            if let onNextEpisodeResolved = self.onNextEpisodeResolved {
                onNextEpisodeResolved(nextItem, result)
            } else {
                self.delegate?.shortDramaPrewarmNextEpisodeResolved(
                    item: nextItem, result: result)
            }
        }
    }

    /// 切条/切集/hide 时取消全部在途预热（已解析进缓存的不受影响）。
    func cancel() {
        for task in tasks.values { task.cancel() }
        tasks = [:]
        cancelSegmentPrefetch()
    }

    private func schedule(item: ShortDramaFeedItem,
                          resolvePlay: Bool,
                          isNextEpisode: Bool,
                          network: ShortDramaNetworkClass) {
        let key = "item|\(item.id)|\(resolvePlay ? "play" : "detail")"
        guard tasks[key] == nil else { return }
        tasks[key] = Task { [weak self] in
            guard let self else { return }
            defer { self.tasks[key] = nil }
            if resolvePlay {
                // 预解析失败不标记失败：可能只是瞬时网络问题，
                // 真滑到时正式解析走失败跳过（与现 FeedModel 一致）。
                guard let result = try? await self.resolve(item),
                      !Task.isCancelled, !result.url.isEmpty else { return }
                ConnectionWarmer.warm(urlString: result.url,
                                      headers: result.headers)
                self.scheduleSegmentPrefetch(result: result, network: network)
                if let onResolved = self.onResolved {
                    onResolved(item, result)
                } else {
                    self.delegate?.shortDramaPrewarmResolved(
                        item: item, result: result)
                }
            } else {
                // 只备详情/集表：provider 集表缓存命中后，滑到时
                // resolve 只剩 play 一步。
                _ = try? await self.episodes(item)
            }
        }
    }
}
