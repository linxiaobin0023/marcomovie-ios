import AVFoundation
import Combine
import Foundation
import MediaPlayer

/// 播放器抽象层。
///
/// 安卓版 MarcoMovie 是双播放器：ExoPlayer + mpv。iOS 版对应为：
/// - `AVPlayerEngine`：系统 AVPlayer，HLS/MP4 直链、PiP、AirPlay、后台音频（已可运行）
/// - `MPVPlayerEngine`：mpv（MPVKit LGPL，见 `MPVPlayerEngine.swift`；
///   无 MM_MPV_ENGINE 时为占位实现），负责 AVPlayer 不支持的
///   格式/编码、字幕与弹幕合成等
///
/// 上层（Features）只依赖本协议与 `PlayerState`，按 `PlayResult.format`
/// 或用户设置选择具体引擎。
protocol PlayerEngine: AnyObject {
    /// 当前是否正在播放（缓冲等待不算播放中）。
    var isPlaying: Bool { get }

    /// 加载播放地址（不自动播放，调用方随后 `play()`）。
    func load(result: PlayResult)

    /// 开始/恢复播放。
    func play()

    /// 暂停播放（保留进度）。
    func pause()

    /// 彻底停止播放并释放当前网络拉流/缓冲，避免切引擎、切集或离页后后台僵尸下载抢占带宽。
    func stop()

    /// 跳转到指定秒数。
    func seek(to seconds: Double)
}

/// 进程级音频会话初始化（后台队列一次性激活，避免每次 load() 在主线程做同步 IPC）。
enum PlayerAudioSession {
    private static let queue = DispatchQueue(label: "app.marcomovie.audiosession", qos: .userInitiated)
    private static var configured = false

    static func activateIfNeeded() {
        queue.async {
            guard !configured else { return }
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .moviePlayback)
                try session.setActive(true)
                configured = true
            } catch {
                AppLogger.shared.log("PLAYER", "AVAudioSession 配置失败：\(error.localizedDescription)")
            }
        }
    }
}

/// 高频播放时间轴（独立于引擎低频状态对象）：
/// 仅由进度条、时间文本、弹幕与字幕等叶节点订阅，彻底避免播放中 4–8Hz 时间/缓冲/网速
/// 刷新触发 2,000 行 PlayerView 与底层 InlineMiniPlayer 整棵重绘。
final class PlaybackTimeline: ObservableObject {
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var bufferedTime: Double = 0
    @Published private(set) var downloadSpeed: Double = 0
    /// 速率口径标注：「网盘加速」=代理上游流入，「引擎缓冲」=引擎读速。
    @Published private(set) var downloadSpeedLabel: String = ""

    /// 最近一次时间推进锚点（系统单调时钟），供 60–120fps 弹幕 Canvas 平滑插值。
    private(set) var anchorUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private(set) var anchorTime: Double = 0

    func updateCurrentTime(_ value: Double) {
        let clamped = value.isFinite ? max(value, 0) : 0
        let now = ProcessInfo.processInfo.systemUptime
        anchorTime = clamped
        anchorUptime = now
        if clamped == 0 && currentTime == 0 { return }
        if abs(clamped - currentTime) >= 0.05 || (clamped == 0 && currentTime != 0) {
            currentTime = clamped
        }
    }

    func updateDuration(_ value: Double) {
        let clamped = value.isFinite ? max(value, 0) : 0
        if clamped == 0 && duration == 0 { return }
        if abs(clamped - duration) >= 0.5 || (clamped == 0 && duration != 0) {
            duration = clamped
        }
    }

    func updateBufferedTime(_ value: Double) {
        let clamped = value.isFinite ? max(value, 0) : 0
        if clamped == 0 && bufferedTime == 0 { return }
        if abs(clamped - bufferedTime) >= 0.5 || (clamped == 0 && bufferedTime != 0) {
            bufferedTime = clamped
        }
    }

    func updateDownloadSpeed(_ value: Double, label: String = "") {
        let clamped = value.isFinite ? max(value, 0) : 0
        if downloadSpeedLabel != label {
            downloadSpeedLabel = label
        }
        if clamped == 0 && downloadSpeed == 0 { return }
        if abs(clamped - downloadSpeed) >= 4096 || (clamped == 0 && downloadSpeed != 0) {
            downloadSpeed = clamped
        }
    }

    /// 供 60–120fps 弹幕插值：两次引擎 tick 之间按倍速线性推演，最多外推 1.2s 防止停播漂移。
    func interpolatedTime(isPlaying: Bool, rate: Float) -> Double {
        guard isPlaying else { return currentTime }
        let dt = max(0, min(ProcessInfo.processInfo.systemUptime - anchorUptime, 1.2))
        return anchorTime + dt * Double(max(rate, 0.25))
    }
}

