import Combine
import Foundation

#if MM_MPV_ENGINE
import AVFoundation
import Darwin
import QuartzCore
import UIKit

/// MPVRuntime.framework 动态加载器：
/// 将 ~27MB 的 MPVKit（FFmpeg + MoltenVK + shaderc + gnutls 等）移出主二进制，
/// 冷启动零映射；首次进详情页后台静默预热或首次播片时按需 `dlopen` 加载并常驻进程。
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
        var candidates = ["@rpath/MPVRuntime.framework/MPVRuntime"]
        if let fwDir = Bundle.main.privateFrameworksURL {
            candidates.append(fwDir.appendingPathComponent("MPVRuntime.framework/MPVRuntime").path)
        }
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
        self.free = free
        self.requestLogMessages = requestLogMessages
        self.setWakeupCallback = setWakeupCallback
        self.observeProperty = observeProperty
        self.command = command
        self.errorString = errorString
        self.pollEvent = pollEvent
    }
}

/// mpv 播放引擎（真实现，MPVKit 1.1.0 LGPL：mpv v0.42.0 + FFmpeg n9.1，经 MPVRuntime.framework 按需加载）。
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
    /// 进入详情页时后台静默预热 MPVRuntime.framework，点击播放时零加载延迟。
    static func prewarmRuntimeAsync() {
        MPVRuntimeAPI.prewarmAsync()
    }

    /// 供单元测试调用：真实执行 MPVRuntime.framework 按需 dlopen + mpv_create + 选项设置 + 销毁。
    static func runRuntimeSelfTest() -> (ok: Bool, loadMs: Double, detail: String)? {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let api = MPVRuntimeAPI.load() else {
            return (false, 0, MPVRuntimeAPI.loadError ?? "load failed")
        }
        let loadMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        guard let handle = api.create() else {
            return (false, loadMs, "mm_mpv_create returned nil")
        }
        defer { api.terminateDestroy(handle) }
        let rc = api.setOptionString(handle, "config", "no")
        let errStr = api.errorString(0).map { String(cString: $0) } ?? ""
        return (rc == 0 && !errStr.isEmpty, loadMs, "rc=\(rc) err0=\(errStr)")
    }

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

    /// 渲染视图（CAMetalLayer 承载），供 MPVRenderView 挂载。
    let metalView = MPVMetalView()

    private let mpvQueue = DispatchQueue(label: "app.marcomovie.mpv", qos: .userInitiated)
    private var api: MPVRuntimeAPI?
    private var mpv: UnsafeMutableRawPointer?
    private var wakeupBox: MPVWakeupBox?
    private var wantsToPlay = false
    private var isPaused = true
    private var pausedForCache = false
    private var fileLoaded = false
    private var lastPublishedTime: Double = -1
    private var lastDispatchedTime: Double = -1
    private var lastDispatchedCache: Double = -1
    private var loadStartedAt: Date?
    private var firstFrameLogged = false
    /// seek 目标保持：seek 后 time-pos 仍会先报旧位置，直接发布会让
    /// 进度条回退；保持目标显示，直到实际位置进入目标 ±1s（或超时）。
    private var seekHoldTarget: Double?
    private var seekHoldDeadline: Date?

    deinit {
        // 立刻断开弱引用盒子防止回调访问已释放 self，再在后台队列异步销毁 mpv，
        // 绝不在主线程 mpvQueue.sync 阻塞 UI 200~800ms。
        wakeupBox?.detach()
        let handle = mpv
        let runtime = api
        let box = wakeupBox
        mpv = nil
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
        errorMessage = nil
        let clampedStart = max(startAt, 0)
        currentTime = clampedStart
        duration = 0
        bufferedTime = 0
        lastPublishedTime = clampedStart
        fileLoaded = false
        loadStartedAt = Date()
        firstFrameLogged = false
        seekHoldTarget = clampedStart > 0 ? clampedStart : nil
        seekHoldDeadline = clampedStart > 0 ? Date().addingTimeInterval(4) : nil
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
        AppLogger.shared.log("PLAYER", "mpv load host=\(url.host ?? "local") format=\(result.format ?? "未知") headers=\(result.headers.count)个 startAt=\(Int(clampedStart))s")
        let layerPointer = Int64(Int(bitPattern: Unmanaged.passUnretained(metalView.metalLayer).toOpaque()))
        mpvQueue.async { [weak self] in
            guard let self else { return }
            guard self.ensureInitialized(layerPointer: layerPointer),
                  let api = self.api else { return }
            self.lastDispatchedTime = -1
            self.lastDispatchedCache = -1
            self.applyHeaders(result.headers)
            if let mpv = self.mpv {
                let startSpec = clampedStart > 0 ? String(format: "+%.2f", clampedStart) : "none"
                _ = api.setPropertyString(mpv, "start", startSpec)
            }
            let rc = self.command(["loadfile", result.url, "replace"])
            if rc < 0 {
                self.failOnMain("mpv 加载失败：\(self.errorString(rc))")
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

    func seek(to seconds: Double) {
        let target = max(seconds, 0)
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
            guard let self, let mpv = self.mpv, let api = self.api else { return }
            _ = api.setPropertyDouble(mpv, "speed", value)
        }
    }

    /// 画面比例（安卓：原始/铺满/拉伸/16:9/4:3）。
    func setAspect(_ mode: PlayerAspectMode) {
        mpvQueue.async { [weak self] in
            guard let self, let mpv = self.mpv, let api = self.api else { return }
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
    }

    func refreshTracks() {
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
            DispatchQueue.main.async { self.tracks = result }
        }
    }

    func selectTrack(_ track: PlayerTrack) {
        let id = track.id.split(separator: "-").last.map(String.init) ?? "no"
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

    private func ensureInitialized(layerPointer: Int64) -> Bool {
        if mpv != nil && api != nil { return true }
        guard let runtime = api ?? MPVRuntimeAPI.load() else {
            failOnMain(MPVRuntimeAPI.loadError ?? "MPVRuntime 加载失败")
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
        let options: [(String, String)] = [
            ("config", "no"),
            ("vo", "gpu-next"),
            ("gpu-api", "vulkan"),
            ("gpu-context", "moltenvk"),
            ("gpu-shader-cache-dir", shaderCacheDir),
            ("hwdec", "videotoolbox"),
            ("keep-open", "yes"),
            ("idle", "yes"),
            ("osc", "no"),
            ("input-default-bindings", "no"),
            ("input-vo-keyboard", "no"),
            ("ytdl", "no"),
            ("cache", "yes"),
            ("cache-pause-initial", "yes"),
            ("cache-pause-wait", "1"),
            ("demuxer-max-bytes", "64MiB"),
            ("demuxer-max-back-bytes", "16MiB"),
            ("demuxer-readahead-secs", "20"),
            ("demuxer-lavf-probesize", "1048576"),
            ("demuxer-lavf-analyzeduration", "1.5"),
            ("stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_delay_max=2,http_persistent=1"),
            ("network-timeout", "12"),
            ("prefetch-playlist", "yes"),
            ("sub-auto", "fuzzy"),
        ]
        for (name, value) in options {
            let rc = runtime.setOptionString(handle, name, value)
            if rc < 0 {
                AppLogger.shared.log("PLAYER", "mpv 选项 \(name)=\(value) 被拒：\(errorString(rc))")
            }
        }
        let rc = runtime.initialize(handle)
        guard rc >= 0 else {
            runtime.terminateDestroy(handle)
            failOnMain("mpv_initialize 失败：\(errorString(rc))")
            return false
        }
        mpv = handle
        _ = runtime.requestLogMessages(handle, "warn")
        let box = MPVWakeupBox(engine: self, queue: mpvQueue)
        wakeupBox = box
        // 显式 @convention(c) 函数指针，经安全盒子转发，允许 deinit 异步销毁而不悬垂。
        runtime.setWakeupCallback(handle, mpvWakeupCallback,
                                  Unmanaged.passUnretained(box).toOpaque())
        // formatKind: 1 = FLAG, 2 = DOUBLE
        _ = runtime.observeProperty(handle, 1, "pause", 1)
        _ = runtime.observeProperty(handle, 2, "time-pos", 2)
        _ = runtime.observeProperty(handle, 3, "duration", 2)
        _ = runtime.observeProperty(handle, 4, "paused-for-cache", 1)
        _ = runtime.observeProperty(handle, 5, "eof-reached", 1)
        _ = runtime.observeProperty(handle, 6, "demuxer-cache-time", 2)
        _ = runtime.setPropertyDouble(handle, "speed", Double(rate))
        AppLogger.shared.log("PLAYER", "mpv 已初始化（gpu-next/moltenvk + videotoolbox + 低探针/Shader缓存）")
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

    private func errorString(_ code: Int32) -> String {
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
        var strVal: UnsafePointer<CChar>? = nil
        while api.pollEvent(mpv, &kind, &replyUserdata, &formatKind, &intVal, &doubleVal, &strVal) != 0 {
            handleEvent(kind: kind, replyUserdata: replyUserdata,
                        formatKind: formatKind, intVal: intVal,
                        doubleVal: doubleVal, strVal: strVal)
        }
    }

    private func handleEvent(kind: Int32, replyUserdata: UInt64,
                             formatKind: Int32, intVal: Int32,
                             doubleVal: Double, strVal: UnsafePointer<CChar>?) {
        switch kind {
        case 1: // PROPERTY_CHANGE
            guard formatKind != 0 else { return }
            switch replyUserdata {
            case 1: // pause
                let paused = intVal != 0
                DispatchQueue.main.async { [weak self] in
                    self?.isPaused = paused
                    self?.refreshState()
                }
            case 2: // time-pos（在 mpvQueue 侧先行节流，避免 60Hz 刷爆主线程）
                let time = doubleVal
                guard time.isFinite else { return }
                if lastDispatchedTime >= 0 && abs(time - lastDispatchedTime) < 0.25 { return }
                lastDispatchedTime = time
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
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
                let value = doubleVal
                DispatchQueue.main.async { [weak self] in
                    if value.isFinite, value > 0 { self?.duration = value }
                }
            case 4: // paused-for-cache
                let buffering = intVal != 0
                DispatchQueue.main.async { [weak self] in
                    self?.pausedForCache = buffering
                    self?.refreshState()
                }
            case 5: // eof-reached（keep-open 下 END_FILE 不触发，靠它报 ended）
                if intVal != 0 {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.isPlaying = false
                        self.isBuffering = false
                        self.state = .ended
                    }
                }
            case 6: // demuxer-cache-time（mpvQueue 侧节流，>=0.5s 才推主线程）
                let value = doubleVal
                guard value.isFinite else { return }
                if lastDispatchedCache >= 0 && abs(value - lastDispatchedCache) < 0.5 { return }
                lastDispatchedCache = value
                DispatchQueue.main.async { [weak self] in
                    self?.bufferedTime = max(value, 0)
                }
            default:
                break
            }
        case 2: // FILE_LOADED
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.fileLoaded = true
                self.errorMessage = nil
                if self.state == .loading { self.state = .ready }
                self.refreshState()
                self.refreshTracks()
                if let start = self.loadStartedAt {
                    let ms = Int(Date().timeIntervalSince(start) * 1000)
                    AppLogger.shared.log("PLAYER", "mpv file-loaded 耗时=\(ms)ms")
                }
            }
        case 3: // PLAYBACK_RESTART
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !self.firstFrameLogged, let start = self.loadStartedAt {
                    self.firstFrameLogged = true
                    let ms = Int(Date().timeIntervalSince(start) * 1000)
                    AppLogger.shared.log("PLAYER", "mpv 首帧(playback-restart) load→首帧=\(ms)ms")
                }
                self.refreshState()
            }
        case 4: // END_FILE
            switch intVal {
            case 1: // EOF
                DispatchQueue.main.async { [weak self] in
                    self?.isPlaying = false
                    self?.isBuffering = false
                    self?.state = .ended
                }
            case 2: // ERROR
                failOnMain("mpv 播放失败：\(errorString(formatKind))")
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

    /// 主线程：由 isPaused/pausedForCache/fileLoaded 派生展示状态。
    private func refreshState() {
        isBuffering = fileLoaded ? pausedForCache : (state == .loading)
        isPlaying = fileLoaded && !isPaused && !pausedForCache
        guard fileLoaded, errorMessage == nil else { return }
        if pausedForCache && wantsToPlay {
            state = .buffering
        } else if isPaused {
            state = .paused
        } else {
            state = .playing
        }
    }

    private func failOnMain(_ message: String) {
        AppLogger.shared.log("PLAYER", message)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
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
    override class var layerClass: AnyClass { MPVMetalLayer.self }
    var metalLayer: MPVMetalLayer { layer as! MPVMetalLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
        contentScaleFactor = UIScreen.main.scale
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? UIScreen.main.scale
        contentScaleFactor = scale
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale,
                                         height: bounds.height * scale)
    }
}

#else

/// mpv 播放引擎（占位，无 MM_MPV_ENGINE 时编译此分支）。
///
/// project.yml 的 MPV ENGINE 块被剥离（fetch-mpv 失败降级）时走这里：
/// `load` 记日志并置错误状态，不崩溃；UI 据此提示并可回退 AVPlayer。
/// 公开 API 与真实现完全一致，PlayerView 无需条件编译。
final class MPVPlayerEngine: ObservableObject, PlayerEngine {
    static func prewarmRuntimeAsync() {}
    static func runRuntimeSelfTest() -> (ok: Bool, loadMs: Double, detail: String)? { nil }

    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isBuffering = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var state: PlayerState = .idle
    @Published private(set) var rate: Float = 1.0
    @Published private(set) var bufferedTime: Double = 0
    @Published private(set) var tracks: [PlayerTrack] = []

    func load(result: PlayResult) {
        load(result: result, startAt: 0)
    }

    func load(result: PlayResult, startAt: Double) {
        let message = "mpv 播放器未集成到本构建（MPVKit 拉取失败降级），请切换 AVPlayer"
        AppLogger.shared.log("PLAYER", "MPVPlayerEngine 占位 load host=\(URL(string: result.url)?.host ?? "-")，置错误状态")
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
        currentTime = max(seconds, 0)
    }

    func setRate(_ newRate: Float) {
        rate = min(max(newRate, 0.25), 3.0)
    }

    func setAspect(_ mode: PlayerAspectMode) {}
    func refreshTracks() {}
    func selectTrack(_ track: PlayerTrack) {}
    func captureFrame(completion: @escaping (Data?) -> Void) { completion(nil) }
}

#endif
