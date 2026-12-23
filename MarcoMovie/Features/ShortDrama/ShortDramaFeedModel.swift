import Combine
import Foundation
import SwiftUI

// MARK: - 播放控制（复用三引擎，不新造播放器）

/// 短剧 Feed 的播放控制层：只持有现有 PlayerSession（三引擎 +
/// 网盘多连接加速都走原有 load 路径，强制硬解设置不被触碰），
/// 负责选引擎、失败兜底换引擎、静音与状态镜像。
/// 详情页的自动播放/竞速/选集抽屉是另一条会话，互不干扰。
@MainActor
final class ShortDramaPlayerController: ObservableObject {
    let session = PlayerSession()

    @Published private(set) var kind: PlayerEngineKind = .avPlayer
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var hasFirstFrame = false
    @Published private(set) var videoSize: CGSize = .zero
    @Published private(set) var isMuted = false

    /// 播完 / 双引擎都失败时回调 Feed 模型（切下一条 / 错误卡）。
    var onEnded: (() -> Void)?
    /// 当前条首帧出画（每代一次）：预热下一条/下一集在此后才启动，不抢首帧带宽。
    var onFirstFrame: (() -> Void)?
    var onFailed: ((String) -> Void)?

    private var currentResult: PlayResult?
    private var currentTitleHint = ""
    private var wantsPlay = false
    private var triedFallback = false
    private var generation = 0
    private var endedGeneration = -1
    private var successRecordedGeneration = -1
    private var handledFailureKind: PlayerEngineKind?
    private var cancellables: Set<AnyCancellable> = []
    /// 首帧看门狗：引擎不报错也不出帧时（2026-12-23 实测 mpv
    /// 兜底后 >60 秒无首帧）超时按失败换引擎/跳条，不无限加载。
    private var firstFrameWatchdog: Task<Void, Never>?
    /// 经系统音量静音（mpv/FS 无公开静音 API）时记下的原音量，
    /// 取消静音/离页时恢复，绝不把用户手机留在静音状态。
    private var volumeBeforeMute: Float?

    var timeline: PlaybackTimeline {
        switch kind {
        case .avPlayer: return session.avEngine.timeline
        case .mpv: return session.mpvEngine.timeline
        case .fsPlayer: return session.fsEngine.timeline
        }
    }

    var positionSeconds: Double { timeline.currentTime }
    var durationSeconds: Double { timeline.duration }
    var wantsToPlay: Bool { wantsPlay }

    /// 加载并（按 autoplay）起播。选引擎走现有
    /// PlayerEngineSelection.preferredKind（HLS→AV、mp4→FS、
    /// 网盘非 HLS→mpv/FS 吃多连接加速、失败记忆跳过坏组合）。
    func load(result: PlayResult, titleHint: String,
              resumeSeconds: Double, autoplay: Bool) {
        generation += 1
        currentResult = result
        currentTitleHint = titleHint
        triedFallback = false
        handledFailureKind = nil
        hasFirstFrame = false
        videoSize = .zero
        wantsPlay = autoplay
        let resume = ShortDramaFeedLogic.resumePosition(saved: resumeSeconds,
                                                        duration: 0)
        startEngine(kind: PlayerEngineSelection.preferredKind(
                        for: result, titleHint: titleHint),
                    result: result, startAt: resume)
    }

    private func startEngine(kind newKind: PlayerEngineKind,
                             result: PlayResult, startAt: Double) {
        kind = newKind
        session.stopInactive(keeping: newKind)
        session.activeURL = result.url
        session.activeKind = newKind
        bindEngine(newKind)
        switch newKind {
        case .avPlayer:
            session.avEngine.load(result: result, startAt: startAt)
        case .mpv:
            session.mpvEngine.load(result: result, startAt: startAt)
        case .fsPlayer:
            session.fsEngine.load(result: result, startAt: startAt)
        }
        applyMute()
        if wantsPlay { play() } else { pause() }
        armFirstFrameWatchdog(kind: newKind)
    }