/// 音频生命周期纯逻辑（来电/闹钟等中断、耳机拔出、锁屏控制）：
/// 中断开始与耳机拔出立即暂停；中断结束永不自动续播——哪怕系统
/// 给 shouldResume，也等用户点播放或锁屏按播放，避免摘耳机/挂电话
/// 后突然外放（2026-12-24 批次2 状态诚实）。
enum AudioLifecyclePolicy {
    enum Event: Equatable {
        case interruptionBegan
        case interruptionEnded(shouldResume: Bool)
        case routeOldDeviceUnavailable
        case routeOther
    }
    enum Action: Equatable { case pause, none }

    static func action(for event: Event, wantsToPlay: Bool) -> Action {
        switch event {
        case .interruptionBegan, .routeOldDeviceUnavailable:
            return wantsToPlay ? .pause : .none
        case .interruptionEnded, .routeOther:
            return .none
        }
    }

    /// 锁屏切换键：按当前播放意图翻转，不看 isPlaying
    /// （缓冲中 isPlaying=false 但意图在播，切换应是暂停）。
    static func toggleTarget(wantsToPlay: Bool) -> Bool { !wantsToPlay }
}

/// 跨小窗与全屏共享的播放会话容器：小窗转全屏时只重新挂载渲染层，
/// 不销毁引擎、不断流、不二次缓冲（实现 < 16ms 无缝衔接）。
final class PlayerSession: ObservableObject {
    let avEngine = AVPlayerEngine()
    let mpvEngine = MPVPlayerEngine()

    /// 当前已加载的播放结果与引擎，用于小窗→全屏判断零重载接管。
    /// 会话是「当前在播什么、用什么引擎」的唯一真相：手动/自动切引擎
    /// 后 activeKind 与格式推导可以不一致，UI 读状态必须以会话为准，
    /// 格式推导只用于尚未加载的新结果选引擎。@Published 使小窗在
    /// 全屏切引擎返回后能跟随刷新，而不是停留在旧引擎的假状态上。
    @Published var activeURL: String? {
        didSet { if activeURL != nil { Self.remoteTarget = self } }
    }
    @Published var activeKind: PlayerEngineKind? {
        didSet {
            // 切引擎/切集后静音偏好跟随新引擎（不重应用会切
            // 过去突然出声）。只在用户于主播放器明确设过静音
            // 后才介入，短剧自有静音逻辑不受影响。
            if mutePreferenceSet { applyMute() }
        }
    }

    /// 主播放器静音偏好（小窗/竖屏/横屏共用同一会话状态，
    /// 此前主播放器三处都没有静音钮，只有短剧有，用户横屏
    /// 找不到静音）。AV/mpv 均原生静音，不压系统音量。
    @Published private(set) var isMuted = false
    private var mutePreferenceSet = false

    func setMuted(_ muted: Bool) {
        mutePreferenceSet = true
        isMuted = muted
        applyMute()
    }

    func toggleMuted() { setMuted(!isMuted) }

    private func applyMute() {
        avEngine.player.isMuted = isMuted
        mpvEngine.setMuted(isMuted)
        AppLogger.shared.log(
            "PLAYER",
            "mute applied kind=\(activeKind?.rawValue ?? "none") muted=\(isMuted) avMuted=\(avEngine.player.isMuted) mpvMuted=\(mpvEngine.isMuted)")
    }

    /// 外部（音频中断/耳机拔出/锁屏键）改播放意图时回调上层
    /// 同步自己的意图镜像（如短剧 wantsPlay/userPaused），
    /// 防上层以为还在播、回前台擅自续播。
    var onExternalIntentChanged: ((Bool) -> Void)?

    init() {
        Self.installLifecycleHandlersIfNeeded()
        Self.liveSessions[ObjectIdentifier(self)] = WeakSession(self)
    }

    // MARK: 音频生命周期与锁屏控制（全会话共用一套监听）

    private final class WeakSession {
        weak var value: PlayerSession?
        init(_ value: PlayerSession) { self.value = value }
    }
    private static var liveSessions: [ObjectIdentifier: WeakSession] = [:]
    private static weak var remoteTarget: PlayerSession?
    private static var lifecycleInstalled = false

