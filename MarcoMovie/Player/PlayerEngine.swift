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

    /// 跳转到指定秒数。
    func seek(to seconds: Double)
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
