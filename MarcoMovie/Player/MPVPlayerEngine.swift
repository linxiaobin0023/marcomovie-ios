import Combine
import Foundation

#if MM_MPV_ENGINE
import AVFoundation
import Libmpv
import QuartzCore
import UIKit

/// mpv 播放引擎（真实现，MPVKit 1.1.0 LGPL：mpv v0.42.0 + FFmpeg n9.1）。
///
/// 渲染：MPVKit 的 Metal 路径是补丁版 MoltenVK 上下文——
/// `vo=gpu-next` + `gpu-api=vulkan` + `gpu-context=moltenvk`，
/// `wid` 传 `CAMetalLayer` 指针（非上游 mpv 契约，MPVKit Demo 同款）。
/// 硬解 `hwdec=videotoolbox`，失败自动软解兜底（mpv 默认行为）。
/// OpenGL render API 在此构建未编入（上游另有 opengl tag），不用。
///
/// 线程约定：公开方法主线程调用；所有 libmpv 调用串行化到 `mpvQueue`，
/// 事件经 wakeup 回调在该队列排空，`@Published` 回主线程更新。
/// `metalView` 由引擎终身持有（layer 指针在 mpv_initialize 时绑定，
/// SwiftUI 重建 representable 时复用同一 view，避免 wid 失效）。
final class MPVPlayerEngine: ObservableObject, PlayerEngine {
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isBuffering = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var state: PlayerState = .idle
    /// 倍速（0.5~2.0，与 AVPlayerEngine 对齐）。
    @Published private(set) var rate: Float = 1.0
    @Published private(set) var bufferedTime: Double = 0
    @Published private(set) var tracks: [PlayerTrack] = []
    /// 影片分辨率（dwidth/dheight）；未知为 .zero。全屏方向按宽高比决定。
    @Published private(set) var videoSize: CGSize = .zero
    /// 首帧是否已真正出画：本代 load 已收到 PLAYBACK_RESTART
    /// 且渲染表面已挂载到窗口。引擎 isPlaying 只是状态、不能冒充
    /// 出画——表面被移交/未挂载时画面是黑的，此值必须为 false。
    @Published private(set) var hasFirstFrame = false
    /// 本代 load 已收到 PLAYBACK_RESTART（首帧已送往表面）。
    /// 与 hasFirstFrame 分开发布：表面挂载信号漏发时 UI 仍能凭它
    /// 判定已出画、启用全屏钮，不被单一信号卡死。
    @Published private(set) var hasPlaybackRestarted = false
    /// 渲染表面（metalView）是否已挂在窗口上且尺寸有效。
    @Published private(set) var isSurfaceReady = false
    /// 当前已加载直链（用于同集复用校验，stop 后清空）。
    private(set) var loadedURL: String?
    /// 当前文件是否已触发 FILE_LOADED（供首帧看门狗判断加载进展）。
    var hasFileLoaded: Bool { fileLoaded }

    /// 渲染视图（CAMetalLayer 承载），供 MPVRenderView 挂载。
    let metalView = MPVMetalView()

    private let mpvQueue = DispatchQueue(label: "app.marcomovie.mpv", qos: .userInitiated)
    private var mpv: OpaquePointer?
    private var wakeupBox: MPVWakeupBox?
    private(set) var wantsToPlay = false
    private var isPaused = true
    /// load 代次（主线程自增）：旧文件事件排队到主线程时靠它识别
    /// 并丢弃，防止切集后旧集的 time-pos/duration/pause 覆盖新集。
    /// `eventGeneration` 只在 mpvQueue 访问，在 loadfile 前置为本代，
    /// 此前排空的事件仍属旧代、回主线程校验时被丢弃。
    private var loadGeneration = 0
    private var eventGeneration = 0
    /// 本代 load 是否已收到 PLAYBACK_RESTART（首帧已送往表面）。
    private var playbackRestarted = false
    /// loaded 前 seek 的待落点（FILE_LOADED 后统一 seek）；load 起播点走 mpv start 属性。
    private var pendingStartAt: Double = 0
    private var pausedForCache = false
    private var fileLoaded = false
    private var lastPublishedTime: Double = -1
    private var lastDispatchedTime: Double = -1
    private var lastDispatchedCache: Double = -1
    private var loadStartedAt: Date?
    private var firstFrameLogged = false
    /// 本次 load 已耗时（秒），供上层首帧看门狗缩短等待。
    var secondsSinceLoad: TimeInterval {
        loadStartedAt.map { Date().timeIntervalSince($0) } ?? 0
    }
    /// seek 目标保持：seek 后 time-pos 仍会先报旧位置，直接发布会让
    /// 进度条回退；保持目标显示，直到实际位置进入目标 ±1s（或超时）。
    private var seekHoldTarget: Double?
    private var seekHoldDeadline: Date?
    /// dwidth/dheight 分别到达，凑齐才发布 videoSize（主线程访问）。
    private var pendingVideoWidth: Int64 = 0
    private var pendingVideoHeight: Int64 = 0

