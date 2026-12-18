import Combine
import Foundation

/// mpv 播放引擎（占位）。
///
/// 背景：安卓版双播放器为 ExoPlayer + mpv；iOS 版 AVPlayer 覆盖
/// HLS/MP4 直链，mpv 负责 AVPlayer 不支持的格式与编码（如部分
/// MKV/HEVC 封装、特殊音频轨）、外挂字幕与弹幕合成。
///
/// 集成路径：
/// 1. 引入 mpvkit / FFmpeg XCFramework（mpv + FFmpeg 预编译包，
///    arm64 真机 + 模拟器；以 vendored XCFramework 形式入仓，
///    保持零第三方依赖的源码层约定）。
/// 2. 渲染：mpv 以 OpenGL/Metal render API 输出到 `CAMetalLayer`/`CAEAGLLayer`
///    承载的 UIView，SwiftUI 侧用 UIViewRepresentable 包装；
///    硬解走 VideoToolbox（mpv `--hwdec=videotoolbox`），软解兜底。
/// 3. 字幕/弹幕：mpv 原生字幕轨 + ASS 渲染；弹幕转 ASS 或以 overlay
///    方式合成，与安卓版弹幕逻辑对齐。
/// 4. 带请求头的直链与本地文件代理：mpv 直接支持 http header 选项；
///    需要改写/解密的流经本地代理 `127.0.0.1:9978`（与安卓版同端口约定）
///    转发，代理在 App 内以轻量 HTTP server 实现。
/// 5. 状态同步：mpv property observe（`pause`、`time-pos`、`duration`、
///    `paused-for-cache`）映射到本类的 `@Published` 状态与 `PlayerState`。
///
/// 当前占位行为：`load` 记日志并置错误状态（`state = .failed`），
/// 不崩溃；UI 应据此提示并可回退到 `AVPlayerEngine`。
final class MPVPlayerEngine: ObservableObject, PlayerEngine {
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isBuffering = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var state: PlayerState = .idle

    func load(result: PlayResult) {
        let message = "mpv 播放器尚未集成（集成路径：mpvkit/FFmpeg XCFramework + VideoToolbox 硬解）"
        AppLogger.shared.log("PLAYER", "MPVPlayerEngine 占位 load 被调用 host=\(URL(string: result.url)?.host ?? "-")，置错误状态")
        isPlaying = false
        isBuffering = false
        errorMessage = message
        state = .failed(message)
    }

    func play() {
        AppLogger.shared.log("PLAYER", "MPVPlayerEngine 占位 play（无操作）")
    }

    func pause() {
        isPlaying = false
        AppLogger.shared.log("PLAYER", "MPVPlayerEngine 占位 pause（无操作）")
    }

    func seek(to seconds: Double) {
        AppLogger.shared.log("PLAYER", "MPVPlayerEngine 占位 seek to=\(seconds)（无操作）")
    }
}