    private static func installLifecycleHandlersIfNeeded() {
        guard !lifecycleInstalled else { return }
        lifecycleInstalled = true
        let center = NotificationCenter.default
        center.addObserver(forName: AVAudioSession.interruptionNotification,
                           object: AVAudioSession.sharedInstance(), queue: .main) { note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            if raw == AVAudioSession.InterruptionType.began.rawValue {
                broadcast(.interruptionBegan)
            } else if raw == AVAudioSession.InterruptionType.ended.rawValue {
                let opts = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let shouldResume = AVAudioSession.InterruptionOptions(rawValue: opts)
                    .contains(.shouldResume)
                // 只记录不续播：恢复交给用户/锁屏键。
                AppLogger.shared.log("PLAYER",
                    "audio interruption ended shouldResume=\(shouldResume) autoResume=false")
                broadcast(.interruptionEnded(shouldResume: shouldResume))
            }
        }
        center.addObserver(forName: AVAudioSession.routeChangeNotification,
                           object: AVAudioSession.sharedInstance(), queue: .main) { note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            if raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                broadcast(.routeOldDeviceUnavailable)
            }
        }
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.isEnabled = true
        commands.playCommand.addTarget { _ in
            guard let target = remoteTarget, target.activeKind != nil else { return .noSuchContent }
            target.applyExternalIntent(true)
            return .success
        }
        commands.pauseCommand.isEnabled = true
        commands.pauseCommand.addTarget { _ in
            guard let target = remoteTarget, target.activeKind != nil else { return .noSuchContent }
            target.applyExternalIntent(false)
            return .success
        }
        commands.togglePlayPauseCommand.isEnabled = true
        commands.togglePlayPauseCommand.addTarget { _ in
            guard let target = remoteTarget, target.activeKind != nil else { return .noSuchContent }
            target.applyExternalIntent(
                AudioLifecyclePolicy.toggleTarget(wantsToPlay: target.wantsActive))
            return .success
        }
        commands.changePlaybackPositionCommand.isEnabled = true
        commands.changePlaybackPositionCommand.addTarget { event in
            guard let target = remoteTarget, target.activeKind != nil,
                  let seek = event as? MPChangePlaybackPositionCommandEvent
            else { return .noSuchContent }
            target.seekActive(to: seek.positionTime)
            return .success
        }
    }

    private static func broadcast(_ event: AudioLifecyclePolicy.Event) {
        liveSessions = liveSessions.filter { $0.value.value != nil }
        for box in liveSessions.values {
            box.value?.handleAudioEvent(event)
        }
    }

    private func handleAudioEvent(_ event: AudioLifecyclePolicy.Event) {
        guard AudioLifecyclePolicy.action(for: event, wantsToPlay: wantsAny)
                == .pause else { return }
        pauseAll()
        onExternalIntentChanged?(false)
        AppLogger.shared.log("PLAYER", "audio lifecycle pause event=\(event)")
    }

    /// 任一引擎有播放意图（含缓冲中意图在播）。
    var wantsAny: Bool {
        avEngine.wantsToPlay || mpvEngine.wantsToPlay
    }

    var wantsActive: Bool {
        switch activeKind {
        case .avPlayer: return avEngine.wantsToPlay
        case .mpv: return mpvEngine.wantsToPlay
        case nil: return wantsAny
        }
    }

    private func applyExternalIntent(_ play: Bool) {
        if play {
            switch activeKind {
            case .avPlayer: avEngine.play()
            case .mpv: mpvEngine.play()
            case nil: return
            }
        } else {
            pauseAll()
        }
        onExternalIntentChanged?(play)
    }

    private func seekActive(to seconds: Double) {
        switch activeKind {
        case .avPlayer: avEngine.seek(to: seconds)
        case .mpv: mpvEngine.seek(to: seconds)
        case nil: break
        }
    }

    /// 某结果当前实际在播的引擎：会话记录与该结果一致时以会话为准，
    /// 否则（尚未加载/预缓冲的是别集）才按格式推导待加载引擎。
    func kind(for result: PlayResult) -> PlayerEngineKind {
        if activeURL == result.url, let activeKind { return activeKind }
        return PlayerEngineSelection.preferredKind(for: result)
    }

    func pauseAll() {
        avEngine.pause()
        mpvEngine.pause()
    }

    /// 彻底停止全部引擎拉流并清空会话记录（关闭小窗/离页/切集/超时用）。
    func stopAll() {
        avEngine.stop()
        mpvEngine.stop()
        activeURL = nil
        activeKind = nil
    }

    /// 停止非活动引擎，杜绝多引擎并发抢占限速带宽。
    func stopInactive(keeping kind: PlayerEngineKind) {
        switch kind {
        case .avPlayer:
            mpvEngine.stop()
        case .mpv:
            avEngine.stop()
        }
    }
}

