import AVFoundation
import Combine
import Foundation
import UIKit

/// AVPlayer 播放引擎（可运行实现）。
///
/// 能力：
/// - HLS（m3u8）/ MP4 等系统支持的直链；`PlayResult.headers` 通过
///   `AVURLAssetHTTPHeaderFieldsKey` 注入（Referer/Cookie 等；
///   注意 User-Agent 可能被系统覆盖，属 AVFoundation 已知限制）。
/// - 后台音频：`AVAudioSession` 设为 `.playback`（还需 Info.plist 声明
///   `UIBackgroundModes: audio`，由 App 层配置）。
/// - PiP / AirPlay / 系统播放控件：由 `PlayerView` 里的
///   `AVPlayerViewController` 提供，本类只暴露底层 `player`。
///
/// 首帧秒播策略：
/// - `automaticallyWaitsToMinimizeStalling = false` + `playImmediately`：
///   有多少数据播多少，不等系统攒够「防卡顿」缓冲才起播。
/// - 首帧小缓冲：`preferredForwardBufferDuration` 先压到 2s（seek 后 1s），
///   首帧/落点后恢复系统默认（0），兼顾起播速度与后续抗抖动。
/// - HLS 首帧低码率：`preferredPeakBitRate` 先封顶 0.8Mbps 抢首帧，
///   首帧（playing）后放开（0 = 不限），ABR 随后自动升档。
/// - asset 异步预加载 playable/tracks，与建 item 并行，不阻塞起播路径。
/// - 计时日志：load → ready → 首帧(playing) 各阶段毫秒数（tag=PLAYER）。
///
/// seek 策略（修「回退 + 慢」）：
/// - 容差约 1s（原 .zero 精确 seek 在网络流上要等关键帧+逐帧解码，最慢）；
///   落点可在目标 ±1s 内。
/// - seek 发起即乐观把 `currentTime` 置为目标；seek 期间 periodic observer
///   不覆盖 `currentTime`（旧实现 observer 每 0.5s 用旧位置覆盖，进度条回退）。
/// - seek 完成后若落点在目标之前（容差内），显示继续保持目标时间，
///   直到实际播放追上（或超时/暂停时顺延），避免完成瞬间再回退 ≤1s。
/// - 连续 seek 合并：seek 进行中再来 seek，只保留最新目标，
///   `cancelPendingSeeks` 取消旧 seek，其 completion 里执行合并后的目标。
/// - seek 看门狗 4s：completion 不回也释放抑制、按实际位置同步，进度不冻结。
/// - seek 落点后小缓冲 + `playImmediately`，缓冲不足也先播起来。
///
/// 线程约定：所有公开方法在主线程调用；KVO 回调统一切回主线程更新
/// `@Published` 状态。
final class AVPlayerEngine: ObservableObject, PlayerEngine {
    /// 底层队列播放器（AVQueuePlayer 为 AVPlayer 子类，完全兼容 AVPlayerViewController/Layer），
    /// actionAtItemEnd = .pause 保持原播放结束语义，同时支持末尾 35s 排队预缓冲下一集实现近 0ms 无缝连播。
    let player = AVQueuePlayer()

    /// 高频时间轴独立发布对象（进度条/弹幕/字幕专用订阅，不触发 PlayerView 整树重绘）。
    let timeline = PlaybackTimeline()

    @Published private(set) var isPlaying = false
    /// 高频字段转发到独立 timeline：读接口 100% 兼容，不再触发 AVPlayerEngine.objectWillChange。
    private(set) var currentTime: Double {
        get { timeline.currentTime }
        set { timeline.updateCurrentTime(newValue) }
    }
    @Published private(set) var duration: Double = 0 {
        didSet { timeline.updateDuration(duration) }
    }
    @Published private(set) var isBuffering = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var state: PlayerState = .idle
    /// 倍速（0.5~2.0），play 时生效；系统控件暂停/恢复后由 play() 重新应用。
    @Published private(set) var rate: Float = 1.0
    private(set) var bufferedTime: Double {
        get { timeline.bufferedTime }
        set { timeline.updateBufferedTime(newValue) }
    }
    @Published private(set) var tracks: [PlayerTrack] = []
    /// 影片分辨率（presentationSize，已含旋转变换）；未知为 .zero。
    /// 全屏方向按宽高比决定：宽>高横屏，否则竖屏。
    @Published private(set) var videoSize: CGSize = .zero
    /// 真实解码流规格（分辨率/HDR/杜比视界/帧率/编码），供小窗与全屏统一展示。
    @Published private(set) var streamInfo = VideoStreamInfo()
    /// 首帧是否已出画（timeControlStatus 首次 playing）。
    /// 小窗放大按钮首帧前禁用，避免无分辨率时猜方向。
    @Published private(set) var hasFirstFrame = false
    /// 当前已加载的直链（小窗→全屏共享引擎时据此免重加载/重缓冲）。
    private(set) var loadedURL: String?
    /// 末尾预缓冲队列中的下一集直链（用于去重与单测验证）。
    private(set) var queuedNextURL: String?
    private var queuedNextItem: AVPlayerItem?
    private var queuedNextResult: PlayResult?
    /// 本次 load 已耗时（秒）：预缓冲 item 进小窗前已卡很久时，
    /// 上层看门狗据此缩短等待，不再从零计 8s。
    var secondsSinceLoad: TimeInterval {
        loadStartedAt.map { Date().timeIntervalSince($0) } ?? 0
    }
    /// 是否已取得加载进展（时长/缓冲/网速/item就绪/分辨率任一成立），供首帧看门狗避免误杀。
    var hasLoadingProgress: Bool {
        duration > 0
            || bufferedTime > currentTime + 0.5
            || downloadSpeed > 10 * 1024
            || player.currentItem?.status == .readyToPlay
            || (videoSize.width > 0 && videoSize.height > 0)
    }

    /// 下载速度（字节/秒）；转发到 timeline 不触发整树重绘。
    /// 口径统一：网盘会话显示代理上游流入（标注网盘加速），
    /// 否则 accessLog 累计字节差分平滑（标注引擎缓冲）。
    private(set) var downloadSpeed: Double {
        // 看门狗口径：网盘代理上游流入也算加载速度。首帧前
        // 引擎 timeline 速率常为 0（mpv 无 cache 事件），只认
        // timeline 会把多连接正在拉流的大文件误判无进展切引擎
        // （2026-12-27 模拟器 2.5GB 夸克 7s 切 AV 实测）。
        get {
            let proxy = cloudProxyActive
                ? (PlaybackProxy.cloudThroughput(sessionId: hlsProxySessionId) ?? 0) : 0
            return max(timeline.downloadSpeed, proxy)
        }
        set { timeline.updateDownloadSpeed(newValue) }
    }

    private func refreshDownloadSpeed(engineRate: Double) {
        let proxyRate = cloudProxyActive
            ? PlaybackProxy.cloudThroughput(sessionId: hlsProxySessionId) : nil
        let resolved = PlaybackProxy.resolveSpeed(proxyRate: proxyRate,
                                                  engineRate: engineRate)
        timeline.updateDownloadSpeed(resolved.rate, label: resolved.label)
    }

