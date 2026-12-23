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
// 纪律：只预解析+连接预热+封面，不预拉媒体分片（不抢当前集
// 带宽/网盘加速会话，与详情竞速纪律一致）；蜂窝/低数据收紧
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
            schedule(item: item, resolvePlay: wantPlay, isNextEpisode: false)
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
    }

    private func schedule(item: ShortDramaFeedItem,
                          resolvePlay: Bool,
                          isNextEpisode: Bool) {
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
