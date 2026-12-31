import Combine
import Foundation
import SwiftUI

/// Feed 不可见的原因。切 Tab、退后台、打开选片/信息浮层是
/// 三个独立来源，必须分别记账：旧实现共用一个 isHidden，
/// 在剧集页（短剧 Tab 已隐藏）退后台再回前台，scenePhase
/// 的 show() 会把 Tab 隐藏也一并解除，短剧在剧集页串音
/// 自动播放（2026-12-31 真机反馈）。只有全部原因解除才续播。
enum ShortDramaHideReason: Hashable {
    case tab
    case scene
    case cover
    case posterPicker
    case infoSheet
}

struct ShortDramaVisibilityGate {
    private(set) var reasons: Set<ShortDramaHideReason> = []
    var isHidden: Bool { !reasons.isEmpty }

    /// 返回是否由可见变为隐藏（首个原因）。
    mutating func hide(_ reason: ShortDramaHideReason) -> Bool {
        let wasHidden = isHidden
        reasons.insert(reason)
        return !wasHidden
    }

    /// 返回是否由隐藏变为可见（最后一个原因解除）。
    mutating func show(_ reason: ShortDramaHideReason) -> Bool {
        let wasHidden = isHidden
        reasons.remove(reason)
        return wasHidden && !isHidden
    }
}

// MARK: - 播放控制（复用双引擎，不新造播放器）

/// 短剧 Feed 的播放控制层：只持有现有 PlayerSession（双引擎 +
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
    /// 外部意图变化（中断/耳机拔出暂停、锁屏键）同步到 Feed 层。
    var onExternalIntentChanged: ((Bool) -> Void)?

    init() {
        session.onExternalIntentChanged = { [weak self] play in
            guard let self else { return }
            wantsPlay = play
            if !play { firstFrameWatchdog?.cancel() }
            onExternalIntentChanged?(play)
        }
    }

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
    /// 本次 load 的首帧期限：单引擎看门狗秒数 + 双引擎总期限
    /// （重试时收紧，见 ShortDramaFeedLogic 重试有界常量）。
    private var firstFrameWatchdogSeconds: Double = 12
    private var firstFrameDeadlineAt: Date?

    var timeline: PlaybackTimeline {
        switch kind {
        case .avPlayer: return session.avEngine.timeline
        case .mpv: return session.mpvEngine.timeline
        }
    }

    var positionSeconds: Double { timeline.currentTime }
    var durationSeconds: Double { timeline.duration }
    var wantsToPlay: Bool { wantsPlay }

    /// 加载并（按 autoplay）起播。选引擎走现有
    /// PlayerEngineSelection.preferredKind（HLS→AV、mp4 按
    /// 优先 MPV 设置选 AV/mpv、网盘非 HLS→mpv 吃多连接加速、
    /// 失败记忆跳过坏组合）。
    func load(result: PlayResult, titleHint: String,
              resumeSeconds: Double, autoplay: Bool,
              firstFrameWatchdogSeconds: Double = 12,
              firstFrameDeadlineSeconds: Double = 24) {
        generation += 1
        currentResult = result
        currentTitleHint = titleHint
        triedFallback = false
        handledFailureKind = nil
        hasFirstFrame = false
        videoSize = .zero
        wantsPlay = autoplay
        self.firstFrameWatchdogSeconds = max(firstFrameWatchdogSeconds, 1)
        firstFrameDeadlineAt = Date().addingTimeInterval(
            max(firstFrameDeadlineSeconds, 1))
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
        }
        applyMute()
        if wantsPlay { play() } else { pause() }
        armFirstFrameWatchdog(kind: newKind)
    }

    private func armFirstFrameWatchdog(kind armedKind: PlayerEngineKind) {
        firstFrameWatchdog?.cancel()
        guard wantsPlay else { return }
        let gen = generation
        // 单引擎看门狗与双引擎总期限取小：兜底引擎只剩总
        // 期限余额，不再叠加一整段等待（重试约 20 秒根因）。
        let remaining = firstFrameDeadlineAt.map {
            max($0.timeIntervalSinceNow, 0.5)
        } ?? firstFrameWatchdogSeconds
        let waitSeconds = min(firstFrameWatchdogSeconds, remaining)
        firstFrameWatchdog = Task { [weak self] in
            // 有加载速度不判超时：轮询累计连续无进展时长，
            // 有速度/缓冲进展即清零（2026-12-27 用户要求）。
            var continuousNoProgress = 0.0
            while continuousNoProgress < waitSeconds {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled,
                      gen == self.generation, armedKind == self.kind,
                      self.wantsPlay, !self.hasFirstFrame else { return }
                let speed = self.timeline.downloadSpeed
                continuousNoProgress = speed > PlaybackSignals.progressSpeedThreshold
                    ? 0 : continuousNoProgress + 0.5
            }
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
        }
    }

    func pause() {
        wantsPlay = false
        switch kind {
        case .avPlayer: session.avEngine.pause()
        case .mpv: session.mpvEngine.pause()
        }
    }

    func seek(to seconds: Double) {
        switch kind {
        case .avPlayer: session.avEngine.seek(to: seconds)
        case .mpv: session.mpvEngine.seek(to: seconds)
        }
    }

    /// 彻底停止拉流（离页/刷新换页时），不留后台僵尸下载抢带宽。
    func stop() {
        firstFrameWatchdog?.cancel()
        wantsPlay = false
        generation += 1
        currentResult = nil
        session.stopAll()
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

    /// 双引擎静音（2026-12-23 真机反馈按了没静音，根因修复）：
    /// AV 原生 player.isMuted、mpv 原生 mute 属性，均为引擎内
    /// 静音、不动系统音量。切条/切集 load 与切引擎 startEngine、
    /// play 都重调本方法，静音状态跨条目/引擎保持。
    private func applyMute() {
        session.avEngine.player.isMuted = isMuted
        session.mpvEngine.setMuted(isMuted)
        AppLogger.shared.log(
            "SHORT",
            "mute applied kind=\(kind.rawValue) muted=\(isMuted) avMuted=\(session.avEngine.player.isMuted) mpvMuted=\(session.mpvEngine.isMuted)")
    }

    /// 切 Tab/离开 Feed：双引擎均为原生静音、不占系统音量，
    /// 无需恢复；回来续播时 resumeMute 重申静音偏好。
    func suspendMute() {}
    func resumeMute() { applyMute() }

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
        }
    }

    /// 引擎失败先按现有规则兜底换一次引擎（AV↔mpv 互兜），
    /// 双失败才上报 Feed 层。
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