    /// 是否网盘加速结果（lease 交棒或直链多连接）：预热/预缓冲
    /// 直连上游会绕过代理单连接拉流，此类结果一律不预热。
    static func isCloudAccelResult(_ result: PlayResult) -> Bool {
        CloudRangeProxy.isChunkLeaseResult(result)
            || CloudRangeProxy.isEligible(result: result)
    }
    private var lastBytesTransferred: Int64 = 0
    private var lastBytesAt: Date?

    // MARK: - 秒播 / seek 参数

    /// 首帧前向缓冲目标（秒）：小缓冲抢首帧，首帧后恢复系统默认。
    private static let initialForwardBuffer: TimeInterval = 0.5
    /// seek 落点后前向缓冲目标（秒）：比首帧更激进，落点即播。
    private static let seekForwardBuffer: TimeInterval = 1
    /// HLS 首帧码率封顶（bps）：先低码率出画，首帧后放开。
    private static let initialPeakBitRate: Double = 800_000
    /// seek 容差（秒）：约 1s，落到邻近关键帧即可，不做逐帧精确 seek。
    private static let seekTolerance = CMTime(seconds: 1, preferredTimescale: 600)
    /// seek completion 看门狗（秒）：超时释放进度抑制，防止进度条冻结。
    private static let seekWatchdogSeconds: TimeInterval = 4

    private var timeObserver: Any?
    private var playerObservation: NSKeyValueObservation?
    private var itemObservations: [NSKeyValueObservation] = []
    private var endObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?
    private var failedToEndObserver: NSObjectProtocol?
    private(set) var wantsToPlay = false
    /// 续播点：item ready 后 seek 一次（load 时直接 seek 会被重置）。
    private var pendingStartAt: Double = 0
    private var lastResult: PlayResult?
    private var permissionRetryCount = 0
    private var hlsProxySessionId: String?
    /// 当前是否网盘多连接会话（前向缓冲放大到 15s 抗抖动）。
    private var cloudProxyActive = false

    // MARK: - 计时 / 代际（防旧 item 回调串扰新 load）

    private var loadGeneration = 0
    private var loadStartedAt: Date?
    /// 首次请求播放时刻：首帧日志同时报 load→首帧 与 play→首帧，
    /// 区分「加载慢」与「load 后用户迟迟未点播放」。
    private var firstPlayRequestedAt: Date?
    private var readyLogged = false
    private var firstFrameLogged = false
    private var videoTrackCheckStarted = false
    /// 当前 item 是否被首帧低码率封顶（首帧后需放开）。
    private var peakBitRateCapped = false
    private var bufferRestoreWork: DispatchWorkItem?
    private var streamInfoTask: Task<Void, Never>?

    // MARK: - seek 状态机

    /// 每次 seek() 自增，completion 靠它识别是否已被更新的 seek 取代。
    private var seekSerial = 0
    /// 正在执行的 seek（serial + 目标），nil 表示无 seek 在途。
    private var activeSeek: (serial: Int, target: Double, startedAt: Date)?
    /// seek 在途时合并保留的最新目标（旧目标直接丢弃）。
    private var queuedSeek: (serial: Int, target: Double)?
    /// 已请求、尚未落点的目标：observer 抑制覆盖，currentTime 保持此值。
    private var pendingSeekTarget: Double?
    /// seek 已完成但实际落点在目标之前：显示保持目标直到播放追上。
    private var seekHoldTarget: Double?
    private var seekHoldDeadline: Date?
    private var seekWatchdog: DispatchWorkItem?