    private func armFirstFrameWatchdog(kind armedKind: PlayerEngineKind) {
        firstFrameWatchdog?.cancel()
        guard wantsPlay else { return }
        let gen = generation
        firstFrameWatchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, !Task.isCancelled,
                  gen == self.generation, armedKind == self.kind,
                  self.wantsPlay, !self.hasFirstFrame else { return }
            AppLogger.shared.log("SHORT",
                "first-frame watchdog timeout kind=\(armedKind.rawValue)")
            self.handleEngineFailure(message: "首帧超时")
        }
    }

    func play() {
        wantsPlay = true
        applyMute()
        switch kind {
        case .avPlayer: session.avEngine.play()
        case .mpv: session.mpvEngine.play()
        case .fsPlayer: session.fsEngine.play()
        }
    }

    func pause() {
        wantsPlay = false
        switch kind {
        case .avPlayer: session.avEngine.pause()
        case .mpv: session.mpvEngine.pause()
        case .fsPlayer: session.fsEngine.pause()
        }
    }

    func seek(to seconds: Double) {
        switch kind {
        case .avPlayer: session.avEngine.seek(to: seconds)
        case .mpv: session.mpvEngine.seek(to: seconds)
        case .fsPlayer: session.fsEngine.seek(to: seconds)
        }
    }

    /// 彻底停止拉流（离页/刷新换页时），不留后台僵尸下载抢带宽。
    func stop() {
        firstFrameWatchdog?.cancel()
        wantsPlay = false
        generation += 1
        currentResult = nil
        session.stopAll()
        restoreSystemVolume()
        isPlaying = false
        isBuffering = false
        hasFirstFrame = false
        videoSize = .zero
    }

    // MARK: 静音

    func setMuted(_ muted: Bool) {
        isMuted = muted
        applyMute()
    }

    /// 三引擎静音（2026-12-23 真机反馈按了没静音，根因修复）：
    /// AV 原生 player.isMuted、mpv 原生 mute 属性；FS 运行时无
    /// volume 符号，走系统音量（SystemVolume 已修 MPVolumeView
    /// 挂 window，旧实现不在层级改滑杆不生效）。切条/切集
    /// load 与切引擎 startEngine、play 都重调本方法，静音状态
    /// 跨条目/引擎保持；取消静音恢复系统音量原值。
    private func applyMute() {
        session.avEngine.player.isMuted = isMuted
        session.mpvEngine.setMuted(isMuted)
        if kind == .fsPlayer {
            if isMuted {
                if volumeBeforeMute == nil {
                    volumeBeforeMute = SystemVolume.value
                }
                SystemVolume.set(0)
            } else {
                restoreSystemVolume()
            }
        } else {
            restoreSystemVolume()
        }
        AppLogger.shared.log(
            "SHORT",
            "mute applied kind=\(kind.rawValue) muted=\(isMuted) avMuted=\(session.avEngine.player.isMuted) mpvMuted=\(session.mpvEngine.isMuted) sysVol=\(String(format: "%.2f", SystemVolume.value))")
    }

    /// 切 Tab/离开 Feed 时恢复系统音量（静音偏好保留，回来续播时再压下）。
    func suspendMute() { restoreSystemVolume() }
    func resumeMute() { applyMute() }

    private func restoreSystemVolume() {
        guard let previous = volumeBeforeMute else { return }
        volumeBeforeMute = nil
        // 用户在静音期间自己调过音量（当前非 0）就不覆盖他的选择。
        if SystemVolume.value == 0 {
            SystemVolume.set(previous)
        }
    }

    // MARK: 引擎状态镜像

    private func bindEngine(_ boundKind: PlayerEngineKind) {
        cancellables.removeAll()
        let gen = generation
        func handle(state: PlayerState) {
            guard gen == generation, boundKind == kind else { return }
            switch state {
            case .ended:
                guard endedGeneration != gen else { return }
                endedGeneration = gen
                onEnded?()
            case .failed(let message):
                handleEngineFailure(message: message)
            default:
                break
            }
        }
        func handle(firstFrame: Bool) {
            guard gen == generation, boundKind == kind else { return }
            hasFirstFrame = firstFrame
            if firstFrame { firstFrameWatchdog?.cancel() }
            if firstFrame, successRecordedGeneration != gen,
               let result = currentResult {
                successRecordedGeneration = gen
                EngineFailureMemory.recordSuccess(kind: boundKind, result: result)
                onFirstFrame?()
            }
        }
        switch boundKind {
        case .avPlayer:
            let engine = session.avEngine
            engine.$state.dropFirst().sink { handle(state: $0) }.store(in: &cancellables)
            engine.$isPlaying.sink { [weak self] in self?.isPlaying = $0 }
                .store(in: &cancellables)
            engine.$isBuffering.sink { [weak self] in self?.isBuffering = $0 }
                .store(in: &cancellables)
            engine.$hasFirstFrame.sink { handle(firstFrame: $0) }
                .store(in: &cancellables)
            engine.$videoSize.sink { [weak self] in self?.videoSize = $0 }
                .store(in: &cancellables)
        case .mpv:
            let engine = session.mpvEngine
            engine.$state.dropFirst().sink { handle(state: $0) }.store(in: &cancellables)
            engine.$isPlaying.sink { [weak self] in self?.isPlaying = $0 }
                .store(in: &cancellables)
            engine.$isBuffering.sink { [weak self] in self?.isBuffering = $0 }
                .store(in: &cancellables)
            engine.$hasFirstFrame.sink { handle(firstFrame: $0) }
                .store(in: &cancellables)
            engine.$videoSize.sink { [weak self] in self?.videoSize = $0 }
                .store(in: &cancellables)
        case .fsPlayer:
            let engine = session.fsEngine
            engine.$state.dropFirst().sink { handle(state: $0) }.store(in: &cancellables)
            engine.$isPlaying.sink { [weak self] in self?.isPlaying = $0 }
                .store(in: &cancellables)
            engine.$isBuffering.sink { [weak self] in self?.isBuffering = $0 }
                .store(in: &cancellables)
            engine.$hasFirstFrame.sink { handle(firstFrame: $0) }
                .store(in: &cancellables)
            engine.$videoSize.sink { [weak self] in self?.videoSize = $0 }
                .store(in: &cancellables)
        }
    }

    /// 引擎失败先按现有规则兜底换一次引擎（AV 不支持的容器
    /// mpv↔FS 互兜、绝不落 AV 黑屏），双失败才上报 Feed 层。
    private func handleEngineFailure(message: String) {
        guard let result = currentResult,
              handledFailureKind != kind else { return }
        handledFailureKind = kind
        EngineFailureMemory.recordFailure(
            kind: kind, result: result,
            persistent: EngineFailureMemory.isPersistentFailureMessage(message))
        if !triedFallback {
            let fallback = PlayerEngineSelection.fallbackKind(
                from: kind, for: result, titleHint: currentTitleHint)
            if fallback != kind {
                triedFallback = true
                AppLogger.shared.log(
                    "SHORT",
                    "engine fallback \(kind.rawValue)->\(fallback.rawValue) index-only")
                startEngine(kind: fallback, result: result,
                            startAt: positionSeconds)
                return
            }
        }
        onFailed?(message)
    }
}

// MARK: - Feed 模型

@MainActor
final class ShortDramaFeedModel: ObservableObject {
    enum FeedState: Equatable {
        case idle
        case loading
        case ready
        case empty
        case failed(String)
    }

    @Published private(set) var feedState: FeedState = .idle
    @Published private(set) var items: [ShortDramaFeedItem] = []
    @Published private(set) var currentIndex = 0
    @Published private(set) var isResolving = false
    @Published private(set) var itemError: String?
    @Published private(set) var toast: String?
    @Published private(set) var favoriteIDs: Set<String> = []
    @Published private(set) var episodePanelRefs: [ShortDramaFeedEpisodeRef] = []
    @Published private(set) var episodePanelLoading = false
    @Published private(set) var episodePanelError: String?
    @Published private(set) var isRefreshing = false
    /// 来源筛选（全部/只看插件源/只看某源）；左上切源钮
    /// 点开选择 sheet 切换（第二行来源名下拉已去掉，重复）。
    @Published private(set) var sourceFilter: ShortDramaFeedLogic.SourceFilter = .all
    /// 顶部频道：推荐（__all__）/ 追剧（__favorites__）/ 供给真实
    /// typeName 题材频道（无供给不预置，见 availableChannels）。
    @Published private(set) var channel: String =
        ShortDramaPosterBrowseLogic.channelAll

    /// 供给真实题材频道（typeName 去重、形态词剔除）。
    var availableChannels: [String] {
        ShortDramaPosterBrowseLogic.channels(items: allLoadedItems)
    }

    /// 展示子集 = 频道 ∩ 来源筛选，保供给序。
    private func displayItems(from all: [ShortDramaFeedItem],
                              channel: String,
                              sourceFilter: ShortDramaFeedLogic.SourceFilter)
        -> [ShortDramaFeedItem] {
        let bySource = ShortDramaFeedLogic.filtered(all, by: sourceFilter)
        let favoriteIDs = channel
            == ShortDramaPosterBrowseLogic.channelFavorites
            ? Set(all.filter { actions.isFavorite($0) }.map(\.id))
            : []
        return ShortDramaPosterBrowseLogic.filter(
            items: bySource, channel: channel, sourceId: nil,
            query: "", favoriteIDs: favoriteIDs)
    }

