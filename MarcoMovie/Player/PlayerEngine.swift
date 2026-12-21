import AVFoundation
import Combine
import Foundation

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

    func updateDownloadSpeed(_ value: Double) {
        let clamped = value.isFinite ? max(value, 0) : 0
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

/// 跨小窗与全屏共享的播放会话容器：小窗转全屏时只重新挂载渲染层，
/// 不销毁引擎、不断流、不二次缓冲（实现 < 16ms 无缝衔接）。
final class PlayerSession: ObservableObject {
    let avEngine = AVPlayerEngine()
    let mpvEngine = MPVPlayerEngine()
    let fsEngine = FSPlayerEngine()

    /// 当前已加载的播放结果与引擎，用于小窗→全屏判断零重载接管。
    /// 会话是「当前在播什么、用什么引擎」的唯一真相：手动/自动切引擎
    /// 后 activeKind 与格式推导可以不一致，UI 读状态必须以会话为准，
    /// 格式推导只用于尚未加载的新结果选引擎。@Published 使小窗在
    /// 全屏切引擎返回后能跟随刷新，而不是停留在旧引擎的假状态上。
    @Published var activeURL: String?
    @Published var activeKind: PlayerEngineKind?

    /// 某结果当前实际在播的引擎：会话记录与该结果一致时以会话为准，
    /// 否则（尚未加载/预缓冲的是别集）才按格式推导待加载引擎。
    func kind(for result: PlayResult) -> PlayerEngineKind {
        if activeURL == result.url, let activeKind { return activeKind }
        return PlayerEngineSelection.preferredKind(for: result)
    }

    func pauseAll() {
        avEngine.pause()
        mpvEngine.pause()
        fsEngine.pause()
    }

    /// 彻底停止全部引擎拉流并清空会话记录（关闭小窗/离页/切集/超时用）。
    func stopAll() {
        avEngine.stop()
        mpvEngine.stop()
        fsEngine.stop()
        activeURL = nil
        activeKind = nil
    }

    /// 停止非活动引擎，杜绝多引擎并发抢占限速带宽。
    func stopInactive(keeping kind: PlayerEngineKind) {
        switch kind {
        case .avPlayer:
            mpvEngine.stop()
            fsEngine.stop()
        case .mpv:
            avEngine.stop()
            fsEngine.stop()
        case .fsPlayer:
            avEngine.stop()
            mpvEngine.stop()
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
