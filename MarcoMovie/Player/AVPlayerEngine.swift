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
    /// 底层播放器，供 `AVPlayerViewController` 挂载。
    let player = AVPlayer()

    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isBuffering = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var state: PlayerState = .idle
    /// 倍速（0.5~2.0），play 时生效；系统控件暂停/恢复后由 play() 重新应用。
    @Published private(set) var rate: Float = 1.0
    @Published private(set) var bufferedTime: Double = 0
    @Published private(set) var tracks: [PlayerTrack] = []

    // MARK: - 秒播 / seek 参数

    /// 首帧前向缓冲目标（秒）：小缓冲抢首帧，首帧后恢复系统默认。
    private static let initialForwardBuffer: TimeInterval = 2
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
    private var wantsToPlay = false
    /// 续播点：item ready 后 seek 一次（load 时直接 seek 会被重置）。
    private var pendingStartAt: Double = 0

    // MARK: - 计时 / 代际（防旧 item 回调串扰新 load）

    private var loadGeneration = 0
    private var loadStartedAt: Date?
    /// 首次请求播放时刻：首帧日志同时报 load→首帧 与 play→首帧，
    /// 区分「加载慢」与「load 后用户迟迟未点播放」。
    private var firstPlayRequestedAt: Date?
    private var readyLogged = false
    private var firstFrameLogged = false
    /// 当前 item 是否被首帧低码率封顶（首帧后需放开）。
    private var peakBitRateCapped = false
    private var bufferRestoreWork: DispatchWorkItem?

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
            if let itemDuration = self.player.currentItem?.duration.seconds, itemDuration.isFinite {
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
        seekWatchdog?.cancel()
        bufferRestoreWork?.cancel()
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
    private static func cachedAsset(for result: PlayResult, url: URL) -> AVURLAsset {
        let key = assetCacheKey(for: result)
        return assetCacheLock.withLock {
            if let cached = assetCache[key] { return cached }
            let options: [String: Any]? = result.headers.isEmpty
                ? nil : ["AVURLAssetHTTPHeaderFieldsKey": result.headers]
            let asset = AVURLAsset(url: url, options: options)
            if assetCache.count >= 8 { assetCache.removeAll() }
            assetCache[key] = asset
            return asset
        }
    }
    static func prewarm(result: PlayResult) {
        guard let url = URL(string: result.url),
              ["http", "https", "file"].contains(url.scheme ?? "") else { return }
        let asset = cachedAsset(for: result, url: url)
        Task.detached(priority: .utility) { _ = try? await asset.load(.isPlayable, .duration) }
    }

    /// 加载并从续播点开始（startAt<=0 等同普通 load）。
    func load(result: PlayResult, startAt: Double) {
        PlayerAudioSession.activateIfNeeded()
        // 新 load 使旧 seek/计时回调全部失效。
        loadGeneration += 1
        let generation = loadGeneration
        resetSeekState()
        bufferRestoreWork?.cancel()
        bufferRestoreWork = nil
        loadStartedAt = Date()
        firstPlayRequestedAt = wantsToPlay ? loadStartedAt : nil
        readyLogged = false
        firstFrameLogged = false
        peakBitRateCapped = false
        errorMessage = nil
        pendingStartAt = max(startAt, 0)
        // 续播点先显示并抑制 observer 覆盖，避免进度条先回 0 再跳续播点。
        currentTime = pendingStartAt
        pendingSeekTarget = pendingStartAt > 0 ? pendingStartAt : nil
        duration = 0
        bufferedTime = 0
        tracks = []
        isPlaying = false
        guard let url = URL(string: result.url),
              ["http", "https", "file"].contains(url.scheme ?? "") else {
            let message = "播放地址不合法：\(result.url)"
            errorMessage = message
            isBuffering = false
            state = .failed(message)
            AppLogger.shared.log("PLAYER", message)
            return
        }
        isBuffering = true
        state = .loading

        let asset = Self.cachedAsset(for: result, url: url)

        // 异步预加载 playable：与建 item 并行触发系统提前拉取/解析，不阻塞起播路径。
        Task { @MainActor [weak self] in
            do {
                let playable = try await asset.load(.isPlayable)
                guard let self, self.loadGeneration == generation else { return }
                AppLogger.shared.log(
                    "PLAYER",
                    "asset 预加载完成 playable=\(playable) "
                        + "耗时=\(self.elapsedMs(since: self.loadStartedAt))ms"
                )
            } catch {
                guard let self, self.loadGeneration == generation else { return }
                AppLogger.shared.log(
                    "PLAYER",
                    "asset 预加载失败：\(error.localizedDescription) "
                        + "耗时=\(self.elapsedMs(since: self.loadStartedAt))ms"
                )
            }
        }

        let item = AVPlayerItem(asset: asset)
        // 首帧小缓冲：先攒 2s 就播，首帧后恢复系统默认缓冲策略。
        item.preferredForwardBufferDuration = Self.initialForwardBuffer
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        // HLS 首帧低码率抢出画，首帧后放开让 ABR 升档；MP4 等直链不适用。
        let formatHint = result.format?.lowercased() ?? ""
        let isHLS = formatHint.contains("m3u8") || formatHint.contains("hls")
            || url.pathExtension.lowercased() == "m3u8"
            || url.absoluteString.lowercased().contains(".m3u8")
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
                + "hls=\(isHLS) 首帧缓冲=\(Int(Self.initialForwardBuffer))s"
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
            self.player.currentItem?.preferredForwardBufferDuration = 0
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
            let snapshot = result
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.tracks = snapshot
            }
        }
    }

    func selectTrack(_ track: PlayerTrack) {
        guard let item = player.currentItem else { return }
        let characteristic: AVMediaCharacteristic = track.kind == .audio ? .audible : .legible
        let asset = item.asset
        Task { @MainActor [weak self] in
            guard let group = try? await asset.loadMediaSelectionGroup(for: characteristic),
                  let idx = Int(track.id.split(separator: "-").last ?? ""),
                  group.options.indices.contains(idx) else { return }
            item.select(group.options[idx], in: group)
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
                        self.refreshTracks()
                        if self.state == .loading {
                            self.state = .ready
                        }
                        if item.duration.seconds.isFinite {
                            self.duration = item.duration.seconds
                        }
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
                            }
                        }
                    case .failed:
                        let message = errorText ?? "播放失败"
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
            item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] item, _ in
                let keepUp = item.isPlaybackLikelyToKeepUp
                DispatchQueue.main.async {
                    guard let self, self.player.currentItem === item, keepUp else { return }
                    self.isBuffering = false
                    if self.firstFrameLogged {
                        // 缓冲已健康，提前恢复系统默认前向缓冲。
                        item.preferredForwardBufferDuration = 0
                    }
                }
            },
        ]

        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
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

    private func apply(timeControlStatus status: AVPlayer.TimeControlStatus) {
        switch status {
        case .playing:
            isPlaying = true
            isBuffering = false
            state = .playing
            if !firstFrameLogged, loadStartedAt != nil {
                firstFrameLogged = true
                AppLogger.shared.log(
                    "PLAYER",
                    "首帧(playing) load→首帧=\(elapsedMs(since: loadStartedAt))ms "
                        + "play→首帧=\(elapsedMs(since: firstPlayRequestedAt))ms"
                )
                if peakBitRateCapped {
                    // 首帧已出画：放开码率封顶，ABR 自动升档。
                    peakBitRateCapped = false
                    player.currentItem?.preferredPeakBitRate = 0
                }
                scheduleBufferRestore()
            }
        case .waitingToPlayAtSpecifiedRate:
            isPlaying = false
            isBuffering = wantsToPlay
            if wantsToPlay, state != .loading {
                state = .buffering
            }
        case .paused:
            isPlaying = false
            isBuffering = false
            if state == .playing || state == .buffering {
                state = .paused
            }
        @unknown default:
            break
        }
    }
}
