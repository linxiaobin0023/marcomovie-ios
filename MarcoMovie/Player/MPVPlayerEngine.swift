import Combine
import Foundation

#if MM_MPV_ENGINE
import AVFoundation
import Darwin
import QuartzCore
import UIKit

/// MPVRuntime.framework 动态加载器：
/// 将 ~27MB 的 MPVKit（FFmpeg + MoltenVK + shaderc + gnutls 等）移出主二进制，
/// 冷启动零映射；首次需要 mpv 播片或详情页后台预热时按需 `dlopen` 加载并常驻进程。
final class MPVRuntimeAPI {
    typealias CreateFn = @convention(c) () -> UnsafeMutableRawPointer?
    typealias InitializeFn = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    typealias TerminateDestroyFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias SetOptionInt64Fn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int64) -> Int32
    typealias SetOptionStringFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    typealias SetPropertyDoubleFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Double) -> Int32
    typealias SetPropertyFlagFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int32) -> Int32
    typealias SetPropertyStringFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    typealias GetPropertyStringFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    typealias GetPropertyInt64Fn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafeMutablePointer<Int64>?) -> Int32
    typealias FreeFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias RequestLogMessagesFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Int32
    typealias WakeupCallback = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias SetWakeupCallbackFn = @convention(c) (UnsafeMutableRawPointer?, WakeupCallback?, UnsafeMutableRawPointer?) -> Void
    typealias ObservePropertyFn = @convention(c) (UnsafeMutableRawPointer?, UInt64, UnsafePointer<CChar>?, Int32) -> Int32
    typealias CommandFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafePointer<CChar>?>?) -> Int32
    typealias ErrorStringFn = @convention(c) (Int32) -> UnsafePointer<CChar>?
    typealias PollEventFn = @convention(c) (
        UnsafeMutableRawPointer?,
        UnsafeMutablePointer<Int32>?,
        UnsafeMutablePointer<UInt64>?,
        UnsafeMutablePointer<Int32>?,
        UnsafeMutablePointer<Int32>?,
        UnsafeMutablePointer<Double>?,
        UnsafeMutablePointer<Int64>?,
        UnsafeMutablePointer<UnsafePointer<CChar>?>?
    ) -> Int32

    let create: CreateFn
    let initialize: InitializeFn
    let terminateDestroy: TerminateDestroyFn
    let setOptionInt64: SetOptionInt64Fn
    let setOptionString: SetOptionStringFn
    let setPropertyDouble: SetPropertyDoubleFn
    let setPropertyFlag: SetPropertyFlagFn
    let setPropertyString: SetPropertyStringFn
    let getPropertyString: GetPropertyStringFn
    let getPropertyInt64: GetPropertyInt64Fn
    let free: FreeFn
    let requestLogMessages: RequestLogMessagesFn
    let setWakeupCallback: SetWakeupCallbackFn
    let observeProperty: ObservePropertyFn
    let command: CommandFn
    let errorString: ErrorStringFn
    let pollEvent: PollEventFn

    private static let lock = NSLock()
    private static var cached: MPVRuntimeAPI?
    private static var lastError: String?
    private static var prewarmScheduled = false

    static var isLoaded: Bool {
        lock.withLock { cached != nil }
    }

    static var loadError: String? {
        lock.withLock { lastError }
    }

    static func prewarmAsync() {
        let shouldStart: Bool = lock.withLock {
            if cached != nil || prewarmScheduled { return false }
            prewarmScheduled = true
            return true
        }
        guard shouldStart else { return }
        DispatchQueue.global(qos: .utility).async {
            _ = load()
        }
    }

    static func load() -> MPVRuntimeAPI? {
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let start = CFAbsoluteTimeGetCurrent()
        // 优先 Bundle.main.privateFrameworksURL（兼容 LiveContainer 路径重映射），再回退 bundleURL/Frameworks 与 @rpath。
        var candidates: [String] = []
        if let fwDir = Bundle.main.privateFrameworksURL {
            candidates.append(fwDir.appendingPathComponent("MPVRuntime.framework/MPVRuntime").path)
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Frameworks/MPVRuntime.framework/MPVRuntime").path)
        candidates.append("@rpath/MPVRuntime.framework/MPVRuntime")
        var handle: UnsafeMutableRawPointer?
        var errMsg = ""
        for path in candidates {
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                handle = h
                break
            }
            if let cErr = dlerror() {
                errMsg = String(cString: cErr)
            }
        }
        guard let handle else {
            let message = "MPVRuntime.framework 加载失败：\(errMsg)"
            lock.withLock { lastError = message }
            AppLogger.shared.log("PLAYER", message)
            return nil
        }

        func sym<T>(_ name: String) -> T? {
            guard let ptr = dlsym(handle, name) else { return nil }
            return unsafeBitCast(ptr, to: T.self)
        }

        guard let create: CreateFn = sym("mm_mpv_create"),
              let initialize: InitializeFn = sym("mm_mpv_initialize"),
              let terminateDestroy: TerminateDestroyFn = sym("mm_mpv_terminate_destroy"),
              let setOptionInt64: SetOptionInt64Fn = sym("mm_mpv_set_option_int64"),
              let setOptionString: SetOptionStringFn = sym("mm_mpv_set_option_string"),
              let setPropertyDouble: SetPropertyDoubleFn = sym("mm_mpv_set_property_double"),
              let setPropertyFlag: SetPropertyFlagFn = sym("mm_mpv_set_property_flag"),
              let setPropertyString: SetPropertyStringFn = sym("mm_mpv_set_property_string"),
              let getPropertyString: GetPropertyStringFn = sym("mm_mpv_get_property_string"),
              let getPropertyInt64: GetPropertyInt64Fn = sym("mm_mpv_get_property_int64"),
              let free: FreeFn = sym("mm_mpv_free"),
              let requestLogMessages: RequestLogMessagesFn = sym("mm_mpv_request_log_messages"),
              let setWakeupCallback: SetWakeupCallbackFn = sym("mm_mpv_set_wakeup_callback"),
              let observeProperty: ObservePropertyFn = sym("mm_mpv_observe_property"),
              let command: CommandFn = sym("mm_mpv_command"),
              let errorString: ErrorStringFn = sym("mm_mpv_error_string"),
              let pollEvent: PollEventFn = sym("mm_mpv_poll_event")
        else {
            let message = "MPVRuntime.framework 符号缺失"
            lock.withLock { lastError = message }
            AppLogger.shared.log("PLAYER", message)
            return nil
        }

        let api = MPVRuntimeAPI(
            create: create,
            initialize: initialize,
            terminateDestroy: terminateDestroy,
            setOptionInt64: setOptionInt64,
            setOptionString: setOptionString,
            setPropertyDouble: setPropertyDouble,
            setPropertyFlag: setPropertyFlag,
            setPropertyString: setPropertyString,
            getPropertyString: getPropertyString,
            getPropertyInt64: getPropertyInt64,
            free: free,
            requestLogMessages: requestLogMessages,
            setWakeupCallback: setWakeupCallback,
            observeProperty: observeProperty,
            command: command,
            errorString: errorString,
            pollEvent: pollEvent
        )
        let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        AppLogger.shared.log("PLAYER", "MPVRuntime.framework 按需 dlopen 就绪 耗时=\(ms)ms")
        return lock.withLock {
            if let existing = cached { return existing }
            cached = api
            lastError = nil
            return api
        }
    }

    private init(
        create: @escaping CreateFn,
        initialize: @escaping InitializeFn,
        terminateDestroy: @escaping TerminateDestroyFn,
        setOptionInt64: @escaping SetOptionInt64Fn,
        setOptionString: @escaping SetOptionStringFn,
        setPropertyDouble: @escaping SetPropertyDoubleFn,
        setPropertyFlag: @escaping SetPropertyFlagFn,
        setPropertyString: @escaping SetPropertyStringFn,
        getPropertyString: @escaping GetPropertyStringFn,
        getPropertyInt64: @escaping GetPropertyInt64Fn,
        free: @escaping FreeFn,
        requestLogMessages: @escaping RequestLogMessagesFn,
        setWakeupCallback: @escaping SetWakeupCallbackFn,
        observeProperty: @escaping ObservePropertyFn,
        command: @escaping CommandFn,
        errorString: @escaping ErrorStringFn,
        pollEvent: @escaping PollEventFn
    ) {
        self.create = create
        self.initialize = initialize
        self.terminateDestroy = terminateDestroy
        self.setOptionInt64 = setOptionInt64
        self.setOptionString = setOptionString
        self.setPropertyDouble = setPropertyDouble
        self.setPropertyFlag = setPropertyFlag
        self.setPropertyString = setPropertyString
        self.getPropertyString = getPropertyString
        self.getPropertyInt64 = getPropertyInt64
        self.free = free
        self.requestLogMessages = requestLogMessages
        self.setWakeupCallback = setWakeupCallback
        self.observeProperty = observeProperty
        self.command = command
        self.errorString = errorString
        self.pollEvent = pollEvent
    }
}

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
    /// 高频时间轴独立发布对象（进度条/弹幕/字幕专用订阅，不触发 PlayerView 整树重绘）。
    let timeline = PlaybackTimeline()

    @Published private(set) var isPlaying = false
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
    /// 倍速（0.5~2.0，与 AVPlayerEngine 对齐）。
    @Published private(set) var rate: Float = 1.0
    private(set) var bufferedTime: Double {
        get { timeline.bufferedTime }
        set { timeline.updateBufferedTime(newValue) }
    }
    /// 下载速度（字节/秒）：网盘会话为代理上游流入（标注网盘
    /// 加速），旧实现 mpv 从不报速、浮层无速率可比。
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

    private func startLoadingSpeedTimer(generation: Int) {
        let schedule = { [weak self] in
            guard let self, self.loadGeneration == generation, !self.hasFirstFrame else {
                return
            }
            self.loadingSpeedTimer?.invalidate()
            self.loadingSpeedTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
                guard let self, self.loadGeneration == generation, !self.hasFirstFrame else {
                    timer.invalidate()
                    if self?.loadingSpeedTimer === timer {
                        self?.loadingSpeedTimer = nil
                    }
                    return
                }
                self.refreshDownloadSpeed()
            }
        }
        if Thread.isMainThread {
            schedule()
        } else {
            DispatchQueue.main.async(execute: schedule)
        }
    }

    private func stopLoadingSpeedTimer() {
        let timer = loadingSpeedTimer
        loadingSpeedTimer = nil
        if Thread.isMainThread {
            timer?.invalidate()
        } else if let timer {
            DispatchQueue.main.async { timer.invalidate() }
        }
    }

    private func refreshDownloadSpeed() {
        let proxyRate = cloudProxyActive
            ? PlaybackProxy.cloudThroughput(sessionId: hlsProxySessionId) : nil
        let resolved = PlaybackProxy.resolveSpeed(proxyRate: proxyRate,
                                                  engineRate: 0)
        timeline.updateDownloadSpeed(resolved.rate, label: resolved.label)
    }
    @Published private(set) var tracks: [PlayerTrack] = []
    /// 影片分辨率（dwidth/dheight）；未知为 .zero。全屏方向按宽高比决定。
    @Published private(set) var videoSize: CGSize = .zero
    /// 真实解码流规格（分辨率/HDR/杜比视界/帧率/编码），供小窗与全屏统一展示。
    @Published private(set) var streamInfo = VideoStreamInfo()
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
    /// 当前实际生效的解码模式（由 libmpv `hwdec-current` 实测映射：VT硬解 / 硬解 / 软解）。
    @Published private(set) var activeDecodeMode: String = ""
    /// 当前已加载直链（用于同集复用校验，stop 后清空）。
    private(set) var loadedURL: String?
    /// 当前文件是否已触发 FILE_LOADED（供首帧看门狗判断加载进展）。
    var hasFileLoaded: Bool { fileLoaded }

    static var isRuntimeLoaded: Bool {
        MPVRuntimeAPI.isLoaded
    }

    /// 供单元测试调用：真实执行 MPVRuntime.framework 按需 dlopen + mpv_create/initialize + INT64 属性 ABI 校验。
    static func runRuntimeSelfTest() -> (ok: Bool, loadMs: Double, detail: String)? {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let runtime = MPVRuntimeAPI.load() else {
            return (false, 0, MPVRuntimeAPI.loadError ?? "load failed")
        }
        let loadMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        guard let ctx = runtime.create() else {
            return (false, loadMs, "mm_mpv_create returned nil")
        }
        defer { runtime.terminateDestroy(ctx) }
        _ = runtime.setOptionString(ctx, "vo", "null")
        _ = runtime.setOptionString(ctx, "ao", "null")
        // 校验全部 4K/60fps/HDR 调优选项名与值在当前 libmpv 构建中均被原生接受（rc >= 0）。
        for (name, value) in playbackTuningOptions(hardwareDecodeEnabled: true, isSimulator: false) {
            let optRc = runtime.setOptionString(ctx, name, value)
            guard optRc >= 0 else {
                return (false, loadMs, "setOption(\(name)=\(value)) rc=\(optRc)")
            }
        }
        let initRc = runtime.initialize(ctx)
        guard initRc == 0 else {
            return (false, loadMs, "mm_mpv_initialize rc=\(initRc)")
        }
        let obsRc = runtime.observeProperty(ctx, 100, "dwidth", 3)
        guard obsRc == 0 else {
            return (false, loadMs, "mm_mpv_observe_property(INT64) rc=\(obsRc)")
        }
        var width: Int64 = -1
        _ = runtime.getPropertyInt64(ctx, "dwidth", &width)
        return (true, loadMs, "init=0 obsInt64=0")
    }

    /// 渲染视图（CAMetalLayer 承载），供 MPVRenderView 挂载。
    let metalView = MPVMetalView()

    private let mpvQueue = DispatchQueue(label: "app.marcomovie.mpv", qos: .userInitiated)
    private var api: MPVRuntimeAPI?
    private var mpv: UnsafeMutableRawPointer?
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
    /// mpvQueue 记录最近一次写入 libmpv 的硬解偏好，便于在设置变更后下次 load 立即同步。
    private var appliedHardwareDecode: Bool?
    private var hlsProxySessionId: String?
    /// 首帧前速率刷新定时器：mpv 无 time/cache 事件时浮层无速率。
    private var loadingSpeedTimer: Timer?
    /// 当前是否网盘多连接会话（demuxer 缓冲放大吃满多连接吞吐）。
    private var cloudProxyActive = false
    /// 当前画面比例：handle 未初始化时 setAspect 先存下，
    /// load 初始化后应用（小窗铺满设置此前丢失）。
    private var currentAspect: PlayerAspectMode = .fit
    /// 静音偏好：handle 未初始化时先存下，load 后应用，
    /// 切集/切引擎重建 handle 不丢静音（2026-12-23 真机反馈）。
    private(set) var isMuted = false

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
        let timer = loadingSpeedTimer
        loadingSpeedTimer = nil
        if let timer {
            if Thread.isMainThread {
                timer.invalidate()
            } else {
                DispatchQueue.main.async { timer.invalidate() }
            }
        }
        wakeupBox?.detach()
        PlaybackProxy.cancel(hlsProxySessionId)
        hlsProxySessionId = nil
        let handle = mpv
        let runtime = api
        let box = wakeupBox
        mpv = nil
        api = nil
        wakeupBox = nil
        guard let handle, let runtime else { return }
        mpvQueue.async {
            runtime.setWakeupCallback(handle, nil, nil)
            runtime.terminateDestroy(handle)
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
        downloadSpeed = 0
        tracks = []
        let clampedStart = max(startAt, 0)
        currentTime = clampedStart
        duration = 0
        // 本地重置（切集防旧分辨率/首帧状态残留驱动旋转与浮层）
        // 与 Gemini 重置（缓冲清零、进度锚定起播点）取并集。
        videoSize = .zero
        streamInfo = VideoStreamInfo()
        metalView.videoSize = .zero
        hasFirstFrame = false
        activeDecodeMode = ""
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
            let previousProxySessionId = hlsProxySessionId
            hlsProxySessionId = nil
            mpvQueue.async { [weak self] in
                defer { PlaybackProxy.cancel(previousProxySessionId) }
                guard let self else { return }
                self.eventGeneration = generation
                _ = self.command(["stop"])
            }
            return
        }
        loadedURL = result.url
        startLoadingSpeedTimer(generation: generation)
        isBuffering = true
        state = .loading
        let previousSessionId = hlsProxySessionId
        let proxied = PlaybackProxy.prepare(for: result, startAt: clampedStart)
        if previousSessionId != proxied.sessionId {
            PlaybackProxy.cancel(previousSessionId)
        }
        hlsProxySessionId = proxied.sessionId
        cloudProxyActive = proxied.isCloud
        let cloudActive = proxied.isCloud
        let effectiveURL = proxied.urlString
        let effectiveHeaders = proxied.sessionId != nil ? [:] : result.headers
        AppLogger.shared.log("PLAYER", "mpv load host=\(url.host ?? "local") format=\(result.format ?? "未知") headers=\(result.headers.count)个 startAt=\(Int(clampedStart))s proxy=\(proxied.sessionId != nil) cloud=\(proxied.isCloud)")
        let layerPointer = Int64(Int(bitPattern: Unmanaged.passUnretained(metalView.metalLayer).toOpaque()))
        let preferHardwareDecode = AppStore.shared.settings.mpvHardwareDecode
        // 捕获 load 时刻的播放意图：调用方随后 play()/pause() 的
        // setPaused 在同一串行队列排在本块之后，最终状态以其为准。
        let pauseOnLoad = !wantsToPlay
        mpvQueue.async { [weak self] in
            guard let self else { return }
            guard self.ensureInitialized(layerPointer: layerPointer,
                                         preferHardwareDecode: preferHardwareDecode) else { return }
            self.applyAspect(self.currentAspect)
            self.applyMuteOnQueue()
            if self.appliedHardwareDecode != preferHardwareDecode,
               let mpv = self.mpv, let api = self.api {
                let option = Self.hardwareDecodeOption(enabled: preferHardwareDecode,
                                                       isSimulator: Self.isSimulatorBuild)
                _ = api.setPropertyString(mpv, "hwdec", option)
                self.appliedHardwareDecode = preferHardwareDecode
            }
            self.lastDispatchedTime = -1
            self.lastDispatchedCache = -1
            self.applyHeaders(effectiveHeaders)
            if let mpv = self.mpv, let api = self.api {
                // 网盘多连接：缓冲上限 256MiB + 预读 45s（字节封顶防内存爆），
                // 首帧前预读 10s 避免起播带宽竞争；普通线保持原参数。
                _ = api.setPropertyString(mpv, "demuxer-max-bytes",
                                          cloudActive ? "256MiB" : "64MiB")
                _ = api.setPropertyString(mpv, "demuxer-max-back-bytes",
                                          cloudActive ? "32MiB" : "16MiB")
                _ = api.setPropertyString(mpv, "demuxer-readahead-secs",
                                          cloudActive ? "10" : "5")
                // 网盘大文件 moov 在尾部：64KB 只探到内嵌 png 封面轨
                // （2026-12-27 实测），但 5MiB/2s 探测本身拖首帧
                // （2026-12-31 .mov 等待 13s）；cover-art-auto 已关，
                // 云盘档 1MiB/0.5s 够探真轨且不拖尾探。
                _ = api.setPropertyString(mpv, "demuxer-lavf-probesize",
                                          cloudActive ? "1048576" : "65536")
                _ = api.setPropertyString(mpv, "demuxer-lavf-analyzeduration",
                                          cloudActive ? "0.5" : "0.3")
                let startSpec = clampedStart > 0 ? String(format: "+%.2f", clampedStart) : "none"
                _ = api.setPropertyString(mpv, "start", startSpec)
                // 显式 pause=!wantsToPlay，不继承上一文件的 pause 残留。
                _ = api.setPropertyFlag(mpv, "pause", pauseOnLoad ? 1 : 0)
            }
            // 此后排空的事件属本代；此前旧代事件回主线程时被代次校验丢弃。
            self.eventGeneration = generation
            let rc = self.command(["loadfile", effectiveURL, "replace"])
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
        stopLoadingSpeedTimer()
        let generation = loadGeneration
        wantsToPlay = false
        isPaused = true
        isPlaying = false
        isBuffering = false
        hasFirstFrame = false
        hasPlaybackRestarted = false
        activeDecodeMode = ""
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
        downloadSpeed = 0
        cloudProxyActive = false
        videoSize = .zero
        streamInfo = VideoStreamInfo()
        metalView.videoSize = .zero
        pendingVideoWidth = 0
        pendingVideoHeight = 0
        tracks = []
        errorMessage = nil
        seekHoldTarget = nil
        seekHoldDeadline = nil
        state = .idle
        metalView.setPlaybackActive(false)
        let previousProxySessionId = hlsProxySessionId
        hlsProxySessionId = nil
        mpvQueue.async { [weak self] in
            defer { PlaybackProxy.cancel(previousProxySessionId) }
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

    /// 原生静音（libmpv mute 属性）：不碰系统音量，
    /// 切集 load 后由 applyMuteOnQueue 补应用。
    func setMuted(_ muted: Bool) {
        isMuted = muted
        mpvQueue.async { [weak self] in
            self?.applyMuteOnQueue()
        }
    }

    /// mpvQueue 上应用静音并回读真实属性打日志（验收探针）。
    private func applyMuteOnQueue() {
        guard let mpv, let api else { return }
        let rc = api.setPropertyFlag(mpv, "mute", isMuted ? 1 : 0)
        AppLogger.shared.log(
            "PLAYER", "mpv mute=\(isMuted) rc=\(rc)")
    }

    /// 设置倍速并立即生效。
    func setRate(_ newRate: Float) {
        rate = min(max(newRate, 0.25), 3.0)
        let value = Double(rate)
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv, let api = self.api else { return }
            _ = api.setPropertyDouble(mpv, "speed", value)
        }
    }

    /// 运行时热切换 mpv 硬件/软件解码，并异步回读真实 `hwdec-current` 更新界面展示。
    func setHardwareDecode(enabled: Bool) {
        let generation = loadGeneration
        mpvQueue.async { [weak self] in
            guard let self else { return }
            self.appliedHardwareDecode = enabled
            guard let mpv = self.mpv, let api = self.api else { return }
            let option = Self.hardwareDecodeOption(enabled: enabled, isSimulator: Self.isSimulatorBuild)
            let rc = api.setPropertyString(mpv, "hwdec", option)
            AppLogger.shared.log("PLAYER", "mpv 解码模式切换 -> hwdec=\(option) rc=\(rc)")
            self.queryAndPublishDecodeModeOnQueue(generation: generation)
            // libmpv 热切解码器后 `hwdec-current` 在下一解码帧就绪时更新，延迟复读一次保证显示真实状态。
            self.mpvQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.queryAndPublishDecodeModeOnQueue(generation: generation)
            }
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
        currentAspect = mode
        mpvQueue.async { [weak self] in
            self?.applyAspect(mode)
        }
    }

    /// mpvQueue 上应用画面比例（handle 未初始化时静默，load 后补应用）。
    private func applyAspect(_ mode: PlayerAspectMode) {
            guard let mpv, let api else { return }
            switch mode {
            case .fit:
                _ = api.setPropertyString(mpv, "panscan", "0")
                _ = api.setPropertyString(mpv, "video-aspect-override", "-1")
            case .fill:
                _ = api.setPropertyString(mpv, "panscan", "1")
                _ = api.setPropertyString(mpv, "video-aspect-override", "-1")
            case .stretch:
                _ = api.setPropertyString(mpv, "panscan", "0")
                _ = self.command(["set", "video-aspect-override", "16:9"])
            case .ratio16x9:
                _ = api.setPropertyString(mpv, "panscan", "0")
                _ = api.setPropertyString(mpv, "video-aspect-override", "16:9")
            case .ratio4x3:
                _ = api.setPropertyString(mpv, "panscan", "0")
                _ = api.setPropertyString(mpv, "video-aspect-override", "4:3")
            }
    }

    func refreshTracks() {
        let generation = loadGeneration
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv, let api = self.api,
                  let cstr = api.getPropertyString(mpv, "track-list") else { return }
            let json = String(cString: cstr)
            api.free(cstr)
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
            // 有内封字幕轨时补「关闭字幕」项（sid=no），
            // 否则选中后无法关、外挂字幕还会与内封双显。
            if result.contains(where: { $0.kind == .subtitle }) {
                let anySelected = result.contains {
                    $0.kind == .subtitle && $0.selected
                }
                result.append(PlayerTrack(id: "sub-off", kind: .subtitle,
                                          title: "关闭字幕",
                                          selected: !anySelected))
            }
            DispatchQueue.main.async {
                guard self.loadGeneration == generation else { return }
                self.tracks = result
            }
        }
    }

    /// 外挂字幕加载后关内封轨，防双显（用户可在轨道页重选）。
    func disableEmbeddedSubtitles() {
        selectTrack(PlayerTrack(id: "sub-off", kind: .subtitle,
                                title: "关闭字幕", selected: true))
    }

    func selectTrack(_ track: PlayerTrack) {
        let raw = track.id.split(separator: "-").last.map(String.init) ?? "no"
        let id = raw == "off" ? "no" : raw
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv, let api = self.api else { return }
            _ = api.setPropertyString(mpv, track.kind == .audio ? "aid" : "sid", id)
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

    private func ensureInitialized(layerPointer: Int64, preferHardwareDecode: Bool) -> Bool {
        if mpv != nil { return true }
        guard let runtime = MPVRuntimeAPI.load() else {
            failOnMain(MPVRuntimeAPI.loadError ?? "MPVRuntime.framework 加载失败")
            return false
        }
        api = runtime
        guard let handle = runtime.create() else {
            failOnMain("mpv_create 失败")
            return false
        }
        _ = runtime.setOptionInt64(handle, "wid", layerPointer)
        let shaderCacheDir: String = {
            let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
                .appendingPathComponent("BingTVMPVShaders", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.path
        }()
        let tuningOptions = Self.playbackTuningOptions(hardwareDecodeEnabled: preferHardwareDecode,
                                                       isSimulator: Self.isSimulatorBuild)
        let options: [(String, String)] = [
            ("config", "no"),
            ("vo", "gpu-next"),
            ("gpu-api", "vulkan"),
            ("gpu-context", "moltenvk"),
            ("gpu-shader-cache-dir", shaderCacheDir),
        ] + tuningOptions + [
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
            ("demuxer-lavf-probesize", "65536"),
            ("demuxer-lavf-analyzeduration", "0.3"),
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
            // 内嵌封面图（png attached pic）会被 mpv 当视频轨选中，
            // 解码失败整片 no audio or video data played（2026-12-27
            // 夸克 4K mp4 实测）；关封面图自动显示只选真视频轨。
            ("cover-art-auto", "no"),
            ("audio-display", "no"),
        ]
        for (name, value) in options {
            let rc = runtime.setOptionString(handle, name, value)
            if rc < 0 {
                AppLogger.shared.log("PLAYER", "mpv 选项 \(name)=\(value) 被拒：\(Self.errorString(rc, api: runtime))")
            }
        }
        let rc = runtime.initialize(handle)
        guard rc >= 0 else {
            runtime.terminateDestroy(handle)
            failOnMain("mpv_initialize 失败：\(Self.errorString(rc, api: runtime))")
            return false
        }
        mpv = handle
        appliedHardwareDecode = preferHardwareDecode
        _ = runtime.requestLogMessages(handle, "warn")
        let box = MPVWakeupBox(engine: self, queue: mpvQueue)
        wakeupBox = box
        // 显式 @convention(c) 函数指针，经安全盒子转发，允许 deinit 异步销毁而不悬垂。
        runtime.setWakeupCallback(handle, mpvWakeupCallback,
                                  Unmanaged.passUnretained(box).toOpaque())
        _ = runtime.observeProperty(handle, 1, "pause", 1)
        _ = runtime.observeProperty(handle, 2, "time-pos", 2)
        _ = runtime.observeProperty(handle, 3, "duration", 2)
        _ = runtime.observeProperty(handle, 4, "paused-for-cache", 1)
        _ = runtime.observeProperty(handle, 5, "eof-reached", 1)
        _ = runtime.observeProperty(handle, 6, "demuxer-cache-time", 2)
        _ = runtime.observeProperty(handle, 7, "dwidth", 3)
        _ = runtime.observeProperty(handle, 8, "dheight", 3)
        _ = runtime.setPropertyDouble(handle, "speed", Double(rate))
        let hwOpt = Self.hardwareDecodeOption(enabled: preferHardwareDecode, isSimulator: Self.isSimulatorBuild)
        AppLogger.shared.log("PLAYER", "mpv 已初始化（gpu-next/moltenvk hwdec=\(hwOpt) hwdec-codecs=all bilinear/framedrop=vo）")
        return true
    }

    /// http headers 透传：每次换源先清空上一集的 user-agent/referrer，避免跨集泄漏；
    /// 其余经 change-list 逐条 append（避开逗号分隔对 Cookie 的破坏）。
    private func applyHeaders(_ headers: [String: String]) {
        guard let mpv, let api else { return }
        _ = command(["change-list", "http-header-fields", "clr", ""])
        _ = api.setPropertyString(mpv, "user-agent", HTTPClient.browserUserAgent)
        _ = api.setPropertyString(mpv, "referrer", "")
        for (key, value) in headers {
            switch key.lowercased() {
            case "user-agent":
                _ = api.setPropertyString(mpv, "user-agent", value)
            case "referer", "referrer":
                _ = api.setPropertyString(mpv, "referrer", value)
            default:
                _ = command(["change-list", "http-header-fields", "append", "\(key): \(value)"])
            }
        }
    }

    private func setPaused(_ paused: Bool) {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv, let api = self.api else { return }
            _ = api.setPropertyFlag(mpv, "pause", paused ? 1 : 0)
        }
    }

    @discardableResult
    private func command(_ args: [String]) -> Int32 {
        guard let mpv, let api else { return -1 }
        var cArgs: [UnsafePointer<CChar>?] = args.map { strdup($0).map { UnsafePointer($0) } }
        cArgs.append(nil)
        defer { cArgs.forEach { if let p = $0 { free(UnsafeMutablePointer(mutating: p)) } } }
        return api.command(mpv, &cArgs)
    }

    private static func errorString(_ code: Int32, api: MPVRuntimeAPI? = MPVRuntimeAPI.load()) -> String {
        guard let api, let cString = api.errorString(code) else { return "错误码 \(code)" }
        return String(cString: cString)
    }

    // MARK: - 事件排空（mpvQueue）

    fileprivate func drainEvents() {
        guard let mpv, let api else { return }
        var kind: Int32 = 0
        var replyUserdata: UInt64 = 0
        var formatKind: Int32 = 0
        var intVal: Int32 = 0
        var doubleVal: Double = 0
        var int64Val: Int64 = 0
        var strVal: UnsafePointer<CChar>? = nil
        while api.pollEvent(mpv, &kind, &replyUserdata, &formatKind, &intVal, &doubleVal, &int64Val, &strVal) != 0 {
            handleEvent(kind: kind,
                        replyUserdata: replyUserdata,
                        formatKind: formatKind,
                        intVal: intVal,
                        doubleVal: doubleVal,
                        int64Val: int64Val,
                        strVal: strVal)
        }
    }

    private func handleEvent(kind: Int32,
                             replyUserdata: UInt64,
                             formatKind: Int32,
                             intVal: Int32,
                             doubleVal: Double,
                             int64Val: Int64,
                             strVal: UnsafePointer<CChar>?) {
        // 本事件所属 load 代次（mpvQueue 侧 eventGeneration）；
        // 回主线程更新 @Published 前与 loadGeneration 校验，
        // 旧集事件一律丢弃，不污染新集状态。
        let generation = eventGeneration
        switch kind {
        case 1: // PROPERTY_CHANGE
            switch replyUserdata {
            case 1: // pause
                guard formatKind == 1 else { return }
                let paused = intVal != 0
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.isPaused = paused
                    self.refreshState()
                }
            case 2: // time-pos（在 mpvQueue 侧先行节流，避免 60Hz 刷爆主线程）
                guard formatKind == 2, doubleVal.isFinite else { return }
                let time = doubleVal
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
                    self.refreshDownloadSpeed()
                }
            case 3: // duration
                guard formatKind == 2 else { return }
                let value = doubleVal
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    if value.isFinite, value > 0, abs(value - self.duration) >= 0.5 {
                        self.duration = value
                    }
                }
            case 4: // paused-for-cache
                guard formatKind == 1 else { return }
                let buffering = intVal != 0
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.pausedForCache = buffering
                    self.refreshState()
                }
            case 5: // eof-reached（keep-open 下 END_FILE 不触发，靠它报 ended）
                if formatKind == 1, intVal != 0 {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.loadGeneration == generation else { return }
                        self.isPlaying = false
                        self.isBuffering = false
                        self.state = .ended
                    }
                }
            case 6: // demuxer-cache-time（mpvQueue 侧节流，>=0.5s 才推主线程）
                guard formatKind == 2, doubleVal.isFinite else { return }
                let value = doubleVal
                if lastDispatchedCache >= 0 && abs(value - lastDispatchedCache) < 0.5 { return }
                lastDispatchedCache = value
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.bufferedTime = max(value, 0)
                    self.refreshDownloadSpeed()
                }
            case 7, 8: // dwidth / dheight
                guard formatKind == 3 else { return }
                let dimension = int64Val
                let isWidth = replyUserdata == 7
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
                    let w = Int(self.pendingVideoWidth)
                    let h = Int(self.pendingVideoHeight)
                    if self.streamInfo.width != w || self.streamInfo.height != h {
                        var next = self.streamInfo
                        next.width = w
                        next.height = h
                        self.streamInfo = next
                    }
                }
            default:
                break
            }
        case 2: // FILE_LOADED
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
        case 3: // PLAYBACK_RESTART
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
                    // 首帧已出，把预读缓冲从 5s 恢复到 20s 增强抗抖动，同时记录实际生效的 hwdec-current。
                    self.mpvQueue.async { [weak self] in
                        guard let self, let mpv = self.mpv, let api = self.api else { return }
                        _ = api.setPropertyString(mpv, "demuxer-readahead-secs",
                                                  self.cloudProxyActive ? "45" : "20")
                        let hwdecRaw = self.readPropertyStringOnQueue(mpv: mpv, api: api, name: "hwdec-current") ?? "no"
                        let fpsRaw = self.readPropertyStringOnQueue(mpv: mpv, api: api, name: "container-fps") ?? "?"
                        let label = Self.decodeModeLabel(hwdecCurrent: hwdecRaw)
                        AppLogger.shared.log("PLAYER", "mpv 首帧(playback-restart) load→首帧=\(ms)ms fps=\(fpsRaw) decode=\(label)(hwdec-current=\(hwdecRaw))")
                    }
                }
                self.refreshState()
            }
        case 4: // END_FILE
            switch intVal {
            case 1: // EOF
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.isPlaying = false
                    self.isBuffering = false
                    self.state = .ended
                }
            case 2: // ERROR
                failOnMain("mpv 播放失败：\(Self.errorString(formatKind, api: api))",
                           generation: generation)
            default:
                break // STOP/REDIRECT：换文件或手动停止，不报状态
            }
        case 5: // LOG_MESSAGE
            if let text = strVal {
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
            guard let self, let mpv = self.mpv, let api = self.api else { return }
            self.queryAndPublishDecodeModeOnQueue(generation: generation)
            var width: Int64 = 0
            var height: Int64 = 0
            _ = api.getPropertyInt64(mpv, "dwidth", &width)
            _ = api.getPropertyInt64(mpv, "dheight", &height)
            let fpsStr = self.readPropertyStringOnQueue(mpv: mpv, api: api, name: "container-fps")
                ?? self.readPropertyStringOnQueue(mpv: mpv, api: api, name: "estimated-vf-fps")
            let fps = fpsStr.flatMap(Double.init) ?? 0
            let vCodecRaw = self.readPropertyStringOnQueue(mpv: mpv, api: api, name: "video-format")
                ?? self.readPropertyStringOnQueue(mpv: mpv, api: api, name: "video-codec")
            let aCodecRaw = self.readPropertyStringOnQueue(mpv: mpv, api: api, name: "audio-codec-name")
            let gamma = self.readPropertyStringOnQueue(mpv: mpv, api: api, name: "video-params/gamma")
            let primaries = self.readPropertyStringOnQueue(mpv: mpv, api: api, name: "video-params/primaries")
            let colormatrix = self.readPropertyStringOnQueue(mpv: mpv, api: api, name: "video-params/colormatrix")
            let pixFmt = self.readPropertyStringOnQueue(mpv: mpv, api: api, name: "video-params/hw-pixelformat")
                ?? self.readPropertyStringOnQueue(mpv: mpv, api: api, name: "video-params/pixelformat")
            let sigPeakStr = self.readPropertyStringOnQueue(mpv: mpv, api: api, name: "video-params/sig-peak")
            let sigPeak = sigPeakStr.flatMap(Double.init) ?? 0

            let info = VideoStreamInfo(
                width: width > 0 ? Int(width) : 0,
                height: height > 0 ? Int(height) : 0,
                fps: fps,
                videoCodec: VideoStreamInfo.normalizeVideoCodec(vCodecRaw),
                audioCodec: VideoStreamInfo.normalizeAudioCodec(aCodecRaw),
                bitDepth: VideoStreamInfo.inferBitDepth(pixelFormat: pixFmt),
                dynamicRange: VideoStreamInfo.classifyDynamicRange(
                    transfer: gamma,
                    primaries: primaries,
                    colormatrix: colormatrix,
                    codec: vCodecRaw,
                    sigPeak: sigPeak
                )
            )
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                if width > 0, height > 0 {
                    self.pendingVideoWidth = width
                    self.pendingVideoHeight = height
                    let size = CGSize(width: CGFloat(width), height: CGFloat(height))
                    if self.videoSize != size {
                        self.videoSize = size
                        self.metalView.videoSize = size
                        self.metalView.setNeedsLayout()
                    }
                }
                var merged = self.streamInfo
                if info.width > 0, info.height > 0 {
                    merged.width = info.width
                    merged.height = info.height
                }
                if info.fps > 0 { merged.fps = info.fps }
                if !info.videoCodec.isEmpty { merged.videoCodec = info.videoCodec }
                if !info.audioCodec.isEmpty { merged.audioCodec = info.audioCodec }
                if info.bitDepth > 0 { merged.bitDepth = info.bitDepth }
                if info.dynamicRange != .sdr || merged.dynamicRange == .sdr {
                    merged.dynamicRange = info.dynamicRange
                }
                if self.streamInfo != merged {
                    self.streamInfo = merged
                }
            }
        }
    }

    private func readPropertyStringOnQueue(mpv: UnsafeMutableRawPointer,
                                           api: MPVRuntimeAPI,
                                           name: String) -> String? {
        guard let cstr = api.getPropertyString(mpv, name) else { return nil }
        defer { api.free(cstr) }
        return String(cString: cstr)
    }

    private func queryAndPublishDecodeModeOnQueue(generation: Int) {
        guard let mpv, let api else { return }
        let raw = readPropertyStringOnQueue(mpv: mpv, api: api, name: "hwdec-current")
        let label = Self.decodeModeLabel(hwdecCurrent: raw)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.loadGeneration == generation else { return }
            if self.activeDecodeMode != label {
                self.activeDecodeMode = label
            }
        }
    }

    /// 主线程：由 isPaused/pausedForCache/fileLoaded 派生展示状态（值变化才发布，零冗余广播）。
    private func refreshState() {
        let nextBuffering = fileLoaded ? pausedForCache : (state == .loading)
        if isBuffering != nextBuffering { isBuffering = nextBuffering }
        let nextPlaying = fileLoaded && !isPaused && !pausedForCache
        if isPlaying != nextPlaying { isPlaying = nextPlaying }
        metalView.setPlaybackActive(nextPlaying)
        // hasFirstFrame 只由 PLAYBACK_RESTART + 表面 ready 决定（见上），
        // isPlaying 为真但表面未挂载时画面仍是黑的，不能假报出画。
        guard fileLoaded, errorMessage == nil else { return }
        let nextState: PlayerState
        if pausedForCache && wantsToPlay {
            nextState = .buffering
        } else if isPaused {
            nextState = .paused
        } else {
            nextState = .playing
        }
        if state != nextState { state = nextState }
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

    private var playbackActive = false
    private var refreshKeepAliveLink: CADisplayLink?
    private final class DisplayLinkProxy {
        @objc func tick(_ link: CADisplayLink) {}
    }
    private let displayLinkProxy = DisplayLinkProxy()

    deinit {
        refreshKeepAliveLink?.invalidate()
        refreshKeepAliveLink = nil
    }

    /// 播放期间向 ProMotion 声明屏幕最高刷新率（暂停/离窗即停，零额外绘制开销），
    /// 避免裸 CAMetalLayer 播 24/25fps 时被系统 VRR 降档到 30/48Hz 或频繁跳档造成拖影抖动。
    func setPlaybackActive(_ active: Bool) {
        playbackActive = active
        updateRefreshKeepAlive()
    }

    private func updateRefreshKeepAlive() {
        let shouldRun = playbackActive && window != nil
        if shouldRun {
            let link: CADisplayLink
            if let existing = refreshKeepAliveLink {
                link = existing
            } else {
                let created = CADisplayLink(target: displayLinkProxy, selector: #selector(DisplayLinkProxy.tick(_:)))
                created.add(to: .main, forMode: .common)
                refreshKeepAliveLink = created
                link = created
            }
            let maxFps = max(60, window?.screen.maximumFramesPerSecond ?? UIScreen.main.maximumFramesPerSecond)
            if #available(iOS 15.0, *) {
                let minFps: Float = maxFps >= 120 ? 60 : 30
                let range = CAFrameRateRange(minimum: minFps, maximum: Float(maxFps), preferred: Float(maxFps))
                if link.preferredFrameRateRange != range {
                    link.preferredFrameRateRange = range
                }
            } else {
                link.preferredFramesPerSecond = maxFps
            }
            if link.isPaused { link.isPaused = false }
        } else if let link = refreshKeepAliveLink, !link.isPaused {
            link.isPaused = true
        }
    }

    private func reportSurfaceReady() {
        updateRefreshKeepAlive()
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
        #if !targetEnvironment(simulator)
        if #available(iOS 16.0, *) {
            // 配合 mpv `target-colorspace-hint=yes` 解锁真机 HDR/EDR 高动态范围直出。
            metalLayer.wantsExtendedDynamicRangeContent = true
        }
        #endif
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
    let timeline = PlaybackTimeline()
    @Published private(set) var isPlaying = false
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
    @Published private(set) var rate: Float = 1.0
    private(set) var bufferedTime: Double {
        get { timeline.bufferedTime }
        set { timeline.updateBufferedTime(newValue) }
    }
    var downloadSpeed: Double { timeline.downloadSpeed }
    @Published private(set) var tracks: [PlayerTrack] = []
    @Published private(set) var videoSize: CGSize = .zero
    @Published private(set) var streamInfo = VideoStreamInfo()
    @Published private(set) var hasFirstFrame = false
    @Published private(set) var hasPlaybackRestarted = false
    @Published private(set) var isSurfaceReady = false
    @Published private(set) var activeDecodeMode: String = ""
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

    private(set) var isMuted = false
    func setMuted(_ muted: Bool) { isMuted = muted }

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

    static var isRuntimeLoaded: Bool { false }
    static func runRuntimeSelfTest() -> (ok: Bool, loadMs: Double, detail: String)? { nil }

    func setAspect(_ mode: PlayerAspectMode) {}
    func setHardwareDecode(enabled: Bool) {}
    func refreshTracks() {}
    func selectTrack(_ track: PlayerTrack) {}
    func captureFrame(completion: @escaping (Data?) -> Void) { completion(nil) }
}