/// 播放器状态机说明（具体引擎以 `@Published var state` 暴露，供 UI 绑定）。
///
/// 状态流转：
/// `idle` --load--> `loading` --首帧就绪--> `ready` --play--> `playing`
/// `playing` <--> `paused`（play/pause 切换）
/// `playing` --> `buffering`（网络等待）--> `playing`（缓冲恢复）
/// `playing` --> `ended`（播放到结尾）
/// 任意状态 --加载/播放失败--> `failed(message)`
enum PlayerState: Equatable {
    /// 尚未加载任何内容。
    case idle
    /// 已 load，正在拉取/解析媒体。
    case loading
    /// 媒体就绪，可播放。
    case ready
    /// 正在播放。
    case playing
    /// 已暂停（保留进度）。
    case paused
    /// 缓冲中（等待数据）。
    case buffering
    /// 播放结束。
    case ended
    /// 加载或播放失败，附带可展示的错误信息。
    case failed(String)
}

/// 真实解码视频流的动态范围分级（基于底层轨道/像素缓冲色彩参数，绝不凭线路名瞎猜）。
enum VideoDynamicRange: String, Equatable {
    case sdr = ""
    case wideColor = "广色域"
    case hlg = "HLG"
    case hdr10 = "HDR10"
    case hdrVivid = "臻彩HDR"
    case dolbyVision = "杜比视界"

    var isHDR: Bool {
        switch self {
        case .hlg, .hdr10, .hdrVivid, .dolbyVision: return true
        case .sdr, .wideColor: return false
        }
    }
}

/// 播放器真实流媒体画质信息（AVPlayer / mpv 统一上报的单一真相源）。
struct VideoStreamInfo: Equatable {
    var width: Int = 0
    var height: Int = 0
    var fps: Double = 0
    var videoCodec: String = ""
    var audioCodec: String = ""
    var bitDepth: Int = 0
    var dynamicRange: VideoDynamicRange = .sdr

    var hasResolution: Bool { width > 0 && height > 0 }

    /// 基于真实像素尺寸的清晰度分级（同时兼容 16:9、2.39:1 宽银幕如 3840×1608 / 1920×800 与竖屏视频）。
    /// 未解码出分辨率前返回 nil，绝不拿源站营销线路名冒充 4K。
    var resolutionLabel: String? {
        guard width > 0, height > 0 else { return nil }
        let longSide = max(width, height)
        let shortSide = min(width, height)
        if longSide >= 7600 || shortSide >= 4000 { return "8K" }
        if longSide >= 3800 || shortSide >= 2000 { return "4K" }
        if longSide >= 2500 || shortSide >= 1350 { return "2K" }
        if longSide >= 1860 || shortSide >= 960 { return "1080P" }
        if longSide >= 1200 || shortSide >= 640 { return "720P" }
        if longSide >= 920 || shortSide >= 520 { return "540P" }
        if longSide >= 720 || shortSide >= 440 { return "480P" }
        return "标清"
    }

    /// 真实分辨率分级权重（8K=5 / 4K=4 / 2K=3 / 1080P=2 / 720P=1 / 其他=0）。
    var resolutionTier: Int {
        switch resolutionLabel {
        case "8K": return 5
        case "4K": return 4
        case "2K": return 3
        case "1080P": return 2
        case "720P": return 1
        default: return 0
        }
    }

    var isReal4KOrAbove: Bool { resolutionTier >= 4 }

    var fpsLabel: String? {
        guard fps.isFinite, fps >= 1 else { return nil }
        return "\(Int(fps.rounded()))fps"
    }

    var isHighFrameRate: Bool { fps.isFinite && fps >= 48 }

    /// 动态范围/臻彩徽章：严格以真实色彩元数据为准；仅在流本身具备 HDR/10bit/广色域特征时，
    /// 才结合源站线路提示（如「臻彩」「Vivid」）区分展示「臻彩HDR / 臻彩」，绝不对普通 8bit SDR 挂假标识。
    func dynamicRangeBadge(lineHint: String = "") -> String? {
        let upperHint = lineHint.uppercased()
        let hintsZhencai = upperHint.contains("臻彩") || upperHint.contains("VIVID")
        switch dynamicRange {
        case .dolbyVision:
            return "杜比视界"
        case .hdrVivid:
            return "臻彩HDR"
        case .hdr10:
            return hintsZhencai ? "臻彩HDR" : "HDR10"
        case .hlg:
            return hintsZhencai ? "臻彩HLG" : "HLG"
        case .wideColor:
            if hintsZhencai { return "臻彩" }
            return bitDepth >= 10 ? "10bit" : nil
        case .sdr:
            if hintsZhencai && bitDepth >= 10 { return "臻彩" }
            return nil
        }
    }