    init() {
        // 表面挂载/尺寸变化（小窗↔全屏移交、让层、返回重挂）驱动
        // isSurfaceReady，hasFirstFrame 随之双向重置，不假报出画。
        metalView.onSurfaceReadyChange = { [weak self] ready in
            guard let self else { return }
            if ready, self.metalView.voSurfaceSize.width <= 1,
               self.metalView.bounds.width > 1 {
                // 离屏预缓冲期间 PLAYBACK_RESTART 可能先于挂载到达，
                // 表面首次有效挂载时补记 voSurfaceSize 保证清晰渲染。
                self.metalView.voSurfaceSize = self.metalView.bounds.size
                self.metalView.setNeedsLayout()
            }
            let frame = ready && self.playbackRestarted
            guard self.isSurfaceReady != ready || self.hasFirstFrame != frame
            else { return }
            self.isSurfaceReady = ready
            self.hasFirstFrame = frame
        }
    }

    deinit {
        // 立刻断开弱引用盒子防止回调访问已释放 self，再在后台队列异步销毁 mpv，
        // 绝不在主线程 mpvQueue.sync 阻塞 UI 200~800ms。
        wakeupBox?.detach()
        let handle = mpv
        let box = wakeupBox
        mpv = nil
        wakeupBox = nil
        guard let handle else { return }
        mpvQueue.async {
            mpv_set_wakeup_callback(handle, nil, nil)
            mpv_terminate_destroy(handle)
            _ = box // 延后释放直到 mpv 彻底终止
        }
    }

    // MARK: - PlayerEngine

    func load(result: PlayResult) {
        load(result: result, startAt: 0)
    }