/// 解析超时竞速的单次恢复盒（MainActor 串行，无数据竞争）。
@MainActor
private final class ResolveRaceBox {
    private var continuation: CheckedContinuation<PlayResult, Error>?

    init(continuation: CheckedContinuation<PlayResult, Error>) {
        self.continuation = continuation
    }

    @discardableResult
    func resume(returning result: PlayResult) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        continuation.resume(returning: result)
        return true
    }

    @discardableResult
    func resume(throwing error: Error) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        continuation.resume(throwing: error)
        return true
    }
}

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
        resetFailureStreak()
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
    /// 本会话各集已播进度（与播放器位置同源保存）：选集格
    /// 「已播 0:24 / 已看」标记的数据源。旧逻辑只有播完/
    /// 九成才记已看、当前集暂停一律写「未播放」，播到
    /// 0:24 打开选集也写未播放（Blind Press 复按）。
    /// key 为 Feed 条目 id，内层 key 为 0 基集下标。
    @Published private(set) var episodeProgressByItem:
        [String: [Int: ShortDramaEpisodeProgress]] = [:]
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
        resetFailureStreak()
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
    /// 同源连续失败计数（B1 换供给判定）：首帧确认清零，
    /// 手动切条不清——手动跳过落到同源坏条目同样计入连败。
    private var failureStreakSourceID: UUID?
    private var failureStreakCount = 0
    /// 本轮连败已自动拉过的下一批次数（有界，防无限召回）。
    private var supplyEscapeBatchAttempts = 0
    private var supplyEscapeInFlight = false
    /// 剧集模式同剧连续失败计数（复按 B1）：首帧/换剧清零，
    /// 连败达阈值退出剧集模式换供给，不卡死在末集错误卡。
    private var seriesFailureItemID: String?
    private var seriesFailureStreak = 0
    /// 单条手动重试次数（key 同 resolvedCache），首帧清零。
    private var manualRetryAttempts: [String: Int] = [:]
    private var userPaused = false
    private var lastNavigationWasManual = false
    private var wasPlayingBeforeHide = false
    private var visibilityGate = ShortDramaVisibilityGate()
    private var isHidden: Bool { visibilityGate.isHidden }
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
        // 中断/耳机拔出暂停按用户暂停记：回前台/切 Tab 不擅自续播；
        // 锁屏按播放则清掉，恢复正常续播口径。
        player.onExternalIntentChanged = { [weak self] play in
            self?.userPaused = !play
            if !play { self?.wasPlayingBeforeHide = false }
        }
        player.onFirstFrame = { [weak self] in
            guard let self else { return }
            // A02：首帧确认才清零连续自动跳过计数，解析成功不清。
            consecutiveAutoSkips = ShortDramaFeedLogic
                .consecutiveAutoSkips(after: .firstFrame,
                                      current: consecutiveAutoSkips)
            // 播通即供给恢复：连败/换批/重试计数一并清零。
            failureStreakSourceID = nil
            failureStreakCount = 0
            supplyEscapeBatchAttempts = 0
            seriesFailureItemID = nil
            seriesFailureStreak = 0
            manualRetryAttempts = [:]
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
        // 分片预拉健康门控：当前集首帧后、未缓冲、在播才放行。
        coordinator.healthProvider = { [weak self] in
            guard let self else {
                return (hasFirstFrame: false, isBuffering: true, isPlaying: false)
            }
            return (hasFirstFrame: player.hasFirstFrame,
                    isBuffering: player.isBuffering,
                    isPlaying: player.isPlaying && player.wantsToPlay)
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
        // 已播进度与播放位置同源同步（暂停时 tick 也跑，
        // 打开选集看到的秒数就是当前进度）。
        captureCurrentEpisodeProgress()
        // 当前集卡顿立即停分片预拉，不抢带宽（已拉缓存保留）。
        if player.isBuffering {
            prewarm?.suspendSegmentPrefetchForBuffering()
        }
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
        // keepPosition 只来自用户点刷新：旧供给 id 集合用来
        // 判定新页有没有真新条目（刷新换批判定，见
        // ShortDramaFeedLogic.refreshOutcome）。
        let oldIDs = keepPosition ? items.map(\.id) : []
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                // A03：首批为空但还有后续批次时自动续拉，不误导
                // 用户去导入源；续拉耗尽仍为空且已有内容时保留
                // Feed/当前位置/在播集并提示，与抛错路径一致。
                var page = try await provider.loadFeed(cursor: nil)
                var fetchAttempts = 1
                while true {
                    guard !Task.isCancelled else { return }
                    switch ShortDramaFeedLogic.emptyFirstPageAction(
                        itemCount: page.items.count,
                        nextCursor: page.nextCursor,
                        hasExistingItems: !items.isEmpty,
                        fetchAttempts: fetchAttempts) {
                    case .fetchNext(let cursor):
                        page = try await provider.loadFeed(cursor: cursor)
                        fetchAttempts += 1
                    case .preserveExisting:
                        isRefreshing = false
                        AppLogger.shared.log(
                            "SHORT", "feed refresh empty keep existing count=\(items.count)")
                        showToast("刷新失败，先看现在的")
                        return
                    case .showEmpty:
                        isRefreshing = false
                        nextCursor = nil
                        failedIndices = []
                        consecutiveAutoSkips = 0
                        resetFailureStreak()
                        allLoadedItems = []
                        items = []
                        currentIndex = 0
                        lockMachine.resetToRecommend()
                        playbackMode = .recommend
                        feedState = .empty
                        player.stop()
                        return
                    case .usePage:
                        break
                    }
                    if !page.items.isEmpty { break }
                }
                guard !Task.isCancelled else { return }
                isRefreshing = false
                nextCursor = page.nextCursor
                failedIndices = []
                consecutiveAutoSkips = 0
                resetFailureStreak()
                let wasReady = feedState == .ready
                var newItems = displayItems(
                    from: page.items, channel: channel,
                    sourceFilter: sourceFilter)
                if newItems.isEmpty {
                    newItems = page.items; sourceFilter = .all
                    channel = ShortDramaPosterBrowseLogic.channelAll
                }
                AppLogger.shared.log("SHORT", "feed loaded count=\(newItems.count) firstSource=\(newItems.first?.source.name ?? "-") pluginItems=\(newItems.filter { $0.source.kind == .hgPlugin }.count) refresh=\(keepPosition)")
                // 用户点刷新（keepPosition）且已有内容在播：
                // 按 refreshOutcome 处置，不再跟随当前剧
                // 早退静默停原地（复按：连点刷新三次都停
                // 同一剧）。判定用完成时刻的当前条，用户
                // 在召回期间滑走也以他现在看的为准。
                if keepPosition, wasReady, let before = currentItem {
                    let outcome = ShortDramaFeedLogic.refreshOutcome(
                        oldIDs: oldIDs,
                        newIDs: newItems.map(\.id),
                        newSourceIDs: newItems.map { $0.source.id },
                        currentID: before.id,
                        currentSourceID: before.source.id,
                        isSeriesMode: isSeriesMode,
                        hasError: itemError != nil)
                    switch outcome {
                    case .switchTo(let index, let isNewSupply):
                        // 先把当前集进度/已看记下再换条。
                        markWatchedIfNearEnd()
                        recordCurrentProgress()
                        allLoadedItems = page.items
                        items = newItems
                        feedState = .ready
                        currentIndex = index
                        episodePanelRefs = []
                        lockMachine.resetToRecommend()
                        playbackMode = .recommend
                        userPaused = false
                        refreshFavoriteMirror()
                        playCurrent(manual: false)
                        loadMoreIfNeeded()
                        if !isNewSupply {
                            showToast("暂无新剧，已为你换一条")
                        }
                        return
                    case .keepCurrentLatest, .keepSeriesCurrent:
                        allLoadedItems = page.items
                        items = newItems
                        feedState = .ready
                        if let index = items.firstIndex(
                            where: { $0.id == before.id }) {
                            currentIndex = index
                            // 保留正在播的集号/线路，不让刷新
                            // 把当前集重置成供给层首集标签。
                            items[currentIndex] = before
                            syncAllLoadedCurrent()
                        }
                        refreshFavoriteMirror()
                        if case .keepSeriesCurrent(let hasNew) = outcome {
                            showToast(hasNew
                                ? "已刷新供给，当前剧继续播"
                                : "已是最新，当前剧继续播")
                        } else if itemError != nil {
                            // 只有这一部且播不了：明示最新
                            // 并重试一次，不静默停错误卡。
                            showToast("已是最新，正在重试")
                            lockMachine.resetToRecommend()
                            playbackMode = .recommend
                            userPaused = false
                            playCurrent(manual: false)
                            return
                        } else {
                            showToast("已是最新，暂无新剧")
                        }
                        loadMoreIfNeeded()
                        return
                    }
                }
                allLoadedItems = page.items
                items = newItems
                feedState = .ready
                currentIndex = 0
                refreshFavoriteMirror()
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
                // 末集失败态上滑同跳过：脱困换供给，不卡死；
                // 正常播放末集上滑仍只提示（锁定行为）。
                if itemError != nil {
                    escapeSeriesFailure()
                } else {
                    showToast("已是最新集 · 点左上角返回回推荐")
                }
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
                        // 集表确认无下一集：失败态脱困，正常态提示。
                        if itemError != nil {
                            escapeSeriesFailure()
                        } else {
                            showToast("已是最新集 · 点左上角返回回推荐")
                        }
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
        // 手动切条清零保留；自动推进（播完下一条）不清，靠首帧清。
        if manual {
            consecutiveAutoSkips = ShortDramaFeedLogic
                .consecutiveAutoSkips(after: .manualNavigation,
                                      current: consecutiveAutoSkips)
        }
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
            // 末集已失败时跳过必须脱困换供给，永远有反应
            // （复按 B1：旧逻辑只弹 toast，用户以为按钮死了）。
            if let item = currentItem,
               ShortDramaFeedLogic.seriesSkipAction(
                   episodeIndex: item.episodeIndex,
                   totalEpisodes: item.totalEpisodes,
                   hasError: itemError != nil) == .escapeToSupply {
                escapeSeriesFailure()
                return
            }
            handleSwipe(direction: 1)
            return
        }
        guard !supplyEscapeInFlight else { return }
        // 已连败 2 条同源时手动跳过直接换供给，不再落到
        // 下一条同源坏条目（B1：跳过无效根因）。
        if attemptSupplyEscape(threshold: 2) { return }
        if let next = ShortDramaFeedLogic.nextPlayableIndex(
            after: currentIndex, count: items.count, failed: failedIndices) {
            move(to: next)
        } else if nextCursor != nil {
            // 已加载条目跳完但还有下一批：拉新供给而不是报到头。
            escapeToNextBatch()
        } else {
            showToast("已经是最后一条了")
        }
    }

    func retryCurrent() {
        guard let item = currentItem, !supplyEscapeInFlight else { return }
        let key = cacheKey(for: item)
        switch ShortDramaFeedLogic.retryDecision(
            attemptsSoFar: manualRetryAttempts[key] ?? 0) {
        case .retry(let attempt):
            manualRetryAttempts[key] = attempt
            failedIndices.remove(currentIndex)
            evictCache(for: item)
            itemError = nil
            lockMachine.resetDwell()
            userPaused = false
            playCurrent(manual: true, isRetry: true)
        case .giveUpAndEscape:
            // 重试有界：不再原地重解析，换供给/跳过并明示。
            manualRetryAttempts[key] = nil
            if isSeriesMode {
                // 重试耗尽同脱困：换供给，不停死在错误卡。
                escapeSeriesFailure()
                return
            }
            showToast("重试多次仍播不了，已为你换一条")
            if attemptSupplyEscape(threshold: 1) { return }
            if let next = ShortDramaFeedLogic.nextPlayableIndex(
                after: currentIndex, count: items.count,
                failed: failedIndices) {
                move(to: next, manual: false)
            } else if nextCursor != nil {
                escapeToNextBatch()
            } else {
                itemError = "这一批源播不了，换个来源或稍后再试"
            }
        }
    }

    private func resetFailureStreak() {
        failureStreakSourceID = nil
        failureStreakCount = 0
        supplyEscapeBatchAttempts = 0
        seriesFailureItemID = nil
        seriesFailureStreak = 0
        manualRetryAttempts = [:]
    }

    /// 剧集模式脱困（复按 B1）：这部剧连败/末集失败跳过时
    /// 退出剧集模式，把当前条目标记失败后换供给——先异源
    /// 条目，再拉下一批，再普通下一条；都无可换时停明确
    /// 错误文案。跳过按钮与上滑永远有反应，不卡死。
    private func escapeSeriesFailure() {
        guard isSeriesMode, let item = currentItem else { return }
        failedIndices.insert(currentIndex)
        evictCache(for: item)
        // 计入同源连败，让换供给判定直接生效。
        if failureStreakSourceID == item.source.id {
            failureStreakCount = max(failureStreakCount, 2)
        } else {
            failureStreakSourceID = item.source.id
            failureStreakCount = 2
            supplyEscapeBatchAttempts = 0
        }
        seriesFailureItemID = nil
        seriesFailureStreak = 0
        lockMachine.exitSeries()
        playbackMode = .recommend
        itemError = nil
        AppLogger.shared.log(
            "SHORT", "series failure escape index=\(currentIndex) episode=\(item.episodeIndex + 1)")
        if attemptSupplyEscape(threshold: 1) { return }
        if let next = ShortDramaFeedLogic.nextPlayableIndex(
            after: currentIndex, count: items.count,
            failed: failedIndices) {
            showToast("这部剧播不了，已为你换一条")
            move(to: next, manual: false)
        } else if nextCursor != nil {
            escapeToNextBatch()
        } else {
            itemError = "这部剧播不了，换个来源或稍后再试"
            showToast("这部剧播不了")
            player.pause()
        }
    }

    /// 换供给尝试（B1）：达阈值时跳异源条目或拉下一批。
    /// 返回 true 表示已接管推进，调用方不要再走原跳过逻辑。
    @discardableResult
    private func attemptSupplyEscape(threshold: Int) -> Bool {
        guard !isSeriesMode, !supplyEscapeInFlight,
              currentItem != nil else { return false }
        switch ShortDramaFeedLogic.supplyEscapeAction(
            current: currentIndex,
            sourceIDs: items.map { $0.source.id },
            failed: failedIndices,
            sameSourceStreak: failureStreakCount,
            consecutiveAutoSkips: consecutiveAutoSkips,
            hasNextCursor: nextCursor != nil,
            batchAttempts: supplyEscapeBatchAttempts,
            threshold: threshold) {
        case .jumpToDifferentSource(let target):
            jumpToSupplyEscapeTarget(target)
            return true
        case .loadNextBatch:
            escapeToNextBatch()
            return true
        case .none:
            return false
        }
    }

    private func jumpToSupplyEscapeTarget(_ target: Int) {
        guard items.indices.contains(target) else { return }
        // 换供给算一次自动推进，受上限 8 约束（判定已把关）。
        consecutiveAutoSkips = ShortDramaFeedLogic
            .consecutiveAutoSkips(after: .autoSkipped,
                                  current: consecutiveAutoSkips)
        showToast("这一批源播不了，已为你换一批")
        AppLogger.shared.log(
            "SHORT", "supply escape from=\(currentIndex) to=\(target) streak=\(failureStreakCount)")
        recordCurrentProgress()
        currentIndex = target
        itemError = nil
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
    }

    /// 已加载条目无异源可播：拉下一批召回（有界）找异源条目。
    /// 拉取期间明示换批中；找不到停错误卡给明确文案，不空转。
    private func escapeToNextBatch() {
        guard !supplyEscapeInFlight, let failedItem = currentItem,
              nextCursor != nil else { return }
        supplyEscapeInFlight = true
        itemError = nil
        isResolving = true
        showToast("这一批源播不了，正在为你换一批")
        let failedSourceID = failedItem.source.id
        let requestedID = failedItem.id
        Task { [weak self] in
            guard let self else { return }
            defer { supplyEscapeInFlight = false }
            while supplyEscapeBatchAttempts
                    < ShortDramaFeedLogic.maxSupplyEscapeBatchAttempts,
                  let cursor = nextCursor {
                supplyEscapeBatchAttempts += 1
                nextCursor = nil
                do {
                    let page = try await provider.loadFeed(cursor: cursor)
                    // 用户已切走：合并供给但不抢推进。
                    let merged = ShortDramaFeedLogic.merged(
                        existing: allLoadedItems, page: page.items)
                    allLoadedItems = merged.items
                    let subset = displayItems(
                        from: merged.items, channel: channel,
                        sourceFilter: sourceFilter)
                    items = subset.isEmpty ? merged.items : subset
                    if subset.isEmpty {
                        sourceFilter = .all
                        channel = ShortDramaPosterBrowseLogic.channelAll
                    }
                    nextCursor = page.nextCursor
                    if let index = items.firstIndex(
                        where: { $0.id == requestedID }) {
                        currentIndex = index
                    }
                    AppLogger.shared.log(
                        "SHORT", "supply escape batch added=\(merged.added) total=\(items.count)")
                } catch {
                    AppLogger.shared.log(
                        "SHORT", "supply escape batch failed")
                    break
                }
                guard currentItem?.id == requestedID, !isSeriesMode
                else { return }
                // 新批次里找异源未失败条目（阈值已满足，
                // 这里只借判定找目标/决定是否再拉一批）。
                switch ShortDramaFeedLogic.supplyEscapeAction(
                    current: currentIndex,
                    sourceIDs: items.map { $0.source.id },
                    failed: failedIndices,
                    sameSourceStreak: max(
                        failureStreakCount,
                        ShortDramaFeedLogic.supplyEscapeThreshold),
                    consecutiveAutoSkips: consecutiveAutoSkips,
                    hasNextCursor: nextCursor != nil,
                    batchAttempts: supplyEscapeBatchAttempts) {
                case .jumpToDifferentSource(let target)
                    where items[target].source.id != failedSourceID:
                    jumpToSupplyEscapeTarget(target)
                    return
                case .loadNextBatch:
                    continue
                default:
                    break
                }
                break
            }
            guard currentItem?.id == requestedID, !isSeriesMode else {
                return
            }
            isResolving = false
            itemError = "这一批源播不了，换个来源或稍后再试"
            player.pause()
        }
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
        // 只解除选片浮层这一层；Tab/后台隐藏仍在时不擅自起播，
        // 后续 load 的 autoplay 按 isHidden 判定。
        _ = visibilityGate.show(.posterPicker)
        _ = visibilityGate.show(.cover)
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
        resetFailureStreak()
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
                    if itemError != nil, isSeriesMode {
                        escapeSeriesFailure()
                    } else {
                        showToast("已是最新集 · 点左上角返回回推荐")
                    }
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
        if watchedEpisodes[item.id]?.contains(episodeIndex) == true {
            return true
        }
        return episodeProgress(episodeIndex: episodeIndex)?.isNearEnd
            ?? false
    }

    /// 某集已播进度（选集格标记数据源）：当前集以播放器
    /// 实时位置为准（与进度条同源），切走的集用切走时
    /// 保存的同一位置；两者经同一合并口径，不各算各的。
    func episodeProgress(episodeIndex: Int)
        -> ShortDramaEpisodeProgress? {
        guard let item = currentItem else { return nil }
        let stored = episodeProgressByItem[item.id]?[episodeIndex]
        guard episodeIndex == item.episodeIndex,
              player.hasFirstFrame, !isResolving else { return stored }
        return ShortDramaFeedLogic.mergedEpisodeProgress(
            existing: stored,
            positionSeconds: player.positionSeconds,
            durationSeconds: player.durationSeconds) ?? stored
    }

    /// 把当前集播放位置存进已播进度（tick/切条/切集/
    /// 暂停/离页共用，经 recordCurrentProgress 与
    /// dwellTick 调用）：解析中播放器还是上一集画面，
    /// 不记，防把上一集秒数记到新集头上。
    private func captureCurrentEpisodeProgress(
        positionOverride: Double? = nil) {
        guard let item = currentItem, player.hasFirstFrame,
              !isResolving else { return }
        let existing = episodeProgressByItem[item.id]?[item.episodeIndex]
        guard let merged = ShortDramaFeedLogic.mergedEpisodeProgress(
            existing: existing,
            positionSeconds: positionOverride ?? player.positionSeconds,
            durationSeconds: player.durationSeconds) else { return }
        // 变化不足半秒不写，避免 tick 每 0.5 秒都触发发布。
        if let existing,
           abs(existing.positionSeconds - merged.positionSeconds) < 0.5,
           existing.durationSeconds == merged.durationSeconds {
            return
        }
        episodeProgressByItem[item.id, default: [:]][item.episodeIndex]
            = merged
    }

    // MARK: 播放当前条

    private func playCurrent(manual: Bool, isRetry: Bool = false) {
        guard let item = currentItem else { return }
        // 续播集的历史进度先入已播标记：首帧/暂停前打开
        // 选集也如实显示已播秒数，不写未播放。已有更新的
        // 本会话进度时不回退。
        if item.resumeSeconds >= 1 {
            let existing = episodeProgressByItem[item.id]?[
                item.episodeIndex]
            if existing == nil
                || item.resumeSeconds > (existing?.positionSeconds ?? 0) {
                episodeProgressByItem[item.id, default: [:]][
                    item.episodeIndex] = ShortDramaEpisodeProgress(
                        positionSeconds: item.resumeSeconds,
                        durationSeconds: existing?.durationSeconds ?? 0)
            }
        }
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
                        resumeSeconds: item.resumeSeconds, autoplay: !isHidden && !userPaused,
                        firstFrameWatchdogSeconds: isRetry
                            ? ShortDramaFeedLogic.retryFirstFrameWatchdogSeconds : 12,
                        firstFrameDeadlineSeconds: isRetry
                            ? ShortDramaFeedLogic.retryFirstFrameDeadlineSeconds : 24)
            if isHidden && !userPaused { wasPlayingBeforeHide = true }
            return
        }
        resolveTask = Task { [weak self] in
            guard let self else { return }
            do {
                // 重试解析有界：超时按失败走换供给，不无限等
                // 供给层串行详情+解析（B1 重试约 20 秒根因之一）。
                let result = isRetry
                    ? try await resolveWithTimeout(
                        item,
                        seconds: ShortDramaFeedLogic
                            .retryResolveTimeoutSeconds)
                    : try await provider.resolvePlayable(item)
                guard !Task.isCancelled, gen == generation else { return }
                isResolving = false
                guard !result.url.isEmpty else {
                    handleItemFailure(message: "这一集暂时播不了", manual: manual)
                    return
                }
                storeCache(result, for: item)
                // A02：解析成功不清零，首帧确认才清（onFirstFrame）。
                consecutiveAutoSkips = ShortDramaFeedLogic
                    .consecutiveAutoSkips(after: .resolved,
                                          current: consecutiveAutoSkips)
                player.load(result: result, titleHint: titleHint(for: item),
                            resumeSeconds: item.resumeSeconds,
                            autoplay: !isHidden && !userPaused,
                            firstFrameWatchdogSeconds: isRetry
                                ? ShortDramaFeedLogic.retryFirstFrameWatchdogSeconds : 12,
                            firstFrameDeadlineSeconds: isRetry
                                ? ShortDramaFeedLogic.retryFirstFrameDeadlineSeconds : 24)
                if isHidden && !userPaused { wasPlayingBeforeHide = true }
            } catch {
                guard !Task.isCancelled, gen == generation else { return }
                isResolving = false
                handleItemFailure(message: Self.humanMessage(for: error),
                                  manual: manual)
            }
        }
    }

    /// 解析超时竞速（仅手动重试用）：到点取消等待并按失败
    /// 处理；供给层在途任务由其去重缓存自行收尾，不落盘。
    private func resolveWithTimeout(_ item: ShortDramaFeedItem,
                                    seconds: Double) async throws
        -> PlayResult {
        let provider = self.provider
        return try await withCheckedThrowingContinuation { continuation in
            let race = ResolveRaceBox(continuation: continuation)
            let work = Task { @MainActor in
                do {
                    let result = try await provider.resolvePlayable(item)
                    race.resume(returning: result)
                } catch {
                    race.resume(throwing: error)
                }
            }
            Task { @MainActor in
                try? await Task.sleep(
                    nanoseconds: UInt64(max(seconds, 0.1) * 1_000_000_000))
                if race.resume(throwing: EngineError.network("重试超时")) {
                    work.cancel()
                }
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
            // 剧集模式单集失败停错误卡（重试/跳过这一集），
            // 不擅自甩出剧集模式；但同剧连败达阈值（复按：
            // 全 2 集连败到末集）判定这部剧播不了，自动退出
            // 剧集模式换供给，不等用户手动刷新脱困。
            if let currentItem { evictCache(for: currentItem) }
            player.pause()
            if let item = currentItem {
                if seriesFailureItemID == item.id {
                    seriesFailureStreak += 1
                } else {
                    seriesFailureItemID = item.id
                    seriesFailureStreak = 1
                }
            }
            AppLogger.shared.log(
                "SHORT", "series item failed episode=\((currentItem?.episodeIndex ?? 0) + 1) streak=\(seriesFailureStreak)")
            if ShortDramaFeedLogic.shouldEscapeSeriesOnFailure(
                seriesFailureStreak: seriesFailureStreak) {
                escapeSeriesFailure()
                return
            }
            itemError = message
            return
        }
        failedIndices.insert(currentIndex)
        if let currentItem { evictCache(for: currentItem) }
        player.pause()
        // 同源连败计数（B1）：换源失败重新计，首帧清零。
        if let sourceID = currentItem?.source.id {
            if failureStreakSourceID == sourceID {
                failureStreakCount += 1
            } else {
                failureStreakSourceID = sourceID
                failureStreakCount = 1
                supplyEscapeBatchAttempts = 0
            }
        }
        // 连败达阈值先换供给（异源条目/下一批召回），
        // 即使用户是手动滑到的也不再逐条同源坏下去；
        // 剧集模式已在上方停错误卡，静默锁定不被破坏。
        if attemptSupplyEscape(
            threshold: ShortDramaFeedLogic.supplyEscapeThreshold) {
            return
        }
        // 连败 2 条且已无下一条可跳（到末条）：不等第 3 条，
        // 直接换供给/拉下一批，不停死在末条错误卡。
        if failureStreakCount >= 2,
           ShortDramaFeedLogic.nextPlayableIndex(
               after: currentIndex, count: items.count,
               failed: failedIndices) == nil,
           attemptSupplyEscape(threshold: 2) {
            return
        }
        let action = ShortDramaFeedLogic.failureAction(
            current: currentIndex, count: items.count,
            failed: failedIndices,
            consecutiveAutoSkips: consecutiveAutoSkips,
            manual: manual)
        switch action {
        case .autoSkip(let next):
            consecutiveAutoSkips = ShortDramaFeedLogic
                .consecutiveAutoSkips(after: .autoSkipped,
                                      current: consecutiveAutoSkips)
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
            // 整批同源连败且无异源/下一批可换：明示是这一批
            // 源的问题，不让用户以为只是这一集坏了反复重试。
            itemError = failureStreakCount
                >= ShortDramaFeedLogic.supplyEscapeThreshold
                ? "这一批源播不了，换个来源或稍后再试"
                : message
            AppLogger.shared.log("SHORT", "item failed stay index=\(currentIndex) streak=\(failureStreakCount)")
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

    // MARK: 预取下一条/下一集（预解析+首段分片预拉，健康门控）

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
        // 拖完立刻同步已播标记（暂停拖进度后马上开选集
        // 也对得上），tick 随后以播放器位置校准。
        captureCurrentEpisodeProgress(positionOverride: seconds)
    }

    // MARK: 切 Tab / 离开 Feed：暂停与续播

    /// 离开 Feed（切 Tab/退后台/打开选片）：暂停、写进度。
    /// 原因分别记账，叠加触发不覆盖已记下的续播意图；
    /// 任一原因存在都保持暂停（防已隐藏时被别路起播串音）。
    func hide(_ reason: ShortDramaHideReason = .cover) {
        let becameHidden = visibilityGate.hide(reason)
        AppLogger.shared.log("SHORT", "hide reason=\(reason) became=\(becameHidden) wants=\(player.wantsToPlay)")
        if becameHidden {
            wasPlayingBeforeHide = player.wantsToPlay && !userPaused
            lockMachine.resetDwell()
            recordCurrentProgress()
        }
        player.pause()
        player.suspendMute()
        prefetchTask?.cancel()
        prewarm?.cancel()
    }

    /// 回到 Feed：全部隐藏原因解除、离开前在播才续播，
    /// 用户手动暂停过的不擅自起播。只解除本路原因——
    /// 如回前台只解除 scene，短剧 Tab 不在前台仍不播。
    func show(_ reason: ShortDramaHideReason = .cover) {
        let becameVisible = visibilityGate.show(reason)
        AppLogger.shared.log("SHORT", "show reason=\(reason) becameVisible=\(becameVisible) stillHidden=\(isHidden) wasPlaying=\(wasPlayingBeforeHide)")
        guard becameVisible, feedState == .ready, itemError == nil else { return }
        if wasPlayingBeforeHide, !userPaused {
            player.resumeMute()
            player.play()
        }
        wasPlayingBeforeHide = false
    }

    // MARK: 内部工具

    private func recordCurrentProgress() {
        guard let item = currentItem, player.hasFirstFrame else { return }
        // 切走/暂停/离页写历史的同一时刻存已播进度，
        // 选集标记与历史进度同源、切集后同步。
        captureCurrentEpisodeProgress()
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