    func applyChannel(_ newChannel: String) {
        guard newChannel != channel else { return }
        let subset = displayItems(from: allLoadedItems,
                                  channel: newChannel,
                                  sourceFilter: sourceFilter)
        guard !subset.isEmpty else {
            showToast(newChannel
                == ShortDramaPosterBrowseLogic.channelFavorites
                ? "还没有追剧的短剧，点右侧爱心追一部"
                : "这个频道暂时没有短剧")
            return
        }
        recordCurrentProgress()
        lockMachine.resetToRecommend()
        playbackMode = .recommend
        channel = newChannel
        items = subset
        currentIndex = 0
        failedIndices = []
        consecutiveAutoSkips = 0
        userPaused = false
        refreshFavoriteMirror()
        playCurrent(manual: false)
    }
    /// 播放模式：推荐（上下滑切不同短剧）/ 剧集（停留锁定后
    /// 上下滑切同剧集）。状态机纯逻辑见 ShortDramaSeriesLockMachine。
    @Published private(set) var playbackMode: ShortDramaPlaybackMode = .recommend
    /// 本会话已看集（播完或看至九成后切走才记；历史只存最后一集，
    /// 按「小于最后集即已看」会把跳集误标，故不借用该口径）。
    /// key 为 Feed 条目 id，value 为 0 基集下标集合。
    @Published private(set) var watchedEpisodes: [String: Set<Int>] = [:]
    /// 未筛选的已加载条目全集，筛选只改展示子集不丢供给。
    private var allLoadedItems: [ShortDramaFeedItem] = []
    private var lockMachine = ShortDramaSeriesLockMachine()
    /// 集表内存缓存（选集面板/切集/预取共用）；只含集引用，
    /// 不含解析结果，失败不缓存。
    private var episodeRefsCache: [String: [ShortDramaFeedEpisodeRef]] = [:]
    private var episodeRefsInFlight: [String: Task<[ShortDramaFeedEpisodeRef], Error>] = [:]
    private var dwellTickTask: Task<Void, Never>?
    private var lastDwellTickAt: Date?

    var isSeriesMode: Bool { playbackMode == .series }

    /// 左上角返回钮显隐：锁定（剧集模式，等同新页面）才
    /// 出现并占左上位置，未锁定时左上是切源钮
    /// （2026-12-23 21:50 用户澄清，右上角不放返回钮）。
    var showsSeriesExitButton: Bool { isSeriesMode }

    /// 已加载条目里出现过的来源（去重保序），供筛选菜单。
    var availableSources: [SourceConfig] {
        var seen = Set<UUID>(); var result: [SourceConfig] = []
        for item in allLoadedItems where !seen.contains(item.source.id) {
            seen.insert(item.source.id); result.append(item.source)
        }
        return result
    }

    func applySourceFilter(_ filter: ShortDramaFeedLogic.SourceFilter) {
        guard filter != sourceFilter else { return }
        let subset = displayItems(from: allLoadedItems,
                                  channel: channel, sourceFilter: filter)
        guard !subset.isEmpty else {
            showToast("当前已加载条目里没有这个来源，往下滑加载更多再试")
            return
        }
        recordCurrentProgress()
        lockMachine.resetToRecommend()
        playbackMode = .recommend
        sourceFilter = filter
        items = subset
        currentIndex = 0
        failedIndices = []
        consecutiveAutoSkips = 0
        userPaused = false
        refreshFavoriteMirror()
        playCurrent(manual: false)
    }

    let player = ShortDramaPlayerController()
    private let provider: ShortDramaFeedProviding
    let actions: ShortDramaActions

    private var nextCursor: String?
    private var failedIndices: Set<Int> = []
    /// 解析结果内存缓存（key 含集 id）。可能含 ticket/直链：
    /// 只存内存、容量封顶、失败即淘汰重解析，绝不落盘/进日志。
    private var resolvedCache: [String: PlayResult] = [:]
    private var resolvedCacheOrder: [String] = []
    private var generation = 0
    private var consecutiveAutoSkips = 0
    private var userPaused = false
    private var lastNavigationWasManual = false
    private var wasPlayingBeforeHide = false
    private var isHidden = false
    private var loadTask: Task<Void, Never>?
    private var resolveTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    /// 线C预热协调器：首帧后预解析下一条/下一集+封面预取+连接预热。
    private var prewarm: ShortDramaPrewarmCoordinator?
    private var toastTask: Task<Void, Never>?
    private var lastAutoLoadAt: Date?
    private var playerChangeCancellable: AnyCancellable?

    init(provider: ShortDramaFeedProviding,
         actions: ShortDramaActions = .live) {
        self.provider = provider
        self.actions = actions
        // 嵌套 ObservableObject 状态转发：否则 hasFirstFrame/isBuffering
        // 变化不触发 Feed 视图重算，加载浮层卡死（2026-12-23 实测）。
        playerChangeCancellable = player.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        player.onFirstFrame = { [weak self] in
            guard let self else { return }
            AppLogger.shared.log(
                "SHORT", "first frame index=\(currentIndex) episode=\((currentItem?.episodeIndex ?? 0) + 1) series=\(isSeriesMode)")
            schedulePrefetch()
        }
        // 线C接线：预热协调器（解析/集表走 provider，含其去重+短缓存；
        // 结果只进本模型内存 resolvedCache，不落盘不进日志）。
        let coordinator = ShortDramaPrewarmCoordinator(
            resolve: { try await provider.resolvePlayable($0) },
            episodes: { try await provider.episodes(for: $0) })
        coordinator.onResolved = { [weak self] item, result in
            self?.storeCache(result, for: item)
        }
        coordinator.onNextEpisodeResolved = { [weak self] item, result in
            self?.storeCache(result, for: item)
        }
        prewarm = coordinator
        // 线C接线：快照 SWR 后台刷新/慢源后补合并（不重置当前条）。
        if let live = provider as? ShortDramaLiveProvider {
            live.onBackgroundPage = { [weak self] page in
                self?.mergeBackgroundPage(page)
            }
        }
        player.onEnded = { [weak self] in self?.handleEnded() }
        player.onFailed = { [weak self] _ in
            guard let self else { return }
            // 手动滑到的条引擎失败也停错误卡，不把用户自动甩走。
            handleItemFailure(message: "这一集暂时播不了",
                              manual: lastNavigationWasManual)
        }
        startDwellTicking()
    }