    /// 加载并从续播点开始（startAt<=0 等同普通 load）。
    /// 直接通过 mpv `start` 属性定位起播，消除「先缓冲 t=0 再 seek 丢弃」的双倍缓冲。
    func load(result: PlayResult, startAt: Double) {
        PlayerAudioSession.activateIfNeeded()
        loadGeneration += 1
        let generation = loadGeneration
        errorMessage = nil
        isPlaying = false
        // 播放意图以 wantsToPlay 为准显式落到 mpv pause 属性（见下
        // loadfile 前设置）：此前 pause 跨文件残留，上一集在播时
        // 加载本应暂停的新集会擅自起播，反之亦然。
        isPaused = !wantsToPlay
        playbackRestarted = false
        hasPlaybackRestarted = false
        bufferedTime = 0
        tracks = []
        let clampedStart = max(startAt, 0)
        currentTime = clampedStart
        duration = 0
        // 本地重置（切集防旧分辨率/首帧状态残留驱动旋转与浮层）
        // 与 Gemini 重置（缓冲清零、进度锚定起播点）取并集。
        videoSize = .zero
        metalView.videoSize = .zero
        hasFirstFrame = false
        pendingVideoWidth = 0
        pendingVideoHeight = 0
        bufferedTime = 0
        lastPublishedTime = clampedStart
        fileLoaded = false
        pendingStartAt = 0
        loadStartedAt = Date()
        firstFrameLogged = false
        seekHoldTarget = clampedStart > 0 ? clampedStart : nil
        seekHoldDeadline = clampedStart > 0 ? Date().addingTimeInterval(4) : nil
        guard let url = URL(string: result.url),
              ["http", "https", "file"].contains(url.scheme ?? "") else {
            let message = "播放地址不合法：\(result.url)"
            loadedURL = nil
            errorMessage = message
            isBuffering = false
            isPlaying = false
            wantsToPlay = false
            isPaused = true
            state = .failed(message)
            AppLogger.shared.log("PLAYER", message)
            // 停旧集：此前非法地址只报错，mpv 里旧文件继续出声，
            // 标题已是新集、声音还是旧集。stop 后旧集彻底卸载。
            let generation = loadGeneration
            mpvQueue.async { [weak self] in
                guard let self else { return }
                self.eventGeneration = generation
                _ = self.command(["stop"])
            }
            return
        }
        loadedURL = result.url
        isBuffering = true
        state = .loading
        AppLogger.shared.log("PLAYER", "mpv load host=\(url.host ?? "local") format=\(result.format ?? "未知") headers=\(result.headers.count)个 startAt=\(Int(clampedStart))s")
        let layerPointer = Int64(Int(bitPattern: Unmanaged.passUnretained(metalView.metalLayer).toOpaque()))
        // 捕获 load 时刻的播放意图：调用方随后 play()/pause() 的
        // setPaused 在同一串行队列排在本块之后，最终状态以其为准。
        let pauseOnLoad = !wantsToPlay
        mpvQueue.async { [weak self] in
            guard let self else { return }
            guard self.ensureInitialized(layerPointer: layerPointer) else { return }
            self.lastDispatchedTime = -1
            self.lastDispatchedCache = -1
            self.applyHeaders(result.headers)
            if let mpv = self.mpv {
                mpv_set_property_string(mpv, "demuxer-readahead-secs", "5")
                let startSpec = clampedStart > 0 ? String(format: "+%.2f", clampedStart) : "none"
                mpv_set_property_string(mpv, "start", startSpec)
                // 显式 pause=!wantsToPlay，不继承上一文件的 pause 残留。
                var flag: Int32 = pauseOnLoad ? 1 : 0
                mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &flag)
            }
            // 此后排空的事件属本代；此前旧代事件回主线程时被代次校验丢弃。
            self.eventGeneration = generation
            let rc = self.command(["loadfile", result.url, "replace"])
            if rc < 0 {
                self.failOnMain("mpv 加载失败：\(Self.errorString(rc))",
                                generation: generation)
            }
        }
    }

    func play() {
        wantsToPlay = true
        setPaused(false)
    }

    func pause() {
        wantsToPlay = false
        setPaused(true)
    }

    /// 彻底停止 mpv 当前文件拉流并断开底层 HTTP 连接，防止切引擎/离页/超时后僵尸流继续抢占带宽或死循环重连。
    func stop() {
        loadGeneration += 1
        let generation = loadGeneration
        wantsToPlay = false
        isPaused = true
        isPlaying = false
        isBuffering = false
        hasFirstFrame = false
        hasPlaybackRestarted = false
        playbackRestarted = false
        fileLoaded = false
        pausedForCache = false
        loadedURL = nil
        loadStartedAt = nil
        firstFrameLogged = false
        pendingStartAt = 0
        currentTime = 0
        duration = 0
        bufferedTime = 0
        videoSize = .zero
        metalView.videoSize = .zero
        pendingVideoWidth = 0
        pendingVideoHeight = 0
        tracks = []
        errorMessage = nil
        seekHoldTarget = nil
        seekHoldDeadline = nil
        state = .idle
        mpvQueue.async { [weak self] in
            guard let self else { return }
            self.eventGeneration = generation
            guard self.mpv != nil else { return }
            _ = self.command(["stop"])
        }
    }

    func seek(to seconds: Double) {
        let target = max(seconds, 0)
        if !fileLoaded {
            // 文件未 loaded 时 seek 会被 mpv 丢弃/作用于旧文件，
            // 存为待续播点，FILE_LOADED 后统一落点。
            pendingStartAt = target
            currentTime = target
            return
        }
        // 乐观置位 + 保持目标：抑制 time-pos 旧值覆盖（进度回退根源）。
        // 默认用关键帧 seek（absolute+keyframes），拖动响应快 5~10 倍。
        currentTime = target
        lastPublishedTime = target
        seekHoldTarget = target
        seekHoldDeadline = Date().addingTimeInterval(3)
        mpvQueue.async { [weak self] in
            _ = self?.command(["seek", String(target), "absolute+keyframes"])
        }
    }

    /// 设置倍速并立即生效。
    func setRate(_ newRate: Float) {
        rate = min(max(newRate, 0.25), 3.0)
        let value = Double(rate)
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            var speed = value
            mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &speed)
        }
    }

    /// 销毁 mpv handle，下次 load 按当前表面尺寸重建。
    /// 小窗↔全屏移交后 vo 窗口/swapchain 尺寸停留在旧表面
    /// （画面只占左上、宽度精确等于小窗 drawable 宽，复验收
    /// 实测；drawableSize/window-scale/geometry/video-reload
    /// 均不触发 resize），只能重建 handle 让 vo 按新尺寸初始化。
    /// 销毁排在 mpvQueue 上，后续 load 的 ensureInitialized
    /// 在同一串行队列其后执行，时序安全。
    /// 画面比例（安卓：原始/铺满/拉伸/16:9/4:3）。
    func setAspect(_ mode: PlayerAspectMode) {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            switch mode {
            case .fit:
                mpv_set_property_string(mpv, "panscan", "0")
                mpv_set_property_string(mpv, "video-aspect-override", "-1")
            case .fill:
                mpv_set_property_string(mpv, "panscan", "1")
                mpv_set_property_string(mpv, "video-aspect-override", "-1")
            case .stretch:
                mpv_set_property_string(mpv, "panscan", "0")
                _ = self.command(["set", "video-aspect-override", "16:9"])
            case .ratio16x9:
                mpv_set_property_string(mpv, "panscan", "0")
                mpv_set_property_string(mpv, "video-aspect-override", "16:9")
            case .ratio4x3:
                mpv_set_property_string(mpv, "panscan", "0")
                mpv_set_property_string(mpv, "video-aspect-override", "4:3")
            }
        }
    }

    func refreshTracks() {
        let generation = loadGeneration
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv,
                  let cstr = mpv_get_property_string(mpv, "track-list") else { return }
            let json = String(cString: cstr)
            mpv_free(cstr)
            var result: [PlayerTrack] = []
            if let data = json.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for row in arr {
                    guard let type = row["type"] as? String, type == "audio" || type == "sub",
                          let id = row["id"] as? Int else { continue }
                    let title = (row["title"] as? String) ?? (row["lang"] as? String) ?? "轨道 \(id)"
                    result.append(PlayerTrack(id: "\(type)-\(id)",
                                              kind: type == "audio" ? .audio : .subtitle,
                                              title: title,
                                              selected: (row["selected"] as? Bool) ?? false))
                }
            }
            DispatchQueue.main.async {
                guard self.loadGeneration == generation else { return }
                self.tracks = result
            }
        }
    }

    func selectTrack(_ track: PlayerTrack) {
        let id = track.id.split(separator: "-").last.map(String.init) ?? "no"
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            mpv_set_property_string(mpv, track.kind == .audio ? "aid" : "sid", id)
            self.refreshTracks()
        }
    }

    /// 截图到文件（mpv screenshot-to-file），返回路径。
    func captureFrame(completion: @escaping (Data?) -> Void) {
        let path = NSTemporaryDirectory() + "mm-shot-\(Int(Date().timeIntervalSince1970)).jpg"
        mpvQueue.async { [weak self] in
            let rc = self?.command(["screenshot-to-file", path, "video"]) ?? -1
            let data = rc >= 0 ? try? Data(contentsOf: URL(fileURLWithPath: path)) : nil
            DispatchQueue.main.async { completion(data) }
        }
    }

    // MARK: - libmpv 初始化（mpvQueue）

    private func ensureInitialized(layerPointer: Int64) -> Bool {
        if mpv != nil { return true }
        guard let handle = mpv_create() else {
            failOnMain("mpv_create 失败")
            return false
        }
        var wid = layerPointer
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)
        let shaderCacheDir: String = {
            let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
                .appendingPathComponent("BingTVMPVShaders", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.path
        }()
        #if targetEnvironment(simulator)
        let hwdecValue = "no"
        #else
        let hwdecValue = "videotoolbox"
        #endif
        let options: [(String, String)] = [
            ("config", "no"),
            ("vo", "gpu-next"),
            ("gpu-api", "vulkan"),
            ("gpu-context", "moltenvk"),
            ("gpu-shader-cache-dir", shaderCacheDir),
            ("hwdec", hwdecValue),
            ("keep-open", "yes"),
            ("idle", "yes"),
            ("input-default-bindings", "no"),
            ("input-vo-keyboard", "no"),
            ("cache", "yes"),
            ("cache-pause-initial", "no"),
            ("cache-pause-wait", "0"),
            ("demuxer-max-bytes", "64MiB"),
            ("demuxer-max-back-bytes", "16MiB"),
            // 首帧前先控制预读为 5s，首帧出画后再升至 20s，减少起播阶段带宽竞争。
            ("demuxer-readahead-secs", "5"),
            // 4K HLS 实测 64KB/0.3s 偶发 AAC 采样率探不出，保持 128KB/0.5s 兼顾首帧与稳健性。
            ("demuxer-lavf-probesize", "131072"),
            ("demuxer-lavf-analyzeduration", "0.5"),
            // 去掉 reconnect_streamed=1 避免分片 EOF 触发 0s 无限重连死循环（实测刷屏 60s+）；
            // 增加 reconnect_on_network_error=1 抵御单次 CDN TLS 断连，同时关闭 http_persistent 避免尾部 moov 大跨度 seek 复用半关连接报 TLS EOF。
            ("stream-lavf-o", "reconnect=1,reconnect_on_network_error=1,reconnect_delay_max=1,reconnect_max_retries=2,http_persistent=0"),
            ("network-timeout", "8"),
            // 源站分片常挂自签/过期/域名不符证书（真机 m3u8 全灭
            // tls Peer certificate failed）；TVBox 源不可信模型下
            // 与安卓 mpv/Exo 一致不校验证书，否则整类线路不可播。
            ("tls-verify", "no"),
            ("tls-ca-file", ""),
            ("prefetch-playlist", "yes"),
            // 续播 start 精确 seek 要从关键帧逐帧解码到落点，4K 明显
            // 拖首帧；关 hr-seek 落邻近关键帧即播（与 seek 命令一致）。
            ("hr-seek", "no"),
            ("sub-auto", "no"),
        ]
        for (name, value) in options {
            let rc = mpv_set_option_string(handle, name, value)
            if rc < 0 {
                AppLogger.shared.log("PLAYER", "mpv 选项 \(name)=\(value) 被拒：\(Self.errorString(rc))")
            }
        }
        let rc = mpv_initialize(handle)
        guard rc >= 0 else {
            mpv_terminate_destroy(handle)
            failOnMain("mpv_initialize 失败：\(Self.errorString(rc))")
            return false
        }
        mpv = handle
        mpv_request_log_messages(handle, "warn")
        let box = MPVWakeupBox(engine: self, queue: mpvQueue)
        wakeupBox = box
        // 显式 @convention(c) 函数指针，经安全盒子转发，允许 deinit 异步销毁而不悬垂。
        mpv_set_wakeup_callback(handle, mpvWakeupCallback,
                                Unmanaged.passUnretained(box).toOpaque())
        mpv_observe_property(handle, 1, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 2, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 3, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 4, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 5, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 6, "demuxer-cache-time", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 7, "dwidth", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 8, "dheight", MPV_FORMAT_INT64)
        var speed = Double(rate)
        mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &speed)
        AppLogger.shared.log("PLAYER", "mpv 已初始化（gpu-next/moltenvk + videotoolbox + 低探针/Shader缓存）")
        return true
    }

    /// http headers 透传：每次换源先清空上一集的 user-agent/referrer，避免跨集泄漏；
    /// 其余经 change-list 逐条 append（避开逗号分隔对 Cookie 的破坏）。
    private func applyHeaders(_ headers: [String: String]) {
        guard let mpv else { return }
        _ = command(["change-list", "http-header-fields", "clr", ""])
        mpv_set_property_string(mpv, "user-agent", HTTPClient.browserUserAgent)
        mpv_set_property_string(mpv, "referrer", "")
        for (key, value) in headers {
            switch key.lowercased() {
            case "user-agent":
                mpv_set_property_string(mpv, "user-agent", value)
            case "referer", "referrer":
                mpv_set_property_string(mpv, "referrer", value)
            default:
                _ = command(["change-list", "http-header-fields", "append", "\(key): \(value)"])
            }
        }
    }

    private func setPaused(_ paused: Bool) {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            var flag: Int32 = paused ? 1 : 0
            mpv_set_property(mpv, "pause", MPV_FORMAT_FLAG, &flag)
        }
    }

    @discardableResult
    private func command(_ args: [String]) -> Int32 {
        guard let mpv else { return -1 }
        var cArgs: [UnsafePointer<CChar>?] = args.map { strdup($0).map { UnsafePointer($0) } }
        cArgs.append(nil)
        defer { cArgs.forEach { if let p = $0 { free(UnsafeMutablePointer(mutating: p)) } } }
        return mpv_command(mpv, &cArgs)
    }

    private static func errorString(_ code: Int32) -> String {
        guard let cString = mpv_error_string(code) else { return "错误码 \(code)" }
        return String(cString: cString)
    }

    // MARK: - 事件排空（mpvQueue）

    fileprivate func drainEvents() {
        guard let mpv else { return }
        while let event = mpv_wait_event(mpv, 0), event.pointee.event_id != MPV_EVENT_NONE {
            handle(event: event.pointee)
        }
    }

    private func handle(event: mpv_event) {
        // 本事件所属 load 代次（mpvQueue 侧 eventGeneration）；
        // 回主线程更新 @Published 前与 loadGeneration 校验，
        // 旧集事件一律丢弃，不污染新集状态。
        let generation = eventGeneration
        switch event.event_id {
        case MPV_EVENT_PROPERTY_CHANGE:
            guard let data = event.data else { return }
            let property = data.assumingMemoryBound(to: mpv_event_property.self).pointee
            guard property.format != MPV_FORMAT_NONE, let value = property.data else { return }
            switch event.reply_userdata {
            case 1: // pause
                let paused = value.assumingMemoryBound(to: Int32.self).pointee != 0
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.isPaused = paused
                    self.refreshState()
                }
            case 2: // time-pos（在 mpvQueue 侧先行节流，避免 60Hz 刷爆主线程）
                let time = value.assumingMemoryBound(to: Double.self).pointee
                guard time.isFinite else { return }
                if lastDispatchedTime >= 0 && abs(time - lastDispatchedTime) < 0.25 { return }
                lastDispatchedTime = time
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    if let hold = self.seekHoldTarget {
                        let landed = abs(time - hold) <= 1.5
                        let expired = self.wantsToPlay
                            && (self.seekHoldDeadline.map { Date() >= $0 } ?? true)
                        if landed || expired {
                            self.seekHoldTarget = nil
                            self.seekHoldDeadline = nil
                        } else {
                            if !self.wantsToPlay {
                                // 暂停中不计时，恢复播放后再给落点窗口。
                                self.seekHoldDeadline = Date().addingTimeInterval(3)
                            }
                            return
                        }
                    }
                    self.lastPublishedTime = time
                    self.currentTime = max(time, 0)
                }
            case 3: // duration
                let value = value.assumingMemoryBound(to: Double.self).pointee
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    if value.isFinite, value > 0 { self.duration = value }
                }
            case 4: // paused-for-cache
                let buffering = value.assumingMemoryBound(to: Int32.self).pointee != 0
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.pausedForCache = buffering
                    self.refreshState()
                }
            case 5: // eof-reached（keep-open 下 END_FILE 不触发，靠它报 ended）
                if value.assumingMemoryBound(to: Int32.self).pointee != 0 {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.loadGeneration == generation else { return }
                        self.isPlaying = false
                        self.isBuffering = false
                        self.state = .ended
                    }
                }
            case 6: // demuxer-cache-time（mpvQueue 侧节流，>=0.5s 才推主线程）
                let value = value.assumingMemoryBound(to: Double.self).pointee
                guard value.isFinite else { return }
                if lastDispatchedCache >= 0 && abs(value - lastDispatchedCache) < 0.5 { return }
                lastDispatchedCache = value
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.bufferedTime = max(value, 0)
                }
            case 7, 8: // dwidth / dheight
                let dimension = value.assumingMemoryBound(to: Int64.self).pointee
                let isWidth = event.reply_userdata == 7
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    if isWidth { self.pendingVideoWidth = dimension }
                    else { self.pendingVideoHeight = dimension }
                    guard self.pendingVideoWidth > 0,
                          self.pendingVideoHeight > 0 else { return }
                    let size = CGSize(width: CGFloat(self.pendingVideoWidth),
                                      height: CGFloat(self.pendingVideoHeight))
                    if self.videoSize != size {
                        self.videoSize = size
                        self.metalView.videoSize = size
                        self.metalView.setNeedsLayout()
                        AppLogger.shared.log(
                            "PLAYER",
                            "mpv 分辨率 \(Int(size.width))x\(Int(size.height)) "
                                + (size.width > size.height ? "横版→横屏" : "竖版→竖屏"))
                    }
                }
            default:
                break
            }
        case MPV_EVENT_FILE_LOADED:
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.fileLoaded = true
                self.errorMessage = nil
                self.refreshVideoSize(generation: generation)
                if self.state == .loading { self.state = .ready }
                self.refreshState()
                self.refreshTracks()
                if self.pendingStartAt > 0 {
                    let target = self.pendingStartAt
                    self.pendingStartAt = 0
                    self.seek(to: target)
                }
                if let start = self.loadStartedAt {
                    let ms = Int(Date().timeIntervalSince(start) * 1000)
                    AppLogger.shared.log("PLAYER", "mpv file-loaded 耗时=\(ms)ms")
                }
            }
        case MPV_EVENT_PLAYBACK_RESTART:
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                // 首帧以 PLAYBACK_RESTART + 表面已挂载为准，
                // 不再由 isPlaying 状态冒充出画。
                self.playbackRestarted = true
                self.hasPlaybackRestarted = true
                if self.metalView.voSurfaceSize.width <= 1,
                   self.metalView.bounds.width > 1 {
                    // vo 定型尺寸只在首帧记录一次（swapchain 不随
                    // 表面 resize）；竖版全屏靠 layout 按影片显示
                    // 矩形重算缩放，见 MPVMetalView.layoutSubviews。
                    self.metalView.voSurfaceSize = self.metalView.bounds.size
                    self.metalView.setNeedsLayout()
                }
                self.hasFirstFrame = self.isSurfaceReady
                self.refreshVideoSize(generation: generation)
                if !self.firstFrameLogged, let start = self.loadStartedAt {
                    self.firstFrameLogged = true
                    let ms = Int(Date().timeIntervalSince(start) * 1000)
                    AppLogger.shared.log("PLAYER", "mpv 首帧(playback-restart) load→首帧=\(ms)ms")
                    // 首帧已出，把预读缓冲从 5s 恢复到 20s 增强抗抖动。
                    self.mpvQueue.async { [weak self] in
                        guard let self, let mpv = self.mpv else { return }
                        mpv_set_property_string(mpv, "demuxer-readahead-secs", "20")
                    }
                }
                self.refreshState()
            }
        case MPV_EVENT_END_FILE:
            guard let data = event.data else { return }
            let endFile = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
            switch endFile.reason {
            case MPV_END_FILE_REASON_EOF:
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.isPlaying = false
                    self.isBuffering = false
                    self.state = .ended
                }
            case MPV_END_FILE_REASON_ERROR:
                failOnMain("mpv 播放失败：\(Self.errorString(endFile.error))",
                           generation: generation)
            default:
                break // STOP/REDIRECT：换文件或手动停止，不报状态
            }
        case MPV_EVENT_LOG_MESSAGE:
            guard let data = event.data else { return }
            let log = data.assumingMemoryBound(to: mpv_event_log_message.self).pointee
            if let text = log.text {
                let message = String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
                if !message.isEmpty {
                    AppLogger.shared.log("MPV", message)
                }
            }
        default:
            break
        }
    }

    /// 主动拉取 dwidth/dheight：observe 只在值变化时通知，切集后
    /// 分辨率与上一集相同（如同为 3840x2160）时不会再通知，而 load
    /// 已把 videoSize 清零——不主动拉取就恒为 zero，全屏方向/按钮
    /// 被卡死。FILE_LOADED 与 PLAYBACK_RESTART 时各拉一次。
    private func refreshVideoSize(generation: Int) {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            var width: Int64 = 0
            var height: Int64 = 0
            _ = mpv_get_property(mpv, "dwidth", MPV_FORMAT_INT64, &width)
            _ = mpv_get_property(mpv, "dheight", MPV_FORMAT_INT64, &height)
            guard width > 0, height > 0 else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.pendingVideoWidth = width
                self.pendingVideoHeight = height
                let size = CGSize(width: CGFloat(width), height: CGFloat(height))
                if self.videoSize != size {
                    self.videoSize = size
                    self.metalView.videoSize = size
                    self.metalView.setNeedsLayout()
                }
            }
        }
    }

    /// 主线程：由 isPaused/pausedForCache/fileLoaded 派生展示状态。
    private func refreshState() {
        isBuffering = fileLoaded ? pausedForCache : (state == .loading)
        isPlaying = fileLoaded && !isPaused && !pausedForCache
        // hasFirstFrame 只由 PLAYBACK_RESTART + 表面 ready 决定（见上），
        // isPlaying 为真但表面未挂载时画面仍是黑的，不能假报出画。
        guard fileLoaded, errorMessage == nil else { return }
        if pausedForCache && wantsToPlay {
            state = .buffering
        } else if isPaused {
            state = .paused
        } else {
            state = .playing
        }
    }

    private func failOnMain(_ message: String, generation: Int? = nil) {
        AppLogger.shared.log("PLAYER", message)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let generation, generation != self.loadGeneration { return }
            self.errorMessage = message
            self.isPlaying = false
            self.isBuffering = false
            self.state = .failed(message)
        }
    }
}