    init() {
        // 秒播核心：不等系统攒够防卡顿缓冲，有数据就播（配合 playImmediately）。
        player.automaticallyWaitsToMinimizeStalling = false
        // 保持播完自动停住触发 DidPlayToEndTime，由上层 PlayerView 统一更新集名/历史/弹幕后再推进队列。
        player.actionAtItemEnd = .pause
        playerObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            DispatchQueue.main.async {
                self?.apply(timeControlStatus: status)
            }
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self else { return }
            let seconds = time.seconds.isFinite ? max(time.seconds, 0) : 0
            if let pending = self.pendingSeekTarget {
                // seek 在途：保持目标时间，禁止旧位置覆盖（进度回退的根源）。
                self.currentTime = pending
            } else if let hold = self.seekHoldTarget {
                if seconds >= hold - 0.05 {
                    // 实际播放已追上目标，恢复跟随真实位置。
                    self.seekHoldTarget = nil
                    self.seekHoldDeadline = nil
                    self.currentTime = seconds
                } else if self.wantsToPlay,
                          let deadline = self.seekHoldDeadline, Date() >= deadline {
                    // 超时仍未追上（如落点偏差大于预期）：接受真实位置。
                    self.seekHoldTarget = nil
                    self.seekHoldDeadline = nil
                    self.currentTime = seconds
                } else {
                    self.currentTime = hold
                    if !self.wantsToPlay {
                        // 暂停中不计时，恢复播放后再给追赶窗口。
                        self.seekHoldDeadline = Date().addingTimeInterval(self.seekHoldWindow)
                    }
                }
            } else {
                self.currentTime = seconds
            }
            var engineRate = 0.0
            if let event = self.player.currentItem?.accessLog()?.events.last {
                let bytes = event.numberOfBytesTransferred
                let now = Date()
                if let lastAt = self.lastBytesAt, bytes >= self.lastBytesTransferred {
                    let dt = now.timeIntervalSince(lastAt)
                    if dt > 0.2 {
                        let instant = Double(bytes - self.lastBytesTransferred) / dt
                        engineRate = self.downloadSpeed == 0
                            ? instant : self.downloadSpeed * 0.6 + instant * 0.4
                        self.lastBytesTransferred = bytes
                        self.lastBytesAt = now
                    }
                } else {
                    self.lastBytesTransferred = bytes
                    self.lastBytesAt = now
                }
            }
            // 网盘会话以代理流入为准（accessLog 未出事件时也能报速）。
            self.refreshDownloadSpeed(engineRate: engineRate)
            if let itemDuration = self.player.currentItem?.duration.seconds,
               itemDuration.isFinite, itemDuration > 0,
               abs(itemDuration - self.duration) >= 0.5 {
                self.duration = itemDuration
            }
            if let ranges = self.player.currentItem?.loadedTimeRanges, !ranges.isEmpty {
                // 取包含当前播放位置的缓冲段（seek 后旧段的 last 会误报远处缓冲）。
                let containing = ranges.first {
                    let range = $0.timeRangeValue
                    return seconds >= range.start.seconds
                        && seconds <= (range.start + range.duration).seconds
                }
                if let range = (containing ?? ranges.last)?.timeRangeValue {
                    self.bufferedTime = (range.start + range.duration).seconds
                }
            }
        }
    }

    deinit {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        playerObservation?.invalidate()
        itemObservations.forEach { $0.invalidate() }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        if let stallObserver {
            NotificationCenter.default.removeObserver(stallObserver)
        }
        if let failedToEndObserver {
            NotificationCenter.default.removeObserver(failedToEndObserver)
        }
        seekWatchdog?.cancel()
        bufferRestoreWork?.cancel()
        streamInfoTask?.cancel()
        clearQueuedNext()
        PlaybackProxy.cancel(hlsProxySessionId)
        hlsProxySessionId = nil
        player.pause()
    }

    /// seek 落点追赶窗口：容差 1s 按倍速折算，留余量封顶 4s。
    private var seekHoldWindow: TimeInterval {
        min(1.5 / TimeInterval(max(rate, 0.25)), 4)
    }

    private func elapsedMs(since start: Date?) -> Int {
        guard let start else { return -1 }
        return Int(Date().timeIntervalSince(start) * 1000)
    }

    // MARK: - PlayerEngine

    func load(result: PlayResult) {
        load(result: result, startAt: 0)
    }

    /// 预热 asset 缓存：详情页预解析后提前建 asset 并触发 playable 加载，
    /// 点播时复用同一 asset，省掉重定向+moov 解析等待（实测 ready 可达数秒）。
    /// 键包含 URL + headers 摘要，防同 URL 不同 Referer/Cookie 串台；由 NSLock 保护线程安全。
    private static var assetCache: [String: AVURLAsset] = [:]
    private static let assetCacheLock = NSLock()
    private static func assetCacheKey(for result: PlayResult) -> String {
        guard !result.headers.isEmpty else { return result.url }
        let headerPart = result.headers.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }.joined(separator: "&")
        return "\(result.url)||\(headerPart)"
    }
    private static func cachedAsset(for result: PlayResult, url: URL, forceFresh: Bool = false) -> AVURLAsset {
        let key = assetCacheKey(for: result)
        return assetCacheLock.withLock {
            if !forceFresh, let cached = assetCache[key] { return cached }
            let options: [String: Any]? = result.headers.isEmpty
                ? nil : ["AVURLAssetHTTPHeaderFieldsKey": result.headers]
            let asset = AVURLAsset(url: url, options: options)
            if assetCache.count >= 8 { assetCache.removeAll() }
            assetCache[key] = asset
            return asset
        }
    }
    /// 淘汰失效/报错的 AVURLAsset，避免重试或切回 AVPlayer 时 55ms 返回陈旧失败状态。
    static func evictCachedAsset(for result: PlayResult) {
        let key = assetCacheKey(for: result)
        assetCacheLock.withLock { _ = assetCache.removeValue(forKey: key) }
    }
    static func prewarm(result: PlayResult) {
        // 网盘结果不预热：assetCache 直连上游绕过，多连接代理且
        // 可能带账号 cookie 触发 412；点播时 load() 建代理会话。
        guard !isCloudAccelResult(result),
              let url = URL(string: result.url),
              ["http", "https", "file"].contains(url.scheme ?? "") else { return }
        let asset = cachedAsset(for: result, url: url)
        Task.detached(priority: .utility) {
            do {
                let playable = try await asset.load(.isPlayable)
                if !playable { evictCachedAsset(for: result) }
            } catch {
                evictCachedAsset(for: result)
            }
        }
    }

    /// 在当前集末尾（剩余 ≤ 35s）将下一集排入 AVQueuePlayer 轻量预缓冲（仅前 3s），
    /// 切下一集或自动连播时直接 advanceToNextItem() 零重载接管，实现近 0ms 切集。
    func prebufferNext(result: PlayResult) {
        guard !Self.isCloudAccelResult(result),
              let currentItem = player.currentItem,
              result.url != loadedURL,
              result.url != queuedNextURL,
              let url = URL(string: result.url),
              ["http", "https", "file"].contains(url.scheme ?? "") else { return }
        clearQueuedNext()
        let asset = Self.cachedAsset(for: result, url: url)
        let nextItem = AVPlayerItem(asset: asset)
        nextItem.preferredForwardBufferDuration = 3
        nextItem.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        let formatHint = result.format?.lowercased() ?? ""
        let isHLS = formatHint.contains("m3u8") || formatHint.contains("hls")
            || url.pathExtension.lowercased() == "m3u8"
            || url.absoluteString.lowercased().contains(".m3u8")
        if isHLS {
            nextItem.preferredPeakBitRate = Self.initialPeakBitRate
        }
        guard player.canInsert(nextItem, after: currentItem) else { return }
        player.insert(nextItem, after: currentItem)
        queuedNextItem = nextItem
        queuedNextResult = result
        queuedNextURL = result.url
        AppLogger.shared.log("PLAYER", "下一集排队预缓冲 host=\(url.host ?? "local") format=\(result.format ?? "未知")")
    }

    /// 清空并中止排队中的下一集预缓冲（切别的集/停止/离页时防僵尸下载）。
    func clearQueuedNext() {
        guard let qItem = queuedNextItem else { return }
        let qResult = queuedNextResult
        queuedNextItem = nil
        queuedNextResult = nil
        queuedNextURL = nil
        qItem.cancelPendingSeeks()
        qItem.asset.cancelLoading()
        player.remove(qItem)
        if let qResult, qResult.url != loadedURL {
            Self.evictCachedAsset(for: qResult)
        }
    }

    /// 加载并从续播点开始（startAt<=0 等同普通 load）。
    func load(result: PlayResult, startAt: Double, forceFreshAsset: Bool = false) {
        let previousItem = player.currentItem
        let previousResult = lastResult
        if previousResult?.url != result.url { permissionRetryCount = 0 }
        lastResult = result
        PlayerAudioSession.activateIfNeeded()
        // 新 load 使旧 seek/计时回调全部失效。
        loadGeneration += 1
        resetSeekState()
        bufferRestoreWork?.cancel()
        bufferRestoreWork = nil
        loadStartedAt = Date()
        firstPlayRequestedAt = wantsToPlay ? loadStartedAt : nil
        readyLogged = false
        firstFrameLogged = false
        videoTrackCheckStarted = false
        peakBitRateCapped = false
        errorMessage = nil
        pendingStartAt = max(startAt, 0)
        // 续播点先显示并抑制 observer 覆盖，避免进度条先回 0 再跳续播点。
        currentTime = pendingStartAt
        pendingSeekTarget = pendingStartAt > 0 ? pendingStartAt : nil
        duration = 0
        bufferedTime = 0
        tracks = []
        videoSize = .zero
        streamInfo = VideoStreamInfo()
        streamInfoTask?.cancel()
        streamInfoTask = nil
        hasFirstFrame = false
        downloadSpeed = 0
        lastBytesTransferred = 0
        lastBytesAt = nil
        isPlaying = false
        guard let url = URL(string: result.url),
              ["http", "https", "file"].contains(url.scheme ?? "") else {
            // 非法地址也要停旧 item 并取消其底层拉流，否则错误卡下旧集继续出声/占带宽。
            clearQueuedNext()
            PlaybackProxy.cancel(hlsProxySessionId)
            hlsProxySessionId = nil
            cloudProxyActive = false
            player.pause()
            player.replaceCurrentItem(with: nil)
            previousItem?.cancelPendingSeeks()
            previousItem?.asset.cancelLoading()
            if let previousResult { Self.evictCachedAsset(for: previousResult) }
            loadedURL = nil
            let message = "播放地址不合法：\(result.url)"
            errorMessage = message
            isBuffering = false
            state = .failed(message)
            AppLogger.shared.log("PLAYER", message)
            return
        }
        isBuffering = true
        state = .loading
        loadedURL = result.url

        let formatHint = result.format?.lowercased() ?? ""
        let isHLS = formatHint.contains("m3u8") || formatHint.contains("hls")
            || url.pathExtension.lowercased() == "m3u8"
            || url.absoluteString.lowercased().contains(".m3u8")

        // 零重载连播快路：目标正好是排队预缓冲好的下一集且状态健康，直接 advanceToNextItem 接管已缓冲数据。
        if !forceFreshAsset, pendingStartAt == 0,
           !Self.isCloudAccelResult(result),
           let qItem = queuedNextItem, queuedNextURL == result.url,
           qItem.status != .failed,
           player.items().contains(where: { $0 === qItem }) {
            queuedNextItem = nil
            queuedNextResult = nil
            queuedNextURL = nil
            if let previousItem, previousItem !== qItem {
                previousItem.cancelPendingSeeks()
                previousItem.asset.cancelLoading()
                if let previousResult, previousResult.url != result.url {
                    Self.evictCachedAsset(for: previousResult)
                }
            }
            if isHLS {
                qItem.preferredPeakBitRate = Self.initialPeakBitRate
                peakBitRateCapped = true
            }
            qItem.preferredForwardBufferDuration = Self.initialForwardBuffer
            observe(item: qItem)
            player.advanceToNextItem()
            if player.currentItem !== qItem {
                player.replaceCurrentItem(with: qItem)
            }
            let alreadyReady = qItem.status == .readyToPlay
            if alreadyReady {
                readyLogged = true
                state = .ready
                if qItem.duration.seconds.isFinite { duration = qItem.duration.seconds }
                let size = qItem.presentationSize
                if size.width > 0, size.height > 0 {
                    videoSize = size
                    updateStreamResolution(size)
                }
                refreshStreamInfo(for: qItem, generation: loadGeneration)
                if let r = qItem.loadedTimeRanges.last?.timeRangeValue {
                    let end = (r.start + r.duration).seconds
                    if end.isFinite, end >= 0 { bufferedTime = end }
                }
            }
            if wantsToPlay {
                player.playImmediately(atRate: rate)
                if alreadyReady, player.timeControlStatus == .playing, canConfirmVideoFrame(for: qItem) {
                    isBuffering = false
                    markFirstFrame()
                }
            }
            AppLogger.shared.log(
                "PLAYER",
                "命中下一集预缓冲队列 host=\(url.host ?? "local") ready=\(alreadyReady) buffered=\(String(format: "%.1f", bufferedTime))s"
            )
            return
        }

        clearQueuedNext()
        // 先 prepare（302 交棒克隆需旧会话存活）再 cancel 旧会话。
        let previousSessionId = hlsProxySessionId
        let proxied = PlaybackProxy.prepare(for: result, startAt: pendingStartAt)
        if previousSessionId != proxied.sessionId {
            PlaybackProxy.cancel(previousSessionId)
        }
        hlsProxySessionId = proxied.sessionId
        cloudProxyActive = proxied.isCloud
        let asset: AVURLAsset
        if let sid = proxied.sessionId, let localURL = URL(string: proxied.urlString) {
            _ = sid
            // 本机 HLS 预拉会话不进全局 assetCache，避免 stop() 注销会话后复用失效回环地址。
            asset = AVURLAsset(url: localURL)
        } else {
            asset = Self.cachedAsset(for: result, url: url, forceFresh: forceFreshAsset)
        }
        if let previousItem, previousItem.asset !== asset {
            // 切集/切线路/切预缓冲时立刻中止旧 AVURLAsset 底层网络任务，防止旧预缓冲流与新点播流抢占同一限速代理。
            previousItem.cancelPendingSeeks()
            previousItem.asset.cancelLoading()
            if let previousResult,
               previousResult.url != result.url || forceFreshAsset {
                Self.evictCachedAsset(for: previousResult)
            }
        }

        // 必须用默认 AVPlayerItem(asset:) 而非 automaticallyLoadedAssetKeys(["duration"])：
        // 实测传入 duration 键会在重定向 MP4/HLS 上阻塞 .readyToPlay 长达 10s+；
        // 切引擎/离页时会调用 stop() 置 replaceCurrentItem(with: nil) 彻底断流，不会留僵尸连接。
        let item = AVPlayerItem(asset: asset)
        // 首帧小缓冲：先攒 1s 就播，首帧后恢复系统默认缓冲策略。
        item.preferredForwardBufferDuration = Self.initialForwardBuffer
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        // HLS 首帧低码率抢出画，首帧后放开让 ABR 升档；MP4 等直链不适用。
        if isHLS {
            item.preferredPeakBitRate = Self.initialPeakBitRate
            peakBitRateCapped = true
        }
        observe(item: item)
        player.replaceCurrentItem(with: item)
        // 有续播点时不在 t=0 抢播（避免先拉 t=0 切片再 seek 丢弃造成双倍缓冲）；
        // 等 readyToPlay 直接 seek 到续播点后再起播。
        if wantsToPlay && pendingStartAt == 0 {
            player.playImmediately(atRate: rate)
        }
        AppLogger.shared.log(
            "PLAYER",
            "load host=\(url.host ?? "local") format=\(result.format ?? "未知") "
                + "headers=\(result.headers.count)个 startAt=\(Int(pendingStartAt))s "
                + "hls=\(isHLS) proxy=\(proxied.sessionId != nil) cloud=\(proxied.isCloud) 首帧缓冲=\(Int(Self.initialForwardBuffer))s"
        )
    }

    func play() {
        wantsToPlay = true
        if !firstFrameLogged, firstPlayRequestedAt == nil {
            firstPlayRequestedAt = Date()
        }
        // 若仍有待执行的续播点，暂不从 t=0 起播，待 readyToPlay seek 落点后立刻开播。
        if pendingStartAt > 0, player.currentItem?.status != .readyToPlay {
            return
        }
        // playImmediately：不等缓冲攒够，有多少播多少（秒播/快速恢复）。
        player.playImmediately(atRate: rate)
    }

    /// 设置倍速并立即生效（暂停中只记录，下次 play 应用）。
    func setRate(_ newRate: Float) {
        rate = min(max(newRate, 0.25), 3.0)
        if wantsToPlay {
            player.playImmediately(atRate: rate)
        }
    }

    func pause() {
        wantsToPlay = false
        player.pause()
    }

    /// 彻底停止并卸载 AVPlayerItem，立刻中止底层 CoreMedia 网络连接，杜绝切引擎后僵尸拉流。
    func stop() {
        loadGeneration += 1
        wantsToPlay = false
        resetSeekState()
        bufferRestoreWork?.cancel()
        bufferRestoreWork = nil
        itemObservations.forEach { $0.invalidate() }
        itemObservations.removeAll()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let stallObserver {
            NotificationCenter.default.removeObserver(stallObserver)
            self.stallObserver = nil
        }
        if let failedToEndObserver {
            NotificationCenter.default.removeObserver(failedToEndObserver)
            self.failedToEndObserver = nil
        }
        let stoppedItem = player.currentItem
        let stoppedResult = lastResult
        clearQueuedNext()
        PlaybackProxy.cancel(hlsProxySessionId)
        hlsProxySessionId = nil
        cloudProxyActive = false
        player.pause()
        player.removeAllItems()
        // 关键：仅 replaceCurrentItem(nil) 时若 assetCache 仍强持有 AVURLAsset，
        // CoreMedia SEGPUMP 仍会继续在后台拉流 10s+；显式 cancelLoading 并淘汰缓存彻底断流。
        stoppedItem?.cancelPendingSeeks()
        stoppedItem?.asset.cancelLoading()
        if let stoppedResult {
            Self.evictCachedAsset(for: stoppedResult)
        }
        loadedURL = nil
        loadStartedAt = nil
        firstPlayRequestedAt = nil
        readyLogged = false
        firstFrameLogged = false
        videoTrackCheckStarted = false
        lastResult = nil
        pendingStartAt = 0
        isPlaying = false
        isBuffering = false
        hasFirstFrame = false
        duration = 0
        bufferedTime = 0
        currentTime = 0
        downloadSpeed = 0
        lastBytesTransferred = 0
        lastBytesAt = nil
        videoSize = .zero
        streamInfo = VideoStreamInfo()
        streamInfoTask?.cancel()
        streamInfoTask = nil
        tracks = []
        errorMessage = nil
        state = .idle
    }

    func seek(to seconds: Double) {
        var target = max(seconds, 0)
        if duration.isFinite, duration > 1 {
            // 贴近结尾 seek 易直接触发 ended/失败，留 0.25s 余量。
            target = min(target, max(duration - 0.25, 0))
        }
        seekSerial += 1
        let serial = seekSerial
        // 乐观置位 + 抑制 observer 覆盖：进度条立刻到目标且不回退。
        pendingSeekTarget = target
        seekHoldTarget = nil
        seekHoldDeadline = nil
        currentTime = target

        guard let item = player.currentItem, item.status == .readyToPlay else {
            // 尚未就绪：记为续播点，ready 后由 observe 回调执行本次 seek。
            pendingStartAt = target
            return
        }
        if activeSeek != nil {
            // 连续 seek 合并：只保留最新目标，取消在途旧 seek；
            // 旧 seek 的 completion（finished=false）里执行合并后的目标。
            queuedSeek = (serial, target)
            item.cancelPendingSeeks()
            return
        }
        performSeek(serial: serial, target: target, item: item)
    }

    private func performSeek(serial: Int, target: Double, item: AVPlayerItem) {
        activeSeek = (serial, target, Date())
        // 落点小缓冲：攒 1s 就起播，之后恢复系统默认。
        item.preferredForwardBufferDuration = Self.seekForwardBuffer
        if wantsToPlay {
            isBuffering = true
            if state == .playing || state == .ready {
                state = .buffering
            }
        }
        seekWatchdog?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            self?.seekCompleted(serial: serial, finished: false, timedOut: true)
        }
        seekWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.seekWatchdogSeconds, execute: watchdog)

        let destination = CMTime(seconds: target, preferredTimescale: 600)
        player.seek(
            to: destination,
            toleranceBefore: Self.seekTolerance,
            toleranceAfter: Self.seekTolerance
        ) { [weak self] finished in
            DispatchQueue.main.async {
                self?.seekCompleted(serial: serial, finished: finished)
            }
        }
    }

    private func seekCompleted(serial: Int, finished: Bool, timedOut: Bool = false) {
        // 已被更新的 seek / 新 load 取代的 completion 直接忽略。
        guard let active = activeSeek, active.serial == serial else { return }
        activeSeek = nil
        seekWatchdog?.cancel()
        seekWatchdog = nil
        AppLogger.shared.log(
            "PLAYER",
            "seek 目标=\(String(format: "%.1f", active.target))s "
                + "耗时=\(elapsedMs(since: active.startedAt))ms "
                + "finished=\(finished)\(timedOut ? " 超时释放" : "")"
        )
        if let queued = queuedSeek {
            queuedSeek = nil
            if timedOut {
                player.currentItem?.cancelPendingSeeks()
            }
            if let item = player.currentItem {
                // pendingSeekTarget 已是合并后的最新目标，显示保持不变。
                performSeek(serial: queued.serial, target: queued.target, item: item)
                return
            }
        }
        pendingSeekTarget = nil
        if finished {
            // 落点可能在容差内偏早：显示保持目标，待实际播放追上再跟随。
            seekHoldTarget = active.target
            seekHoldDeadline = Date().addingTimeInterval(seekHoldWindow)
            currentTime = active.target
            scheduleBufferRestore()
            if wantsToPlay {
                // 缓冲不足也先播：automaticallyWaits=false + playImmediately。
                player.playImmediately(atRate: rate)
            } else {
                // 暂停预缓冲 seek 到续播点后 preroll 攒首帧。
                player.preroll(atRate: rate) { _ in }
            }
        } else {
            // 被取消/超时且无后续目标：释放抑制，按实际位置同步。
            if timedOut {
                player.currentItem?.cancelPendingSeeks()
            }
            seekHoldTarget = nil
            seekHoldDeadline = nil
            let actual = player.currentTime().seconds
            currentTime = actual.isFinite ? max(actual, 0) : active.target
            scheduleBufferRestore()
            // seek 超时（续播点 Range 拉取卡住）此前只释放抑制不
            // 起播：wantsToPlay 却永久暂停+转圈。超时后强制起播，
            // 有多少数据播多少，首帧看门狗再兜底切引擎。
            if wantsToPlay {
                isBuffering = !hasFirstFrame
                player.playImmediately(atRate: rate)
            }
        }
    }

    private func resetSeekState() {
        seekSerial += 1
        activeSeek = nil
        queuedSeek = nil
        pendingSeekTarget = nil
        seekHoldTarget = nil
        seekHoldDeadline = nil
        seekWatchdog?.cancel()
        seekWatchdog = nil
    }

    /// 首帧/seek 落点后延时恢复系统默认前向缓冲（0 = 系统自适应）。
    private func scheduleBufferRestore() {
        bufferRestoreWork?.cancel()
        let generation = loadGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.loadGeneration == generation else { return }
            self.player.currentItem?.preferredForwardBufferDuration =
                self.cloudProxyActive ? 30 : 0
        }
        bufferRestoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    // MARK: - 轨道 / 截图（安卓：音轨/字幕轨选择、截图）

    func refreshTracks() {
        guard let item = player.currentItem else { tracks = []; return }
        let generation = loadGeneration
        let asset = item.asset
        Task.detached(priority: .utility) { [weak self] in
            var result: [PlayerTrack] = []
            for (kind, characteristic) in [(PlayerTrack.Kind.audio, AVMediaCharacteristic.audible),
                                           (.subtitle, .legible)] {
                guard let group = try? await asset.loadMediaSelectionGroup(for: characteristic)
                else { continue }
                let selected = await MainActor.run {
                    item.currentMediaSelection.selectedMediaOption(in: group)
                }
                for (idx, option) in group.options.enumerated() {
                    result.append(PlayerTrack(id: "\(kind)-\(idx)", kind: kind,
                                              title: option.displayName,
                                              selected: option == selected))
                }
            }
            if result.contains(where: { $0.kind == .subtitle }) {
                let anySelected = result.contains {
                    $0.kind == .subtitle && $0.selected
                }
                result.append(PlayerTrack(id: "subtitle-off", kind: .subtitle,
                                          title: "关闭字幕",
                                          selected: !anySelected))
            }
            let snapshot = result
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.tracks = snapshot
            }
        }
    }

    /// 外挂字幕加载后关内封轨，防双显（用户可在轨道页重选）。
    func disableEmbeddedSubtitles() {
        selectTrack(PlayerTrack(id: "subtitle-off", kind: .subtitle,
                                title: "关闭字幕", selected: true))
    }

    func selectTrack(_ track: PlayerTrack) {
        guard let item = player.currentItem else { return }
        let characteristic: AVMediaCharacteristic = track.kind == .audio ? .audible : .legible
        let asset = item.asset
        Task { @MainActor [weak self] in
            guard let group = try? await asset.loadMediaSelectionGroup(for: characteristic)
            else { return }
            if track.id.hasSuffix("-off") {
                item.select(nil, in: group)
            } else {
                guard let idx = Int(track.id.split(separator: "-").last ?? ""),
                      group.options.indices.contains(idx) else { return }
                item.select(group.options[idx], in: group)
            }
            self?.refreshTracks()
        }
    }

    /// 当前帧截图（AVAssetImageGenerator）。
    func captureFrame(completion: @escaping (Data?) -> Void) {
        guard let asset = player.currentItem?.asset else { completion(nil); return }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let time = player.currentTime()
        generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, image, _, _, _ in
            let data = image.flatMap { UIImage(cgImage: $0).jpegData(compressionQuality: 0.9) }
            DispatchQueue.main.async { completion(data) }
        }
    }

    // MARK: - 内部

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch {
            AppLogger.shared.log("PLAYER", "AVAudioSession 配置失败：\(error.localizedDescription)")
        }
    }

    private func observe(item: AVPlayerItem) {
        itemObservations.forEach { $0.invalidate() }
        itemObservations = [
            item.observe(\.status, options: [.new]) { [weak self] item, _ in
                let status = item.status
                let errorText = item.error?.localizedDescription
                DispatchQueue.main.async {
                    guard let self, self.player.currentItem === item else { return }
                    switch status {
                    case .readyToPlay:
                        if !self.readyLogged {
                            self.readyLogged = true
                            AppLogger.shared.log(
                                "PLAYER",
                                "ready 耗时=\(self.elapsedMs(since: self.loadStartedAt))ms"
                            )
                        }
                        if self.state == .loading {
                            self.state = .ready
                        }
                        if self.wantsToPlay,
                           self.player.timeControlStatus == .playing {
                            if self.canConfirmVideoFrame(for: item) {
                                self.isBuffering = false
                                self.markFirstFrame()
                            } else {
                                // 视频流 ready 但尚无画面尺寸（如 HEVC-in-TS 有声无画）：
                                // 不假报首帧、保持加载态，立即启动 1.5s 无画面快检切 mpv。
                                self.isBuffering = true
                                self.startAudioOnlyCheckIfNeeded(item: item)
                            }
                        }
                        if item.duration.seconds.isFinite {
                            self.duration = item.duration.seconds
                        }
                        // 主动同步分辨率：presentationSize KVO 迟到/
                        // 漏发时 videoSize 恒 zero，全屏方向无从判定。
                        let size = item.presentationSize
                        if size.width > 0, size.height > 0,
                           self.videoSize != size {
                            self.videoSize = size
                            self.updateStreamResolution(size)
                        }
                        self.refreshStreamInfo(for: item, generation: self.loadGeneration)
                        if self.pendingStartAt > 0 {
                            let target = self.pendingStartAt
                            self.pendingStartAt = 0
                            // 直播/未知时长不 seek；点位接近结尾也不 seek。
                            if !item.duration.seconds.isFinite || target < item.duration.seconds - 5 {
                                self.seek(to: target)
                            } else {
                                if self.pendingSeekTarget != nil {
                                    // 续播点被放弃：释放 seek 前的进度抑制。
                                    self.pendingSeekTarget = nil
                                }
                                if self.wantsToPlay {
                                    self.player.playImmediately(atRate: self.rate)
                                }
                            }
                        } else {
                            // 无续播点（如 ready 前 seek 到 0）：释放进度抑制。
                            if self.activeSeek == nil {
                                self.pendingSeekTarget = nil
                            }
                            if self.wantsToPlay {
                                // ready 即抢播，不等缓冲攒够。
                                self.player.playImmediately(atRate: self.rate)
                            } else {
                                // 暂停预缓冲（详情页预解析装载）：preroll
                                // 攒首帧，点播 play() 直接出画。
                                self.player.preroll(atRate: self.rate) { _ in }
                            }
                        }
                    case .failed:
                        let message = errorText ?? "播放失败"
                        if let result = self.lastResult {
                            Self.evictCachedAsset(for: result)
                        }
                        let maxRetries = self.hasFirstFrame ? 2 : 1
                        if message.lowercased().contains("permission"),
                           self.permissionRetryCount < maxRetries, let result = self.lastResult {
                            self.permissionRetryCount += 1
                            AppLogger.shared.log("PLAYER", "permission 失败，原地重载重试 \(self.permissionRetryCount)/\(maxRetries)")
                            self.load(result: result, startAt: self.currentTime, forceFreshAsset: true)
                            if self.wantsToPlay { self.play() }
                            return
                        }
                        self.errorMessage = message
                        self.state = .failed(message)
                        self.isBuffering = false
                        self.isPlaying = false
                        self.resetSeekState()
                        AppLogger.shared.log(
                            "PLAYER",
                            "播放失败：\(message) 耗时=\(self.elapsedMs(since: self.loadStartedAt))ms"
                        )
                    case .unknown:
                        break
                    @unknown default:
                        break
                    }
                }
            },
            item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] item, _ in
                let empty = item.isPlaybackBufferEmpty
                DispatchQueue.main.async {
                    guard let self, self.player.currentItem === item,
                          empty, self.wantsToPlay else { return }
                    self.isBuffering = true
                    if self.state == .playing {
                        self.state = .buffering
                    }
                }
            },
            item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
                let size = item.presentationSize
                DispatchQueue.main.async {
                    guard let self, self.player.currentItem === item,
                          size.width > 0, size.height > 0 else { return }
                    if self.videoSize != size {
                        self.videoSize = size
                        self.updateStreamResolution(size)
                        AppLogger.shared.log(
                            "PLAYER",
                            "分辨率 \(Int(size.width))x\(Int(size.height)) "
                                + (size.width > size.height ? "横版→横屏" : "竖版→竖屏"))
                    }
                    if self.streamInfo.videoCodec.isEmpty || self.streamInfo.fps <= 0 {
                        self.refreshStreamInfo(for: item, generation: self.loadGeneration)
                    }
                    // 分辨率晚于 readyToPlay 到达时立即确认首帧，避免额外等待。
                    if !self.firstFrameLogged, self.wantsToPlay,
                       self.player.timeControlStatus == .playing,
                       item.status == .readyToPlay {
                        self.isBuffering = false
                        self.markFirstFrame()
                    }
                }
            },
            item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
                let ranges = item.loadedTimeRanges
                DispatchQueue.main.async {
                    guard let self, self.player.currentItem === item, !ranges.isEmpty else { return }
                    let pos = self.currentTime
                    let containing = ranges.first {
                        let r = $0.timeRangeValue
                        return pos >= r.start.seconds && pos <= (r.start + r.duration).seconds
                    }
                    if let r = (containing ?? ranges.last)?.timeRangeValue {
                        let end = (r.start + r.duration).seconds
                        if end.isFinite, end >= 0 { self.bufferedTime = end }
                    }
                }
            },
            item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] item, _ in
                let keepUp = item.isPlaybackLikelyToKeepUp
                DispatchQueue.main.async {
                    guard let self, self.player.currentItem === item, keepUp else { return }
                    // 首帧前不清除加载态：likelyToKeepUp 可先于出画到达，
                    // 提前清除会让加载转圈消失、黑屏无状态（用户反馈）。
                    if self.hasFirstFrame && self.isBuffering { self.isBuffering = false }
                    if self.firstFrameLogged {
                        // 缓冲已健康，提前恢复前向缓冲（网盘线 30s 抗抖动，吃满多连接流入）。
                        item.preferredForwardBufferDuration = self.cloudProxyActive ? 30 : 0
                    }
                }
            },
        ]

        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        if let stallObserver {
            NotificationCenter.default.removeObserver(stallObserver)
        }
        if let failedToEndObserver {
            NotificationCenter.default.removeObserver(failedToEndObserver)
        }
        // 卡顿/中途失败此前无监听：item 只会 unknown/bufferEmpty
        // 挂着不报错，UI 无限转圈。记录并置缓冲态，超时由上层
        // 首帧看门狗切引擎；中途失败直接报 errorMessage 触发兜底。
        stallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.player.currentItem === item else { return }
            if self.wantsToPlay { self.isBuffering = true }
            AppLogger.shared.log(
                "PLAYER",
                "播放卡顿(stall) load后=\(self.elapsedMs(since: self.loadStartedAt))ms hasFirstFrame=\(self.hasFirstFrame)")
        }
        failedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            guard let self, self.player.currentItem === item else { return }
            let message = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?
                .localizedDescription ?? "播放中断"
            // 分片 403/permission 多为源站临时鉴权抖动（真机日志
            // seek 后 permission 随即首帧、stall 后 permission 切
            // mpv 又 TLS 全灭）。同引擎原地重载重试 2 次，不切引擎。
            if let result = self.lastResult {
                Self.evictCachedAsset(for: result)
            }
            if message.lowercased().contains("permission"),
               self.permissionRetryCount < 2, let result = self.lastResult {
                self.permissionRetryCount += 1
                let at = self.currentTime
                AppLogger.shared.log("PLAYER", "permission 中断，原地重载重试 \(self.permissionRetryCount)/2 at=\(Int(at))s")
                self.load(result: result, startAt: at, forceFreshAsset: true)
                if self.wantsToPlay { self.play() }
                return
            }
            self.errorMessage = message
            self.state = .failed(message)
            self.isBuffering = false
            self.isPlaying = false
            AppLogger.shared.log("PLAYER", "播放中断失败：\(message)")
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isPlaying = false
            self.isBuffering = false
            self.state = .ended
            self.resetSeekState()
            AppLogger.shared.log("PLAYER", "播放结束")
        }
    }

    private static let audioOnlyExtensions: Set<String> = [
        "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "alac", "aiff",
    ]

    static func isAudioOnlyFormat(_ result: PlayResult?) -> Bool {
        guard let result else { return false }
        if let fmt = result.format?.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines),
           audioOnlyExtensions.contains(fmt) {
            return true
        }
        if let ext = URL(string: result.url)?.pathExtension.lowercased(),
           audioOnlyExtensions.contains(ext) {
            return true
        }
        return false
    }

    private func canConfirmVideoFrame(for item: AVPlayerItem) -> Bool {
        item.presentationSize.width > 0 || Self.isAudioOnlyFormat(lastResult)
    }

    private func updateStreamResolution(_ size: CGSize) {
        let w = Int(size.width.rounded())
        let h = Int(size.height.rounded())
        guard w > 0, h > 0 else { return }
        if streamInfo.width != w || streamInfo.height != h {
            var next = streamInfo
            next.width = w
            next.height = h
            streamInfo = next
        }
    }

    /// 异步提取 AVPlayerItem 真实轨道元数据（分辨率/帧率/编码/10bit/HDR/杜比视界），兼容 MP4 与 HLS。
    private func refreshStreamInfo(for item: AVPlayerItem, generation: Int) {
        streamInfoTask?.cancel()
        streamInfoTask = Task { [weak self] in
            guard let self else { return }
            let itemTracks = await MainActor.run { item.tracks.compactMap(\.assetTrack) }
            let videoTrack: AVAssetTrack?
            if let t = itemTracks.first(where: { $0.mediaType == .video }) {
                videoTrack = t
            } else {
                videoTrack = try? await item.asset.loadTracks(withMediaType: .video).first
            }
            let audioTrack: AVAssetTrack?
            if let t = itemTracks.first(where: { $0.mediaType == .audio }) {
                audioTrack = t
            } else {
                audioTrack = try? await item.asset.loadTracks(withMediaType: .audio).first
            }

            var width = 0
            var height = 0
            var fps: Double = 0
            var videoCodec = ""
            var audioCodec = ""
            var bitDepth = 0
            var dynamicRange: VideoDynamicRange = .sdr

            if let videoTrack {
                if let rate = try? await videoTrack.load(.nominalFrameRate), rate > 0 {
                    fps = Double(rate)
                }
                if let natural = try? await videoTrack.load(.naturalSize),
                   let transform = try? await videoTrack.load(.preferredTransform) {
                    let display = natural.applying(transform)
                    let dw = Int(abs(display.width).rounded())
                    let dh = Int(abs(display.height).rounded())
                    if dw > 0, dh > 0 {
                        width = dw
                        height = dh
                    }
                }
                if let descriptions = try? await videoTrack.load(.formatDescriptions),
                   let desc = descriptions.first {
                    let sub = CMFormatDescriptionGetMediaSubType(desc)
                    let fourCC = Self.fourCCString(sub)
                    videoCodec = VideoStreamInfo.normalizeVideoCodec(fourCC)
                    let ext = (CMFormatDescriptionGetExtensions(desc) as? [CFString: Any]) ?? [:]
                    let transfer = ext[kCMFormatDescriptionExtension_TransferFunction] as? String
                    let primaries = ext[kCMFormatDescriptionExtension_ColorPrimaries] as? String
                    let matrix = ext[kCMFormatDescriptionExtension_YCbCrMatrix] as? String
                    let atoms = ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] as? [String: Any]
                    let atomKeys = Set((atoms?.keys ?? [:].keys).map { $0.lowercased() })
                    let hasDV = atomKeys.contains("dvcc") || atomKeys.contains("dvvc") || atomKeys.contains("dvwc")
                    let hasVivid = atomKeys.contains("cuva")
                    let bpc = (ext[kCMFormatDescriptionExtension_BitsPerComponent] as? NSNumber)?.intValue ?? 0
                    let is10BitColor = (transfer?.contains("2084") == true)
                        || (transfer?.contains("HLG") == true)
                        || (primaries?.contains("2020") == true)
                    bitDepth = VideoStreamInfo.inferBitDepth(
                        pixelFormat: nil,
                        profile: hasDV ? "dolby" : nil,
                        bitsPerComponent: bpc > 0 ? bpc : (is10BitColor ? 10 : 0)
                    )
                    dynamicRange = VideoStreamInfo.classifyDynamicRange(
                        transfer: transfer,
                        primaries: primaries,
                        colormatrix: matrix,
                        codec: fourCC,
                        hasDolbyVision: hasDV,
                        hasVividMeta: hasVivid
                    )
                }
            }
            if let audioTrack,
               let descriptions = try? await audioTrack.load(.formatDescriptions),
               let desc = descriptions.first {
                let sub = CMFormatDescriptionGetMediaSubType(desc)
                audioCodec = VideoStreamInfo.normalizeAudioCodec(Self.fourCCString(sub))
            }

            await MainActor.run {
                guard !Task.isCancelled, self.loadGeneration == generation,
                      self.player.currentItem === item else { return }
                let pres = item.presentationSize
                let finalW = pres.width > 0 ? Int(pres.width.rounded()) : width
                let finalH = pres.height > 0 ? Int(pres.height.rounded()) : height
                if self.videoSize == .zero, finalW > 0, finalH > 0 {
                    self.videoSize = CGSize(width: finalW, height: finalH)
                }
                var next = self.streamInfo
                if finalW > 0, finalH > 0 {
                    next.width = finalW
                    next.height = finalH
                }
                if fps > 0 { next.fps = fps }
                if !videoCodec.isEmpty { next.videoCodec = videoCodec }
                if !audioCodec.isEmpty { next.audioCodec = audioCodec }
                if bitDepth > 0 { next.bitDepth = bitDepth }
                if dynamicRange != .sdr || next.dynamicRange == .sdr {
                    next.dynamicRange = dynamicRange
                }
                if self.streamInfo != next {
                    self.streamInfo = next
                }
            }
        }
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        String(bytes: [
            UInt8((code >> 24) & 0xff),
            UInt8((code >> 16) & 0xff),
            UInt8((code >> 8) & 0xff),
            UInt8(code & 0xff),
        ], encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
    }

    /// 视频轨核查与有声无画快检：
    /// Apple AVPlayer 原生不支持 MPEG-TS 封装内的 HEVC（H.265），会只解 AAC 音频、
    /// 呈现 0x0 黑屏（全屏甚至弹出系统灰色音频大图标）。
    /// 实测所有可播视频流在 readyToPlay 时 presentationSize 均已非零；
    /// 若在播 1.5s 后仍为 0x0（且非纯音频格式），立刻停播报错并触发切 mpv，
    /// 把原先 6s 的黑屏白等压至 1.5s，且全屏不闪黑屏/音频图标。
    private func startAudioOnlyCheckIfNeeded(item: AVPlayerItem) {
        guard !videoTrackCheckStarted else { return }
        videoTrackCheckStarted = true
        let generation = loadGeneration
        let isAudioOnly = Self.isAudioOnlyFormat(lastResult)
        Task { @MainActor [weak self] in
            let tracks = (try? await item.asset.loadTracks(withMediaType: .video)) ?? []
            guard let self, self.loadGeneration == generation,
                  self.player.currentItem === item else { return }
            var codec = "none"
            if let t = tracks.first,
               let descs = try? await t.load(.formatDescriptions),
               let d = descs.first {
                let sub = CMFormatDescriptionGetMediaSubType(d)
                codec = String(bytes: [UInt8((sub >> 24) & 0xff), UInt8((sub >> 16) & 0xff),
                                       UInt8((sub >> 8) & 0xff), UInt8(sub & 0xff)],
                               encoding: .ascii) ?? "?"
            }
            AppLogger.shared.log("PLAYER", "AV 视频轨 count=\(tracks.count) codec=\(codec) size=\(Int(item.presentationSize.width))x\(Int(item.presentationSize.height))")
            guard !isAudioOnly, item.presentationSize.width == 0 else { return }

            // 轮询 1.5s（仅在真正 playing 期间累计，暂停或缓冲不误杀）。
            var playingWithoutVideo = 0.0
            while playingWithoutVideo < 1.5 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled, self.loadGeneration == generation,
                      self.player.currentItem === item, self.errorMessage == nil else { return }
                if item.presentationSize.width > 0 {
                    if self.wantsToPlay, self.player.timeControlStatus == .playing,
                       item.status == .readyToPlay {
                        self.isBuffering = false
                        self.markFirstFrame()
                    }
                    return
                }
                if self.wantsToPlay, self.player.timeControlStatus == .playing {
                    playingWithoutVideo += 0.15
                }
            }
            guard self.loadGeneration == generation,
                  self.player.currentItem === item, self.wantsToPlay,
                  self.errorMessage == nil,
                  item.presentationSize.width == 0 else { return }
            AppLogger.shared.log("PLAYER", "AV 1.5s 无画面尺寸（疑 HEVC-TS 有声无画 codec=\(codec)），报错切引擎")
            self.player.pause()
            self.isPlaying = false
            self.isBuffering = false
            let msg = "无画面（仅音频），切换引擎"
            self.errorMessage = msg
            self.state = .failed(msg)
        }
    }

    /// 首帧标记（item ready、在播且画面尺寸有效时调用一次）。
    private func markFirstFrame() {
        guard !firstFrameLogged, loadStartedAt != nil else { return }
        firstFrameLogged = true
        hasFirstFrame = true
        AppLogger.shared.log(
            "PLAYER",
            "首帧 load→首帧=\(elapsedMs(since: loadStartedAt))ms "
                + "play→首帧=\(elapsedMs(since: firstPlayRequestedAt))ms"
        )
        if peakBitRateCapped {
            peakBitRateCapped = false
            player.currentItem?.preferredPeakBitRate = 0
        }
        // 轨信息检查延后到首帧出画后，不与首帧解码抢 I/O。
        if let item = player.currentItem {
            startAudioOnlyCheckIfNeeded(item: item)
            refreshTracks()
        }
        scheduleBufferRestore()
    }

    private func apply(timeControlStatus status: AVPlayer.TimeControlStatus) {
        switch status {
        case .playing:
            isPlaying = true
            state = .playing
            // playImmediately 后 timeControlStatus 可在 item 未
            // ready 时先报 playing（pos/duration/分辨率全零、黑屏
            // 无加载浮层，复验收实测）。首帧必须以 item ready
            // 且非纯音频黑屏为准，未出画保持缓冲态让浮层如实显示。
            if let item = player.currentItem, item.status == .readyToPlay {
                if canConfirmVideoFrame(for: item) {
                    isBuffering = false
                    markFirstFrame()
                } else {
                    isBuffering = wantsToPlay
                    startAudioOnlyCheckIfNeeded(item: item)
                }
            } else {
                isBuffering = wantsToPlay
            }
        case .waitingToPlayAtSpecifiedRate:
            isPlaying = false
            isBuffering = wantsToPlay
            if wantsToPlay, state != .loading {
                state = .buffering
            }
        case .paused:
            isPlaying = false
            // 加载中 wantsToPlay 时 paused 回调不清除加载态（竞态黑屏无转圈）。
            if !(wantsToPlay && !hasFirstFrame) { isBuffering = false }
            if state == .playing || state == .buffering {
                state = .paused
            }
        @unknown default:
            break
        }
    }
}