    /// 停留锁定计时：约 0.5 秒一 tick 喂状态机。只在推荐模式、
    /// 前台可见、无错误且真正在播时累计（判定细节在状态机内）；
    /// 剧集模式 tick 只同步集号/总集数，不重复触发锁定。
    private func startDwellTicking() {
        dwellTickTask?.cancel()
        dwellTickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                self.dwellTick()
            }
        }
    }

    private func dwellTick() {
        let now = Date()
        let delta = lastDwellTickAt.map { now.timeIntervalSince($0) } ?? 0
        lastDwellTickAt = now
        guard feedState == .ready, !isHidden, itemError == nil,
              let item = currentItem else { return }
        let trigger = lockMachine.observeTick(
            itemID: item.id, episodeIndex: item.episodeIndex,
            totalEpisodes: item.totalEpisodes,
            deltaSeconds: delta,
            positionSeconds: player.positionSeconds,
            durationSeconds: player.durationSeconds,
            isPlaying: player.isPlaying && player.wantsToPlay,
            hasFirstFrame: player.hasFirstFrame,
            isBuffering: player.isBuffering)
        if let trigger {
            enterSeriesMode(trigger: trigger)
        }
    }

    var currentItem: ShortDramaFeedItem? {
        items.indices.contains(currentIndex) ? items[currentIndex] : nil
    }

    /// 当前条集号/总集数同步回全集列表：分页追加与来源筛选
    /// 都从 allLoadedItems 重建展示子集，不同步会把剧集模式
    /// 当前集重置成供给层首集。
    private func syncAllLoadedCurrent() {
        guard let item = currentItem,
              let index = allLoadedItems.firstIndex(where: { $0.id == item.id })
        else { return }
        allLoadedItems[index] = item
    }

    var isFavoriteCurrent: Bool {
        guard let currentItem else { return false }
        return favoriteIDs.contains(currentItem.id)
    }

    // MARK: 加载 / 刷新 / 分页

    func startIfNeeded() {
        switch feedState {
        case .idle:
            loadFirstPage()
        case .empty, .failed:
            // 去导入源/修网络后回来自动重试，但节流防切 Tab 反复拉源。
            if let lastAutoLoadAt,
               Date().timeIntervalSince(lastAutoLoadAt) < 60 { return }
            lastAutoLoadAt = Date()
            loadFirstPage()
        case .loading, .ready:
            return
        }
    }

    func refresh() {
        guard !isRefreshing else { return }
        // 用户主动刷新绕过供给快照走网络首批（线C forceRefreshNextLoad）。
        if let live = provider as? ShortDramaLiveProvider {
            live.forceRefreshNextLoad = true
        }
        isRefreshing = true
        loadFirstPage(keepPosition: true)
    }

    private func loadFirstPage(keepPosition: Bool = false) {
        feedState = items.isEmpty ? .loading : feedState
        let keepID = keepPosition ? currentItem?.id : nil
        let keepItem = keepPosition ? currentItem : nil
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let page = try await provider.loadFeed(cursor: nil)
                guard !Task.isCancelled else { return }
                isRefreshing = false
                nextCursor = page.nextCursor
                failedIndices = []
                consecutiveAutoSkips = 0
                if page.items.isEmpty {
                    allLoadedItems = []
                    items = []
                    currentIndex = 0
                    lockMachine.resetToRecommend()
                    playbackMode = .recommend
                    feedState = .empty
                    player.stop()
                    return
                }
                let wasReady = feedState == .ready
                allLoadedItems = page.items
                items = displayItems(from: page.items, channel: channel,
                                     sourceFilter: sourceFilter)
                if items.isEmpty {
                    items = page.items; sourceFilter = .all
                    channel = ShortDramaPosterBrowseLogic.channelAll
                }
                feedState = .ready
                if let keepID, let index = items.firstIndex(where: { $0.id == keepID }) {
                    currentIndex = index
                } else {
                    currentIndex = 0
                }
                AppLogger.shared.log("SHORT", "feed loaded count=\(items.count) firstSource=\(items.first?.source.name ?? "-") pluginItems=\(items.filter { $0.source.kind == .hgPlugin }.count)")
                refreshFavoriteMirror()
                // 刷新后当前条没变且在播：不重载打断，只更新供给顺序。
                if wasReady, keepID != nil, keepID == currentItem?.id,
                   itemError == nil {
                    // 保留正在播的集号/线路，不让刷新把剧集模式
                    // 当前集重置成供给层的首集标签。
                    if let keepItem {
                        items[currentIndex] = keepItem
                    }
                    loadMoreIfNeeded()
                    return
                }
                // 整页供给替换：回推荐模式重新按停留判定，
                // 不把上一页的剧集锁定带到新条目上。
                lockMachine.resetToRecommend()
                playbackMode = .recommend
                playCurrent(manual: false)
            } catch {
                guard !Task.isCancelled else { return }
                isRefreshing = false
                AppLogger.shared.log("SHORT", "feed load failed")
                if items.isEmpty {
                    feedState = .failed("短剧暂时加载不出来，检查一下网络或源是否可用。")
                } else {
                    showToast("刷新失败，先看现在的")
                }
            }
        }
    }

    private func loadMoreIfNeeded() {
        guard ShortDramaFeedLogic.shouldLoadMore(
                current: currentIndex, count: items.count,
                hasCursor: nextCursor != nil),
              let cursor = nextCursor else { return }
        nextCursor = nil
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let page = try await provider.loadFeed(cursor: cursor)
                guard !Task.isCancelled else { return }
                let merged = ShortDramaFeedLogic.merged(existing: allLoadedItems,
                                                        page: page.items)
                allLoadedItems = merged.items
                items = displayItems(from: merged.items, channel: channel,
                                     sourceFilter: sourceFilter)
                nextCursor = page.nextCursor
                AppLogger.shared.log(
                    "SHORT", "feed page appended added=\(merged.added) total=\(items.count)")
            } catch {
                guard !Task.isCancelled else { return }
                // 分页失败不打断当前播放，滑到底时用户可下拉刷新。
                AppLogger.shared.log("SHORT", "feed page load failed")
            }
        }
    }

    /// 后台页合并（快照 SWR 刷新/慢源后补）：只追加新条目，
    /// 不重置 currentIndex/播放模式/正在播的集；当前条按 id
    /// 在新展示子集里重新定位（合并是超集，必能找到）。
    private func mergeBackgroundPage(_ page: ShortDramaFeedPage) {
        guard !page.items.isEmpty else { return }
        let currentID = currentItem?.id
        let merged = ShortDramaFeedLogic.merged(existing: allLoadedItems,
                                                page: page.items)
        guard merged.added > 0 else { return }
        allLoadedItems = merged.items
        let subset = displayItems(from: merged.items, channel: channel,
                                  sourceFilter: sourceFilter)
        items = subset.isEmpty ? merged.items : subset
        if subset.isEmpty {
            sourceFilter = .all
            channel = ShortDramaPosterBrowseLogic.channelAll
        }
        if let currentID,
           let index = items.firstIndex(where: { $0.id == currentID }) {
            currentIndex = index
        }
        if feedState != .ready { feedState = .ready }
        AppLogger.shared.log(
            "SHORT", "background page merged added=\(merged.added) total=\(items.count) index=\(currentIndex)")
    }

    // MARK: 切条 / 切集 / 进出剧集模式

    /// 上下滑统一入口：推荐模式切不同短剧，剧集模式切同剧
    /// 上一集/下一集。direction +1 = 上滑（下一），-1 = 下滑。
    func handleSwipe(direction: Int) {
        guard direction != 0, currentItem != nil else { return }
        if isSeriesMode {
            switch lockMachine.seriesSwipeAction(direction: direction) {
            case .goToEpisode(let target):
                goToEpisode(target, manual: true)
            case .alreadyFirst:
                showToast("已是第一集")
            case .alreadyLatest:
                showToast("已是最新集 · 点左上角返回回推荐")
            case .needEpisodeList:
                // 总集数未知：拉集表确认有没有下一集再切，
                // 拉取期间不把用户甩去别的剧。
                let requestedID = currentItem?.id
                let requestedEpisode = currentItem?.episodeIndex
                Task { [weak self] in
                    guard let self, let item = currentItem,
                          item.id == requestedID,
                          item.episodeIndex == requestedEpisode,
                          isSeriesMode else { return }
                    if let refs = await ensureEpisodeRefs(for: item),
                       refs.indices.contains(item.episodeIndex + 1) {
                        goToEpisode(item.episodeIndex + 1, manual: true)
                    } else if currentItem?.id == requestedID {
                        showToast("已是最新集 · 点左上角返回回推荐")
                    }
                }
            }
            return
        }
        let target = currentIndex + direction
        guard items.indices.contains(target) else {
            if direction > 0 { showToast("已经是最后一条了") }
            return
        }
        move(to: target)
    }

    /// 手势切条入口（manual=true：滑到已失败条停在错误卡给重试）。
    /// 只在推荐模式使用；剧集模式上下滑走 handleSwipe 切集。
    func move(to index: Int, manual: Bool = true) {
        guard items.indices.contains(index), index != currentIndex else { return }
        markWatchedIfNearEnd()
        recordCurrentProgress()
        currentIndex = index
        AppLogger.shared.log("SHORT", "moved index=\(index) source=\(currentItem?.source.name ?? "-")")
        lastNavigationWasManual = manual
        userPaused = false
        consecutiveAutoSkips = 0
        if let item = currentItem {
            lockMachine.beginRecommendItem(
                itemID: item.id, episodeIndex: item.episodeIndex,
                totalEpisodes: item.totalEpisodes)
        }
        refreshFavoriteMirror()
        playCurrent(manual: manual)
        loadMoreIfNeeded()
    }

    func skipCurrent() {
        if isSeriesMode {
            handleSwipe(direction: 1)
            return
        }
        if let next = ShortDramaFeedLogic.nextPlayableIndex(
            after: currentIndex, count: items.count, failed: failedIndices) {
            move(to: next)
        } else {
            showToast("已经是最后一条了")
        }
    }

    func retryCurrent() {
        failedIndices.remove(currentIndex)
        if let currentItem {
            evictCache(for: currentItem)
        }
        itemError = nil
        lockMachine.resetDwell()
        userPaused = false
        playCurrent(manual: true)
    }

    /// 进入剧集模式（停留锁定/选集/海报选片/通栏首点共用）：
    /// 静默处理不弹提示（2026-12-23 用户决定，参考红果），
    /// 唯一可见变化是左上角切源钮换成返回钮；预拉集表补总集数
    /// 并预解析下一集。
    func enterSeriesMode(trigger: ShortDramaLockTrigger) {
        guard let item = currentItem else { return }
        lockMachine.lock(itemID: item.id, feedIndex: currentIndex,
                         episodeIndex: item.episodeIndex,
                         totalEpisodes: item.totalEpisodes)
        playbackMode = .series
        AppLogger.shared.log(
            "SHORT", "series lock trigger=\(trigger) episode=\(item.episodeIndex + 1)")
        preloadEpisodeRefsAndNext()
    }

    /// 退出剧集模式回推荐流原位置：当前集继续播不打断，
    /// 此后上下滑恢复切不同短剧；同集不再自动重锁（状态机抑制）。
    func exitSeriesMode() {
        guard isSeriesMode else { return }
        lockMachine.exitSeries()
        playbackMode = .recommend
        AppLogger.shared.log("SHORT", "series exit index=\(currentIndex)")
        // 静默退出：返回钮消失即反馈，不弹提示、不打断播放。
        schedulePrefetch()
    }

    /// 海报选片点选某剧：直接进入该剧剧集模式播放。已在 Feed
    /// 里的用 Feed 内条目（保留当前集进度）；不在的插入当前
    /// 位置，退出剧集后推荐流从这部剧继续刷。
    func enterSeriesFromPosterPick(_ picked: ShortDramaFeedItem,
                                   episodeIndex: Int? = nil) {
        isHidden = false
        userPaused = false
        // 已加载过的剧（含被来源筛选挡在展示子集外的）用原条目，
        // 不重复插入同一部剧。
        if allLoadedItems.contains(where: {
            $0.source.id == picked.source.id && $0.item.id == picked.item.id
        }) {
            if !items.contains(where: {
                $0.source.id == picked.source.id && $0.item.id == picked.item.id
            }) {
                sourceFilter = .all
                channel = ShortDramaPosterBrowseLogic.channelAll
                items = allLoadedItems
            }
            if let index = items.firstIndex(where: {
                $0.source.id == picked.source.id && $0.item.id == picked.item.id
            }) {
                if index != currentIndex {
                    // 先回推荐再切条，避免切条被当成剧集模式内动作。
                    lockMachine.resetToRecommend()
                    playbackMode = .recommend
                    move(to: index)
                }
                enterSeriesMode(trigger: .posterPick)
                if let episodeIndex,
                   episodeIndex != currentItem?.episodeIndex {
                    goToEpisode(episodeIndex, manual: true)
                }
                return
            }
        }
        markWatchedIfNearEnd()
        recordCurrentProgress()
        var picked = picked
        if let episodeIndex {
            // 信息页选集直达：集表未到时以 episodeIndex 解析
            // （provider 集表缓存+按下标取集），不先播首集再跳。
            picked.episodeIndex = episodeIndex
            picked.episode = nil
            picked.resumeSeconds = 0
        }
        let insertAt = min(currentIndex, allLoadedItems.count)
        allLoadedItems.insert(picked, at: insertAt)
        // 选片是明确选择：来源筛选让位，保证退出剧集后
        // 推荐流里能刷到这部剧及其后条目。
        sourceFilter = .all
        channel = ShortDramaPosterBrowseLogic.channelAll
        items = allLoadedItems
        currentIndex = insertAt
        feedState = .ready
        failedIndices = []
        consecutiveAutoSkips = 0
        lastNavigationWasManual = true
        lockMachine.resetToRecommend()
        playbackMode = .recommend
        refreshFavoriteMirror()
        playCurrent(manual: true)
        enterSeriesMode(trigger: .posterPick)
    }

    /// 海报选片兜底网格数据：已加载条目按剧去重保序。
    var posterPickerItems: [ShortDramaFeedItem] {
        var seen = Set<String>()
        return allLoadedItems.filter { item in
            let key = "\(item.source.id.uuidString)|\(item.item.id)"
            return seen.insert(key).inserted
        }
    }

    /// 选集面板手动选集：进/保持剧集模式（明确兴趣），
    /// 此后上下滑切集，退出入口在底部剧集徽标旁。
    func selectEpisode(_ ref: ShortDramaFeedEpisodeRef) {
        guard currentItem != nil else { return }
        let wasSeries = isSeriesMode
        applyEpisodeRef(ref, manual: true)
        if wasSeries {
            lockMachine.episodeChanged(
                episodeIndex: ref.index,
                totalEpisodes: currentItem?.totalEpisodes)
        } else {
            enterSeriesMode(trigger: .manualSelection)
        }
    }

    /// 信息页选集直达（0 基）：集表已知直接选集，未知先锁定
    /// 剧集模式再拉集表切集（goToEpisode 兜底）。
    func selectEpisodeIndex(_ index: Int) {
        guard let item = currentItem, index >= 0 else { return }
        let refs = episodeRefsCache[item.id] ?? episodePanelRefs
        if let ref = refs.first(where: { $0.index == index }) {
            selectEpisode(ref)
            return
        }
        if !isSeriesMode {
            enterSeriesMode(trigger: .manualSelection)
        }
        goToEpisode(index, manual: true)
    }

    /// 切到同剧某集（上下滑/播完自动下一集）：集表已缓存直接
    /// 切，未缓存先拉集表；确认没有该集时按最新集提示。
    private func goToEpisode(_ target: Int, manual: Bool) {
        guard let item = currentItem, target >= 0 else { return }
        if let refs = episodeRefsCache[item.id],
           let ref = refs.first(where: { $0.index == target }) {
            applyEpisodeRef(ref, manual: manual)
            lockMachine.episodeChanged(episodeIndex: target,
                                       totalEpisodes: refs.count)
            return
        }
        let requestedID = item.id
        let requestedEpisode = item.episodeIndex
        Task { [weak self] in
            guard let self, let current = currentItem,
                  current.id == requestedID,
                  current.episodeIndex == requestedEpisode else { return }
            guard let refs = await ensureEpisodeRefs(for: current),
                  let ref = refs.first(where: { $0.index == target }) else {
                if currentItem?.id == requestedID {
                    showToast("已是最新集 · 点左上角返回回推荐")
                }
                return
            }
            guard currentItem?.id == requestedID,
                  currentItem?.episodeIndex == requestedEpisode else { return }
            applyEpisodeRef(ref, manual: manual)
            lockMachine.episodeChanged(episodeIndex: target,
                                       totalEpisodes: refs.count)
        }
    }

    private func applyEpisodeRef(_ ref: ShortDramaFeedEpisodeRef,
                                 manual: Bool) {
        guard var item = currentItem else { return }
        markWatchedIfNearEnd()
        recordCurrentProgress()
        item.episodeIndex = ref.index
        item.episode = ref.episode
        item.lineName = ref.lineName ?? item.lineName
        if let refs = episodeRefsCache[item.id], !refs.isEmpty {
            item.totalEpisodes = refs.count
        } else if item.totalEpisodes == nil, !episodePanelRefs.isEmpty {
            item.totalEpisodes = episodePanelRefs.count
        }
        item.resumeSeconds = 0
        items[currentIndex] = item
        syncAllLoadedCurrent()
        failedIndices.remove(currentIndex)
        userPaused = false
        lastNavigationWasManual = manual
        playCurrent(manual: manual)
    }

    /// 拉集表（带内存缓存与在途合并）；成功后补当前条总集数。
    /// 返回 nil 表示拉取失败或集表为空，调用方按无下一集兜底。
    @discardableResult
    private func ensureEpisodeRefs(for item: ShortDramaFeedItem) async
        -> [ShortDramaFeedEpisodeRef]? {
        if let cached = episodeRefsCache[item.id], !cached.isEmpty {
            return cached
        }
        let task: Task<[ShortDramaFeedEpisodeRef], Error>
        if let inFlight = episodeRefsInFlight[item.id] {
            task = inFlight
        } else {
            let provider = self.provider
            task = Task { try await provider.episodes(for: item) }
            episodeRefsInFlight[item.id] = task
        }
        let refs = try? await task.value
        episodeRefsInFlight[item.id] = nil
        guard let refs, !refs.isEmpty else { return nil }
        episodeRefsCache[item.id] = refs
        if currentItem?.id == item.id {
            items[currentIndex].totalEpisodes = refs.count
            syncAllLoadedCurrent()
            lockMachine.updateTotalEpisodes(refs.count)
            if episodePanelRefs.isEmpty {
                episodePanelRefs = refs
            }
        }
        return refs
    }

    /// 锁定后预拉集表 + 预解析下一集，让第一次上滑切集不等网络。
    private func preloadEpisodeRefsAndNext() {
        guard let item = currentItem else { return }
        Task { [weak self] in
            guard let self else { return }
            _ = await ensureEpisodeRefs(for: item)
            guard currentItem?.id == item.id, isSeriesMode else { return }
            schedulePrefetch()
        }
    }

    func loadEpisodePanelRefs() {
        guard let item = currentItem else { return }
        episodePanelError = nil
        if let cached = episodeRefsCache[item.id], !cached.isEmpty {
            episodePanelRefs = cached
            episodePanelLoading = false
        } else {
            episodePanelLoading = true
            episodePanelRefs = []
        }
        let requestedID = item.id
        Task { [weak self] in
            guard let self else { return }
            // 面板打开时刷新一次集表（新集上线能看到），
            // 已有缓存先展示不闪空，刷新失败保留缓存不报错。
            do {
                let episodes = try await provider.episodes(for: item)
                guard currentItem?.id == requestedID else { return }
                episodePanelLoading = false
                if episodes.isEmpty {
                    if episodePanelRefs.isEmpty {
                        episodePanelError = "这部剧没有返回集表"
                    }
                } else {
                    episodeRefsCache[requestedID] = episodes
                    episodePanelRefs = episodes
                    items[currentIndex].totalEpisodes = episodes.count
                    syncAllLoadedCurrent()
                    lockMachine.updateTotalEpisodes(episodes.count)
                }
            } catch {
                guard currentItem?.id == requestedID else { return }
                episodePanelLoading = false
                if episodePanelRefs.isEmpty {
                    episodePanelError = "集表加载失败，稍后再试"
                }
            }
        }
    }

    /// 切走当前集时若已看至九成，记为已看（选集面板标记）。
    private func markWatchedIfNearEnd() {
        guard let item = currentItem, player.hasFirstFrame,
              player.durationSeconds > 0,
              player.positionSeconds / player.durationSeconds >= 0.9
        else { return }
        watchedEpisodes[item.id, default: []].insert(item.episodeIndex)
    }

    func isWatched(episodeIndex: Int) -> Bool {
        guard let item = currentItem else { return false }
        return watchedEpisodes[item.id]?.contains(episodeIndex) ?? false
    }

    // MARK: 播放当前条

    private func playCurrent(manual: Bool) {
        guard let item = currentItem else { return }
        lockMachine.beginRecommendItem(
            itemID: item.id, episodeIndex: item.episodeIndex,
            totalEpisodes: item.totalEpisodes)
        generation += 1
        let gen = generation
        itemError = nil
        isResolving = true
        resolveTask?.cancel()
        prefetchTask?.cancel()
        prewarm?.cancel()
        // 预热等当前条首帧出画后由 onFirstFrame 触发，不抢首帧带宽。
        if let cached = cachedResult(for: item) {
            isResolving = false
            player.load(result: cached, titleHint: titleHint(for: item),
                        resumeSeconds: item.resumeSeconds, autoplay: !isHidden && !userPaused)
            if isHidden && !userPaused { wasPlayingBeforeHide = true }
            return
        }
        resolveTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await provider.resolvePlayable(item)
                guard !Task.isCancelled, gen == generation else { return }
                isResolving = false
                guard !result.url.isEmpty else {
                    handleItemFailure(message: "这一集暂时播不了", manual: manual)
                    return
                }
                storeCache(result, for: item)
                consecutiveAutoSkips = 0
                player.load(result: result, titleHint: titleHint(for: item),
                            resumeSeconds: item.resumeSeconds,
                            autoplay: !isHidden && !userPaused)
                if isHidden && !userPaused { wasPlayingBeforeHide = true }
            } catch {
                guard !Task.isCancelled, gen == generation else { return }
                isResolving = false
                handleItemFailure(message: Self.humanMessage(for: error),
                                  manual: manual)
            }
        }
    }

    private func titleHint(for item: ShortDramaFeedItem) -> String {
        // 集名/线路名是 AV 不支持判定的线索（如 .mkv/REMUX），须透传。
        [item.episode?.title, item.lineName]
            .compactMap { $0 }.joined(separator: " ")
    }

    private func handleItemFailure(message: String, manual: Bool = false) {
        guard currentItem != nil else { return }
        // 失败重置停留计时：坏集不靠挂机锁定。
        lockMachine.resetDwell()
        if isSeriesMode {
            // 剧集模式失败停在错误卡（重试/跳过这一集），
            // 不自动甩去别的剧，也不退出剧集模式。
            if let currentItem { evictCache(for: currentItem) }
            player.pause()
            itemError = message
            AppLogger.shared.log(
                "SHORT", "series item failed stay episode=\((currentItem?.episodeIndex ?? 0) + 1)")
            return
        }
        failedIndices.insert(currentIndex)
        if let currentItem { evictCache(for: currentItem) }
        player.pause()
        let action = ShortDramaFeedLogic.failureAction(
            current: currentIndex, count: items.count,
            failed: failedIndices,
            consecutiveAutoSkips: consecutiveAutoSkips,
            manual: manual)
        switch action {
        case .autoSkip(let next):
            consecutiveAutoSkips += 1
            showToast("这一集播不了，已为你跳过")
            AppLogger.shared.log(
                "SHORT", "item failed auto-skip from=\(currentIndex) to=\(next)")
            recordCurrentProgress()
            currentIndex = next
            lastNavigationWasManual = false
            userPaused = false
            if let item = currentItem {
                lockMachine.beginRecommendItem(
                    itemID: item.id, episodeIndex: item.episodeIndex,
                    totalEpisodes: item.totalEpisodes)
            }
            refreshFavoriteMirror()
            playCurrent(manual: false)
            loadMoreIfNeeded()
        case .stayWithError:
            itemError = message
            AppLogger.shared.log("SHORT", "item failed stay index=\(currentIndex)")
        }
    }

    private func handleEnded() {
        guard let item = currentItem else { return }
        watchedEpisodes[item.id, default: []].insert(item.episodeIndex)
        recordCurrentProgress()
        // 同步状态机集号（推荐模式播完判定以当前集为准）。
        lockMachine.beginRecommendItem(
            itemID: item.id, episodeIndex: item.episodeIndex,
            totalEpisodes: item.totalEpisodes)
        let refsKnown = episodeRefsCache[item.id] != nil
        switch lockMachine.endedAction(itemID: item.id,
                                       episodeListKnown: refsKnown) {
        case .lockAndAdvance(let nextEpisode):
            // 短集播完兜底：锁定当前剧并自动下一集。
            enterSeriesMode(trigger: .episodeEnded)
            goToEpisode(nextEpisode, manual: false)
        case .advance(let nextEpisode):
            goToEpisode(nextEpisode, manual: false)
        case .needEpisodeList:
            // 总集数未知：拉集表确认有没有下一集，有则锁定
            // 自动下一集，没有则推荐回下一条/剧集停最新集。
            let requestedID = item.id
            let requestedEpisode = item.episodeIndex
            Task { [weak self] in
                guard let self, currentItem?.id == requestedID,
                      currentItem?.episodeIndex == requestedEpisode
                else { return }
                if let refs = await ensureEpisodeRefs(for: item),
                   refs.indices.contains(requestedEpisode + 1) {
                    guard currentItem?.id == requestedID,
                          currentItem?.episodeIndex == requestedEpisode
                    else { return }
                    if !isSeriesMode {
                        enterSeriesMode(trigger: .episodeEnded)
                    }
                    goToEpisode(requestedEpisode + 1, manual: false)
                } else if currentItem?.id == requestedID {
                    if isSeriesMode {
                        stayAtLatestEpisode()
                    } else {
                        advanceFeedAfterEnded()
                    }
                }
            }
        case .alreadyLatest:
            stayAtLatestEpisode()
        case .advanceFeed:
            advanceFeedAfterEnded()
        }
    }

    /// 最新集播完：回到集首暂停并提示，点按可重播，
    /// 退出剧集入口回推荐，不循环装作还有下一集。
    private func stayAtLatestEpisode() {
        player.seek(to: 0)
        player.pause()
        userPaused = true
        showToast("已是最新集 · 点左上角返回回推荐")
    }

    private func advanceFeedAfterEnded() {
        switch ShortDramaFeedLogic.endedAction(
            current: currentIndex, count: items.count, failed: failedIndices) {
        case .advance(let next):
            move(to: next, manual: false)
        case .loopCurrent:
            player.seek(to: 0)
            player.play()
        }
    }

    // MARK: 预取下一条/下一集（只预解析，不预拉媒体）

    /// 预热调度（线C协调器）：只在当前条首帧已出画后启动。
    /// 推荐模式预解析下一条+备再下一条详情+封面预取；剧集
    /// 模式预解析下一集。蜂窝/低数据深度由协调器收紧。
    private func schedulePrefetch() {
        guard player.hasFirstFrame, !isHidden else { return }
        if isSeriesMode {
            guard let item = currentItem else { return }
            prewarm?.prewarmNextEpisode(
                item: item, knownEpisodes: episodeRefsCache[item.id])
            return
        }
        let failedIDs = Set(failedIndices.compactMap {
            items.indices.contains($0) ? items[$0].id : nil
        })
        let cachedIDs = Set(items.filter {
            cachedResult(for: $0) != nil
        }.map(\.id))
        prewarm?.scheduleNext(items: items, currentIndex: currentIndex,
                              failedIDs: failedIDs, cachedIDs: cachedIDs)
    }

    // MARK: 用户控制

    func togglePlay() {
        AppLogger.shared.log("SHORT", "togglePlay wants=\(player.wantsToPlay)")
        if player.wantsToPlay {
            userPaused = true
            // 暂停重置连续计时：停留挂机不算看进去。
            lockMachine.resetDwell()
            player.pause()
            recordCurrentProgress()
        } else if itemError != nil {
            retryCurrent()
        } else {
            userPaused = false
            player.play()
        }
    }

    func toggleMute() {
        player.setMuted(!player.isMuted)
        showToast(player.isMuted ? "已静音" : "已恢复声音")
    }

    func toggleFavorite() {
        guard let item = currentItem else { return }
        let nowFavorite = actions.toggleFavorite(item)
        if nowFavorite {
            favoriteIDs.insert(item.id)
            showToast("已收藏")
        } else {
            favoriteIDs.remove(item.id)
            showToast("已取消收藏")
        }
    }

    /// 双击收藏：只加不减（取舍见 ShortDramaFeedLogic.doubleTapAction）。
    /// 返回 true 表示刚收藏成功，视图层播爱心动画。
    @discardableResult
    func doubleTapFavorite() -> Bool {
        guard let item = currentItem else { return false }
        switch ShortDramaFeedLogic.doubleTapAction(isFavorite: isFavoriteCurrent) {
        case .addFavorite:
            _ = actions.toggleFavorite(item)
            favoriteIDs.insert(item.id)
            return true
        case .alreadyFavorite:
            return true
        }
    }

    func seek(toFraction fraction: Double) {
        let seconds = ShortDramaFeedLogic.seekSeconds(
            fraction: fraction, duration: player.durationSeconds)
        player.seek(to: seconds)
    }

    // MARK: 切 Tab / 离开 Feed：暂停与续播

    /// 离开 Feed（切 Tab/退后台/打开选片）：暂停、写进度、恢复系统音量。
    func hide() {
        // 切 Tab + 退后台 + 打开选片可能叠加触发，重复 hide 不得
        // 把已记下的续播意图覆盖成 false。
        guard !isHidden else { return }
        AppLogger.shared.log("SHORT", "hide wants=\(player.wantsToPlay)")
        isHidden = true
        wasPlayingBeforeHide = player.wantsToPlay && !userPaused
        lockMachine.resetDwell()
        recordCurrentProgress()
        player.pause()
        player.suspendMute()
        prefetchTask?.cancel()
        prewarm?.cancel()
    }

    /// 回到 Feed：离开前在播才续播，用户手动暂停过的不擅自起播。
    func show() {
        let wasHidden = isHidden
        AppLogger.shared.log("SHORT", "show wasHidden=\(wasHidden) wasPlaying=\(wasPlayingBeforeHide)")
        isHidden = false
        guard wasHidden, feedState == .ready, itemError == nil else { return }
        if wasPlayingBeforeHide, !userPaused {
            player.resumeMute()
            player.play()
        }
        wasPlayingBeforeHide = false
    }

    // MARK: 内部工具

    private func recordCurrentProgress() {
        guard let item = currentItem, player.hasFirstFrame else { return }
        actions.recordProgress(item, player.positionSeconds,
                               player.durationSeconds)
    }

    private func refreshFavoriteMirror() {
        guard let item = currentItem else { return }
        if actions.isFavorite(item) {
            favoriteIDs.insert(item.id)
        } else {
            favoriteIDs.remove(item.id)
        }
    }

    private func cacheKey(for item: ShortDramaFeedItem) -> String {
        "\(item.id)|\(item.episode?.id ?? "-")"
    }

    private func cachedResult(for item: ShortDramaFeedItem) -> PlayResult? {
        resolvedCache[cacheKey(for: item)]
    }

    private func storeCache(_ result: PlayResult, for item: ShortDramaFeedItem) {
        let key = cacheKey(for: item)
        if resolvedCache[key] == nil {
            resolvedCacheOrder.append(key)
        }
        resolvedCache[key] = result
        while resolvedCacheOrder.count > 6 {
            let oldest = resolvedCacheOrder.removeFirst()
            resolvedCache.removeValue(forKey: oldest)
        }
    }

    private func evictCache(for item: ShortDramaFeedItem) {
        let key = cacheKey(for: item)
        resolvedCache.removeValue(forKey: key)
        resolvedCacheOrder.removeAll { $0 == key }
    }

    private func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    /// 错误文案人话化：绝不把底层错误原文（可能含直链/参数）上屏。
    static func humanMessage(for error: Error) -> String {
        if let engineError = error as? EngineError,
           case .cloudLoginRequired = engineError {
            return "这一集需要先登录网盘才能播"
        }
        return "这一集暂时播不了"
    }
}