#endif

extension MPVPlayerEngine {
    static var isSimulatorBuild: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    /// 按用户偏好与运行环境生成 mpv `hwdec` 选项值（模拟器无 VideoToolbox 固定 `no`；
    /// 真机优先零拷贝 `videotoolbox`，不兼容格式自动兜底 `videotoolbox-copy` 硬解，尽量不回退 CPU 软解）。
    static func hardwareDecodeOption(enabled: Bool, isSimulator: Bool) -> String {
        (isSimulator || !enabled) ? "no" : "videotoolbox,videotoolbox-copy"
    }

    /// 将 libmpv `hwdec-current` 真实属性值映射为面向用户的解码标签。
    static func decodeModeLabel(hwdecCurrent: String?) -> String {
        let raw = (hwdecCurrent ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if raw.isEmpty || raw == "no" || raw == "none" {
            return "软解"
        }
        if raw.contains("videotoolbox") {
            return "VT硬解"
        }
        return "硬解"
    }

    /// 4K 60fps 低发热 + 全硬解编码器白名单 + 真机 HDR/EDR 透传参数（单一权威来源）。
    static func playbackTuningOptions(hardwareDecodeEnabled: Bool, isSimulator: Bool) -> [(String, String)] {
        var opts: [(String, String)] = [
            ("hwdec", hardwareDecodeOption(enabled: hardwareDecodeEnabled, isSimulator: isSimulator)),
            // 放开所有 VideoToolbox 支持的编解码器（HEVC / VP9 / AV1 / H.264），不限于默认子集。
            ("hwdec-codecs", "all"),
            // 4K 60fps 轻量化 GPU 缩放：Retina 屏下走 Metal 硬件单次采样，明显降低 4K 60fps 发热与掉帧。
            ("scale", "bilinear"),
            ("cscale", "bilinear"),
            ("dscale", "bilinear"),
            // 60fps 高帧率允许显示端丢弃迟到帧以保音画同步流畅。
            ("framedrop", "vo"),
            // 软解兜底时自动利用全部 CPU 核心。
            ("vd-lavc-threads", "0"),
        ]
        if !isSimulator {
            // 配合 CAMetalLayer.wantsExtendedDynamicRangeContent 透传 HDR/EDR 色彩空间。
            opts.append(("target-colorspace-hint", "yes"))
        }
        return opts
    }
}