    /// 播放器「视频规格」详情摘要（用于全屏更多面板核验真实参数）。
    func detailSummary(lineHint: String = "") -> String? {
        var parts: [String] = []
        if hasResolution {
            let res = resolutionLabel.map { "\($0) (\(width)×\(height))" } ?? "\(width)×\(height)"
            parts.append(res)
        }
        if let dr = dynamicRangeBadge(lineHint: lineHint) {
            parts.append(dr)
        }
        if let fpsLabel {
            parts.append(fpsLabel)
        }
        if !videoCodec.isEmpty {
            parts.append(videoCodec)
        }
        if bitDepth >= 10 {
            parts.append("\(bitDepth)bit")
        }
        if !audioCodec.isEmpty {
            parts.append(audioCodec)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 双引擎共用的真实动态范围分类器。
    static func classifyDynamicRange(
        transfer: String? = nil,
        primaries: String? = nil,
        colormatrix: String? = nil,
        codec: String? = nil,
        profile: String? = nil,
        hasDolbyVision: Bool = false,
        hasVividMeta: Bool = false,
        sigPeak: Double = 0,
        isHDRHint: Bool = false
    ) -> VideoDynamicRange {
        let tr = (transfer ?? "").lowercased()
        let pr = (primaries ?? "").lowercased()
        let cm = (colormatrix ?? "").lowercased()
        let vc = (codec ?? "").lowercased()
        let pf = (profile ?? "").lowercased()

        if hasDolbyVision
            || cm.contains("dolby") || cm.contains("dovi")
            || vc == "dvh1" || vc == "dvhe" || vc == "dva1" || vc == "dvav"
            || pf.contains("dolby") || pf.contains("dovi") {
            return .dolbyVision
        }
        if hasVividMeta || tr.contains("vivid") || tr.contains("cuva") || pf.contains("vivid") {
            return .hdrVivid
        }
        if tr.contains("pq") || tr.contains("2084") {
            return .hdr10
        }
        if tr.contains("hlg") || tr.contains("b67") || tr.contains("2100_hlg") {
            return .hlg
        }
        if sigPeak > 1.2 || isHDRHint {
            return .hdr10
        }
        if pr.contains("2020") || pr.contains("p3") || cm.contains("2020") {
            return .wideColor
        }
        return .sdr
    }

    static func normalizeVideoCodec(_ raw: String?) -> String {
        let lower = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return "" }
        if lower.contains("hevc") || lower.contains("h265") || lower.contains("h.265")
            || lower == "hvc1" || lower == "hev1" || lower == "dvh1" || lower == "dvhe" {
            return "HEVC"
        }
        if lower.contains("h264") || lower.contains("h.264") || lower.contains("avc")
            || lower == "dva1" || lower == "dvav" {
            return "H.264"
        }
        if lower.contains("av1") || lower == "av01" { return "AV1" }
        if lower.contains("vp9") || lower == "vp09" { return "VP9" }
        if lower.contains("mpeg4") || lower == "mp4v" { return "MPEG4" }
        return lower.uppercased()
    }

    static func normalizeAudioCodec(_ raw: String?) -> String {
        let lower = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return "" }
        if lower == "mp4a" || lower.contains("aac") { return "AAC" }
        if lower == "ec-3" || lower.contains("eac3") || lower.contains("e-ac-3") { return "EAC3" }
        if lower == "ac-3" || lower.contains("ac3") { return "AC3" }
        if lower.contains("opus") { return "Opus" }
        if lower.contains("flac") { return "FLAC" }
        if lower.contains("dts") { return "DTS" }
        if lower.contains("mp3") { return "MP3" }
        return lower.uppercased()
    }

    static func inferBitDepth(pixelFormat: String?, profile: String? = nil, bitsPerComponent: Int = 0) -> Int {
        if bitsPerComponent >= 10 { return bitsPerComponent }
        let pix = (pixelFormat ?? "").lowercased()
        let prof = (profile ?? "").lowercased()
        if pix.contains("p012") || pix.contains("12le") || pix.contains("12be") || prof.contains("12") {
            return 12
        }
        if pix.contains("p010") || pix.contains("10le") || pix.contains("10be") || pix.contains("p10")
            || pix.contains("x420") || pix.contains("xf20") || pix.contains("420v10")
            || prof.contains("main 10") || prof.contains("main10") || prof.contains("high 10") || prof.contains("10bit") {
            return 10
        }
        if bitsPerComponent > 0 { return bitsPerComponent }
        return 0
    }
}