// MARK: - 现有源引擎适配（线 A 可直接复用）

/// 基于现有 SourceEngine detail/play 的解析助手：
/// 供给层只需决定「Feed 里放哪些剧」，解析与集表走这里，
/// 网盘加速/竞速等既有链路不被绕过。
enum ShortDramaEngineResolver {
    /// 选线路：优先同名线路，其次第一条有集的线路。
    static func selectLine(lines: [PlayLine],
                           preferredName: String?) -> PlayLine? {
        if let preferredName,
           let match = lines.first(where: {
               $0.name == preferredName && !$0.episodes.isEmpty
           }) {
            return match
        }
        return lines.first(where: { !$0.episodes.isEmpty })
    }

    static func episodes(for item: ShortDramaFeedItem) async throws
        -> [ShortDramaFeedEpisodeRef] {
        let engine = EngineRegistry.shared.engine(for: item.source)
        let detail = try await engine.detail(config: item.source,
                                             itemId: item.item.id)
        guard let line = selectLine(lines: detail.lines,
                                    preferredName: item.lineName) else {
            return []
        }
        return line.episodes.enumerated().map { index, episode in
            ShortDramaFeedEpisodeRef(index: index, episode: episode,
                                 lineName: line.name)
        }
    }

    static func resolve(_ item: ShortDramaFeedItem) async throws -> PlayResult {
        let engine = EngineRegistry.shared.engine(for: item.source)
        if let episode = item.episode {
            return try await engine.play(config: item.source, episode: episode)
        }
        let refs = try await episodes(for: item)
        guard !refs.isEmpty else {
            throw EngineError.emptyResult("没有可播放的剧集")
        }
        let index = min(max(item.episodeIndex, 0), refs.count - 1)
        return try await engine.play(config: item.source,
                                     episode: refs[index].episode)
    }
}