/// 线程安全唤醒盒：允许 MPVPlayerEngine.deinit 异步销毁 libmpv 句柄而无悬垂指针。
private final class MPVWakeupBox {
    private let lock = NSLock()
    private weak var engine: MPVPlayerEngine?
    private let queue: DispatchQueue

    init(engine: MPVPlayerEngine, queue: DispatchQueue) {
        self.engine = engine
        self.queue = queue
    }

    func detach() {
        lock.withLock { engine = nil }
    }

    func scheduleDrain() {
        let target: MPVPlayerEngine? = lock.withLock { engine }
        guard let target else { return }
        queue.async { [weak target] in
            target?.drainEvents()
        }
    }
}

/// wakeup 回调（mpv 内部线程）：经安全盒子转发到 mpvQueue 排空事件。
private let mpvWakeupCallback: @convention(c) (UnsafeMutableRawPointer?) -> Void = { context in
    guard let context else { return }
    let box = Unmanaged<MPVWakeupBox>.fromOpaque(context).takeUnretainedValue()
    box.scheduleDrain()
}

/// CAMetalLayer 承载视图。MoltenVK 会把 drawableSize 设为 1x1 强制
/// 呈现一帧（mpv#13651），MPVKit Demo 同款防护：忽略 <=1 的尺寸。
final class MPVMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if newValue.width > 1 && newValue.height > 1 {
                super.drawableSize = newValue
            }
        }
    }
}