// MARK: - 内置 provider（无供给 / 合成预览）

/// 整合前的默认供给：返回空 Feed，UI 走空态引导导入。
/// 线 A 落地后由整合方注入真实 provider 替换。
final class ShortDramaUnavailableProvider: ShortDramaFeedProviding {
    func loadFeed(cursor: String?) async throws -> ShortDramaFeedPage {
        ShortDramaFeedPage(items: [])
    }
    func resolvePlayable(_ item: ShortDramaFeedItem) async throws -> PlayResult {
        throw EngineError.emptyResult("暂无短剧供给")
    }
}

/// 合成预览供给：虚构条目只用于 SwiftUI Preview / 视觉验收，
/// 不含任何真实源、直链或海报，解析恒失败以演示失败跳过。
final class ShortDramaPreviewProvider: ShortDramaFeedProviding {
    private let source = SourceConfig(name: "合成预览源", kind: .httpCms,
                                      api: "preview.invalid")
    func loadFeed(cursor: String?) async throws -> ShortDramaFeedPage {
        let titles = ["合成短剧甲", "合成短剧乙", "合成短剧丙"]
        let items = titles.enumerated().map { index, title in
            ShortDramaFeedItem(
                id: "preview-\(index)",
                source: source,
                item: MediaItem(id: "preview-item-\(index)", title: title,
                                remarks: "合成数据",
                                description: "这是合成预览简介，只用于界面验收，不对应任何真实内容。"),
                episodeIndex: index,
                episode: PlayEpisode(id: "preview-ep-\(index)",
                                     title: "第\(index + 1)集",
                                     urlHint: "preview"),
                totalEpisodes: 60)
        }
        return ShortDramaFeedPage(items: items)
    }
    func resolvePlayable(_ item: ShortDramaFeedItem) async throws -> PlayResult {
        throw EngineError.emptyResult("合成预览不可播放")
    }
    func episodes(for item: ShortDramaFeedItem) async throws
        -> [ShortDramaFeedEpisodeRef] {
        (0..<12).map { index in
            ShortDramaFeedEpisodeRef(
                index: index,
                episode: PlayEpisode(id: "preview-ep-\(index)",
                                     title: "第\(index + 1)集",
                                     urlHint: "preview"),
                lineName: "合成线路")
        }
    }
}