final class MPVMetalView: UIView {
    /// metalLayer 作子层而非 backing layer：表面尺寸与 vo 定型
    /// 尺寸不一致时只变换子层，不扰动 SwiftUI 对本视图的布局
    /// （backing layer transform 会反噬 bounds/frame）。
    let metalLayer = MPVMetalLayer()
    /// 表面是否真正可出画（已挂窗口且尺寸有效），主线程回调。
    /// 小窗↔全屏移交时同一 view 先摘后挂，此回调双向驱动
    /// 引擎 isSurfaceReady/hasFirstFrame，移交期不假报出画。
    var onSurfaceReadyChange: ((Bool) -> Void)?

    /// SwiftUI update 时主动复报表面状态，兜底挂载时序漏发。
    func refreshSurfaceReady() { reportSurfaceReady() }

    /// vo 初始化时的表面宽（pt）：mpv moltenvk 的窗口/swapchain
    /// 尺寸在 vo 初始化时定型，之后 drawableSize/bounds 变化、
    /// window-scale/geometry/表面重挂都不触发 resize，小窗→全屏
    /// 画面只占左上（宽度精确等于小窗宽，复验收实测）。表面宽
    /// 与 vo 宽不一致时用 layer transform 等比缩放画面到当前
    /// 表面宽（锚点居中，黑边对称裁切，画面不变形）。
    var voSurfaceSize: CGSize = .zero
    /// 当前影片分辨率：竖版视频在小窗 vo（16:9）里是左右黑边
    /// 的窄画面，进竖版全屏时须按影片实际显示矩形缩放，否则
    /// 只按表面宽缩放画面仍是小窗大小的一条。
    var videoSize: CGSize = .zero

    private func reportSurfaceReady() {
        onSurfaceReadyChange?(window != nil && bounds.width > 1 && bounds.height > 1)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // 挂窗口瞬间 bounds 可能尚未定型、之后又无 layout pass，
        // 表面 ready 信号会漏发（在播但 hasFirstFrame 恒 false）。
        // 强制下一轮布局并异步复报一次兜底。
        setNeedsLayout()
        reportSurfaceReady()
        DispatchQueue.main.async { [weak self] in self?.reportSurfaceReady() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(metalLayer)
        contentScaleFactor = UIScreen.main.scale
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? UIScreen.main.scale
        contentScaleFactor = scale
        metalLayer.contentsScale = scale
        // 子层始终保持 vo 定型尺寸，靠 transform 等比缩放适配
        // 当前表面；vo 尺寸未记录前子层跟随 bounds。
        let voSize = voSurfaceSize.width > 1 ? voSurfaceSize : bounds.size
        let target = CGSize(width: voSize.width * scale,
                            height: voSize.height * scale)
        if metalLayer.drawableSize != target {
            metalLayer.drawableSize = target
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.bounds = CGRect(origin: .zero, size: voSize)
        metalLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        if voSurfaceSize.width > 1, bounds.width > 1, bounds.height > 1 {
            // vo 尺寸随表面更新：竖版全屏（bounds 高>宽）时按影片
            // 在 vo 内的实际显示矩形（letterbox/pillarbox 后）算
            // fit 缩放，竖版视频撑满竖屏宽；横版表面保持既有按宽
            // 缩放（对称裁切填满）。voSurfaceSize 本身在首帧时
            // 更新为当前表面尺寸（见 PLAYBACK_RESTART）。
            let ratio: CGFloat
            if bounds.height > bounds.width,
               videoSize.width > 0, videoSize.height > 0 {
                let fit = min(voSurfaceSize.width / videoSize.width,
                              voSurfaceSize.height / videoSize.height)
                let shown = CGSize(width: videoSize.width * fit,
                                   height: videoSize.height * fit)
                ratio = min(bounds.width / shown.width,
                            bounds.height / shown.height)
            } else {
                ratio = bounds.width / voSurfaceSize.width
            }
            metalLayer.transform = abs(ratio - 1) < 0.01
                ? CATransform3DIdentity
                : CATransform3DMakeScale(ratio, ratio, 1)
        }
        CATransaction.commit()
        reportSurfaceReady()
    }
}

#else

/// mpv 播放引擎（占位，无 MM_MPV_ENGINE 时编译此分支）。
///
/// project.yml 的 MPV ENGINE 块被剥离（fetch-mpv 失败降级）时走这里：
/// `load` 记日志并置错误状态，不崩溃；UI 据此提示并可回退 AVPlayer。
/// 公开 API 与真实现完全一致，PlayerView 无需条件编译。
final class MPVPlayerEngine: ObservableObject, PlayerEngine {
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isBuffering = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var state: PlayerState = .idle
    @Published private(set) var rate: Float = 1.0
    @Published private(set) var bufferedTime: Double = 0
    @Published private(set) var tracks: [PlayerTrack] = []
    @Published private(set) var videoSize: CGSize = .zero
    @Published private(set) var hasFirstFrame = false
    @Published private(set) var hasPlaybackRestarted = false
    @Published private(set) var isSurfaceReady = false
    private(set) var loadedURL: String?
    var hasFileLoaded: Bool { false }
    private(set) var wantsToPlay = false
    private var loadGeneration = 0
    var secondsSinceLoad: TimeInterval { 0 }

    func load(result: PlayResult) {
        load(result: result, startAt: 0)
    }

    func load(result: PlayResult, startAt: Double) {
        loadGeneration += 1
        let message = "mpv 播放器未集成到本构建（MPVKit 拉取失败降级），请切换 AVPlayer"
        AppLogger.shared.log("PLAYER", "MPVPlayerEngine 占位 load host=\(URL(string: result.url)?.host ?? "-")，置错误状态")
        isPlaying = false
        isBuffering = false
        errorMessage = message
        state = .failed(message)
    }

    func play() {
        wantsToPlay = true
        AppLogger.shared.log("PLAYER", "MPVPlayerEngine 占位 play（无操作）")
    }

    func pause() {
        wantsToPlay = false
        isPlaying = false
        AppLogger.shared.log("PLAYER", "MPVPlayerEngine 占位 pause（无操作）")
    }

    func stop() {
        wantsToPlay = false
        isPlaying = false
        isBuffering = false
        hasFirstFrame = false
        hasPlaybackRestarted = false
        loadedURL = nil
        errorMessage = nil
        state = .idle
    }

    func seek(to seconds: Double) {
        currentTime = max(seconds, 0)
    }

    func setRate(_ newRate: Float) {
        rate = min(max(newRate, 0.25), 3.0)
    }

    /// 表面摘除重挂：逼 moltenvk swapchain 按当前尺寸重建。
    func reattachSurface() {
        guard let superview = metalView.superview else { return }
        let frame = superview.bounds
        metalView.removeFromSuperview()
        metalView.frame = frame
        metalView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        superview.addSubview(metalView)
        metalView.setNeedsLayout()
        metalView.layoutIfNeeded()
        AppLogger.shared.log("PLAYER", "mpv 表面重挂 frame=\(Int(frame.width))x\(Int(frame.height))")
    }

    func setAspect(_ mode: PlayerAspectMode) {}
    func refreshTracks() {}
    func selectTrack(_ track: PlayerTrack) {}
    func captureFrame(completion: @escaping (Data?) -> Void) { completion(nil) }
}

#endif
