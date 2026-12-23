import Combine
import Foundation
import UIKit

#if MM_FS_ENGINE
import Darwin

/// FSRuntime.framework 动态加载器：
/// 将 FSPlayer.framework（~21.5MB arm64 动态框架，FFmpeg 8.1.2 + Metal + VT 硬解）
/// 移出宿主冷启动链路；首次需要 FSPlayer 播片时按顺序 `dlopen(FSPlayer -> FSRuntime)` 并常驻进程。
final class FSRuntimeAPI {
    typealias EventCallback = @convention(c) (
        Int64,
        Int32,
        Int64,
        Double,
        Double,
        UnsafePointer<CChar>?,
        UnsafeMutableRawPointer?
    ) -> Void

    typealias VersionFn = @convention(c) () -> UnsafeMutablePointer<CChar>?
    typealias FreeBufferFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    typealias CreateAndLoadFn = @convention(c) (
        UnsafePointer<CChar>?,
        UnsafePointer<CChar>?,
        Double,
        Int32,
        Int32,
        Float,
        Int32,
        UnsafeMutableRawPointer?,
        EventCallback?,
        UnsafeMutableRawPointer?
    ) -> Int64
    /// v2 增加 flags（bit0=网盘多连接大缓冲档）；旧框架无此符号时回退 v1。
    typealias CreateAndLoadV2Fn = @convention(c) (
        UnsafePointer<CChar>?,
        UnsafePointer<CChar>?,
        Double,
        Int32,
        Int32,
        Float,
        Int32,
        UnsafeMutableRawPointer?,
        EventCallback?,
        UnsafeMutableRawPointer?,
        Int32
    ) -> Int64
    typealias AttachViewFn = @convention(c) (Int64, UnsafeMutableRawPointer?) -> Void
    typealias VoidHandleFn = @convention(c) (Int64) -> Void
    typealias SeekFn = @convention(c) (Int64, Double) -> Void
    typealias SetRateFn = @convention(c) (Int64, Float) -> Void
    typealias SetIntFn = @convention(c) (Int64, Int32) -> Void
    typealias BoolHandleFn = @convention(c) (Int64) -> Int32
    typealias SwitchHWDecFn = @convention(c) (Int64, Int32) -> Int32
    typealias GetTracksJsonFn = @convention(c) (Int64) -> UnsafeMutablePointer<CChar>?
    typealias SelectTrackFn = @convention(c) (Int64, Int32, Int32) -> Void
    typealias CaptureJpegFn = @convention(c) (Int64, UnsafeMutablePointer<Int32>?) -> UnsafeMutableRawPointer?

    let version: VersionFn
    let freeBuffer: FreeBufferFn
    let createAndLoad: CreateAndLoadFn
    let createAndLoadV2: CreateAndLoadV2Fn?
    let attachView: AttachViewFn
    let play: VoidHandleFn
    let pause: VoidHandleFn
    let seek: SeekFn
    let setRate: SetRateFn
    let setAspect: SetIntFn
    let switchHWDec: SwitchHWDecFn
    let getTracksJson: GetTracksJsonFn
    let selectTrack: SelectTrackFn
    let captureJpeg: CaptureJpegFn
    let pipSupported: BoolHandleFn
    let pipActive: BoolHandleFn
    let pipPrepare: BoolHandleFn
    let pipStart: BoolHandleFn
    let pipStop: VoidHandleFn
    let destroy: VoidHandleFn

    private static let lock = NSLock()
    private static var cached: FSRuntimeAPI?
    private static var lastError: String?

    static var isLoaded: Bool {
        lock.withLock { cached != nil }
    }

    static var loadError: String? {
        lock.withLock { lastError }
    }

    static func load() -> FSRuntimeAPI? {
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let start = CFAbsoluteTimeGetCurrent()
        // 优先 Bundle.main.privateFrameworksURL（兼容 LiveContainer 路径重映射），再回退 bundleURL/Frameworks。
        var fwDirs: [URL] = []
        if let privateFW = Bundle.main.privateFrameworksURL {
            fwDirs.append(privateFW)
        }
        let bundleFW = Bundle.main.bundleURL.appendingPathComponent("Frameworks")
        if !fwDirs.contains(where: { $0.path == bundleFW.path }) {
            fwDirs.append(bundleFW)
        }

        // 先显式按绝对路径加载 FSPlayer.framework，再加载 FSRuntime.framework，
        // 避免 LiveContainer 环境下依赖 @executable_path/Frameworks 赌博。
        var depLoaded = false
        var depErr = ""
        let fsCandidates = fwDirs.map { $0.appendingPathComponent("FSPlayer.framework/FSPlayer").path }
            + ["@rpath/FSPlayer.framework/FSPlayer"]
        for path in fsCandidates {
            if dlopen(path, RTLD_NOW | RTLD_GLOBAL) != nil {
                depLoaded = true
                break
            }
            if let cErr = dlerror() {
                depErr = String(cString: cErr)
            }
        }
        guard depLoaded else {
            let message = "FSPlayer.framework 加载失败：\(depErr)"
            lock.withLock { lastError = message }
            AppLogger.shared.log("PLAYER", message)
            return nil
        }

        let rtCandidates = fwDirs.map { $0.appendingPathComponent("FSRuntime.framework/FSRuntime").path }
            + ["@rpath/FSRuntime.framework/FSRuntime"]
        var handle: UnsafeMutableRawPointer?
        var errMsg = ""
        for path in rtCandidates {
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                handle = h
                break
            }
            if let cErr = dlerror() {
                errMsg = String(cString: cErr)
            }
        }
        guard let handle else {
            let message = "FSRuntime.framework 加载失败：\(errMsg)"
            lock.withLock { lastError = message }
            AppLogger.shared.log("PLAYER", message)
            return nil
        }

        func sym<T>(_ name: String) -> T? {
            guard let ptr = dlsym(handle, name) else { return nil }
            return unsafeBitCast(ptr, to: T.self)
        }

        guard let version: VersionFn = sym("mm_fs_version"),
              let freeBuffer: FreeBufferFn = sym("mm_fs_free_buffer"),
              let createAndLoad: CreateAndLoadFn = sym("mm_fs_create_and_load"),
              let attachView: AttachViewFn = sym("mm_fs_attach_view"),
              let play: VoidHandleFn = sym("mm_fs_play"),
              let pause: VoidHandleFn = sym("mm_fs_pause"),
              let seek: SeekFn = sym("mm_fs_seek"),
              let setRate: SetRateFn = sym("mm_fs_set_rate"),
              let setAspect: SetIntFn = sym("mm_fs_set_aspect"),
              let switchHWDec: SwitchHWDecFn = sym("mm_fs_switch_hwdec"),
              let getTracksJson: GetTracksJsonFn = sym("mm_fs_get_tracks_json"),
              let selectTrack: SelectTrackFn = sym("mm_fs_select_track"),
              let captureJpeg: CaptureJpegFn = sym("mm_fs_capture_jpeg"),
              let pipSupported: BoolHandleFn = sym("mm_fs_pip_supported"),
              let pipActive: BoolHandleFn = sym("mm_fs_pip_active"),
              let pipPrepare: BoolHandleFn = sym("mm_fs_pip_prepare"),
              let pipStart: BoolHandleFn = sym("mm_fs_pip_start"),
              let pipStop: VoidHandleFn = sym("mm_fs_pip_stop"),
              let destroy: VoidHandleFn = sym("mm_fs_destroy")
        else {
            let message = "FSRuntime.framework 符号缺失"
            lock.withLock { lastError = message }
            AppLogger.shared.log("PLAYER", message)
            return nil
        }

        let createAndLoadV2: CreateAndLoadV2Fn? = sym("mm_fs_create_and_load_v2")
        let api = FSRuntimeAPI(
            version: version,
            freeBuffer: freeBuffer,
            createAndLoad: createAndLoad,
            createAndLoadV2: createAndLoadV2,
            attachView: attachView,
            play: play,
            pause: pause,
            seek: seek,
            setRate: setRate,
            setAspect: setAspect,
            switchHWDec: switchHWDec,
            getTracksJson: getTracksJson,
            selectTrack: selectTrack,
            captureJpeg: captureJpeg,
            pipSupported: pipSupported,
            pipActive: pipActive,
            pipPrepare: pipPrepare,
            pipStart: pipStart,
            pipStop: pipStop,
            destroy: destroy
        )
        let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        AppLogger.shared.log("PLAYER", "FSRuntime.framework（含 FSPlayer）按需 dlopen 就绪 耗时=\(ms)ms")
        return lock.withLock {
            if let existing = cached { return existing }
            cached = api
            lastError = nil
            return api
        }
    }

    func versionString() -> String {
        guard let ptr = version() else { return "FSPlayer" }
        defer { freeBuffer(ptr) }
        return String(cString: ptr)
    }

    private init(
        version: @escaping VersionFn,
        freeBuffer: @escaping FreeBufferFn,
        createAndLoad: @escaping CreateAndLoadFn,
        createAndLoadV2: CreateAndLoadV2Fn?,
        attachView: @escaping AttachViewFn,
        play: @escaping VoidHandleFn,
        pause: @escaping VoidHandleFn,
        seek: @escaping SeekFn,
        setRate: @escaping SetRateFn,
        setAspect: @escaping SetIntFn,
        switchHWDec: @escaping SwitchHWDecFn,
        getTracksJson: @escaping GetTracksJsonFn,
        selectTrack: @escaping SelectTrackFn,
        captureJpeg: @escaping CaptureJpegFn,
        pipSupported: @escaping BoolHandleFn,
        pipActive: @escaping BoolHandleFn,
        pipPrepare: @escaping BoolHandleFn,
        pipStart: @escaping BoolHandleFn,
        pipStop: @escaping VoidHandleFn,
        destroy: @escaping VoidHandleFn
    ) {
        self.version = version
        self.freeBuffer = freeBuffer
        self.createAndLoad = createAndLoad
        self.createAndLoadV2 = createAndLoadV2
        self.attachView = attachView
        self.play = play
        self.pause = pause
        self.seek = seek
        self.setRate = setRate
        self.setAspect = setAspect
        self.switchHWDec = switchHWDec
        self.getTracksJson = getTracksJson
        self.selectTrack = selectTrack
        self.captureJpeg = captureJpeg
        self.pipSupported = pipSupported
        self.pipActive = pipActive
        self.pipPrepare = pipPrepare
        self.pipStart = pipStart
        self.pipStop = pipStop
        self.destroy = destroy
    }
}

/// FSPlayer 渲染宿主容器：追踪窗口挂载与有效几何，与 MPVMetalView 同口径上报表面就绪。
final class FSContainerView: UIView {
    var onSurfaceReadyChange: ((Bool) -> Void)?
    private var lastReportedReady: Bool?

    /// 渲染表面不吃安全区：横屏灵动岛侧内缩会让 FSMetalView
    /// 内部 viewport 额外 pillarbox，与 AV/mpv 全屏铺满不一致。
    override var safeAreaInsets: UIEdgeInsets { .zero }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        refreshSurfaceReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for sub in subviews {
            if sub.frame != bounds {
                sub.frame = bounds
            }
        }
        refreshSurfaceReady()
    }

    func refreshSurfaceReady() {
        let ready = window != nil && bounds.width > 1 && bounds.height > 1
        if ready != lastReportedReady {
            lastReportedReady = ready
            onSurfaceReadyChange?(ready)
        }
    }
}

private final class FSEventBox {
    weak var engine: FSPlayerEngine?
    init(engine: FSPlayerEngine) { self.engine = engine }
}

private let fsEventTrampoline: FSRuntimeAPI.EventCallback = { handleId, eventKind, intVal, d1, d2, cStr, userdata in
    guard let userdata else { return }
    let box = Unmanaged<FSEventBox>.fromOpaque(userdata).takeUnretainedValue()
    let text = cStr.map { String(cString: $0) }
    DispatchQueue.main.async {
        box.engine?.handleBridgeEvent(
            handleId: handleId,
            eventKind: eventKind,
            intVal: intVal,
            d1: d1,
            d2: d2,
            text: text
        )
    }
}

/// FSPlayer 播放引擎（真实现：FSPlayer 1.1.5 LGPL，FFmpeg 8.1.2 + Metal 零拷贝 + VideoToolbox 硬解 + 原生 PiP）。
final class FSPlayerEngine: ObservableObject, PlayerEngine {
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
    private(set) var downloadSpeed: Double {
        get { timeline.downloadSpeed }
        set { timeline.updateDownloadSpeed(newValue) }
    }
    @Published private(set) var tracks: [PlayerTrack] = []
    @Published private(set) var videoSize: CGSize = .zero
    @Published private(set) var streamInfo = VideoStreamInfo()
    @Published private(set) var hasFirstFrame = false
    @Published private(set) var hasPlaybackRestarted = false
    @Published private(set) var isSurfaceReady = false
    @Published private(set) var activeDecodeMode: String = ""
    @Published private(set) var isPictureInPictureActive = false

    private(set) var loadedURL: String?
    private(set) var wantsToPlay = false
    var hasFileLoaded: Bool { prepared }
    var onPictureInPictureStateChange: ((Bool) -> Void)?

    let containerView = FSContainerView()

    private var api: FSRuntimeAPI?
    private var handleId: Int64 = 0
    private var eventBox: FSEventBox?
    private var prepared = false
    private var firstFrameReceived = false
    private var currentAspect: PlayerAspectMode = .fit
    private var loadStartedAt: Date?
    private var seekHoldTarget: Double?
    private var seekHoldDeadline: Date?
    private var hlsProxySessionId: String?
    private var cloudProxyActive = false

    var secondsSinceLoad: TimeInterval {
        loadStartedAt.map { Date().timeIntervalSince($0) } ?? 0
    }

    static var isRuntimeLoaded: Bool {
        FSRuntimeAPI.isLoaded
    }

    static func runRuntimeSelfTest() -> (ok: Bool, loadMs: Double, detail: String)? {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let runtime = FSRuntimeAPI.load() else {
            return (false, 0, FSRuntimeAPI.loadError ?? "load failed")
        }
        let loadMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let ver = runtime.versionString()
        guard ver.contains("FSPlayer") else {
            return (false, loadMs, "unexpected version: \(ver)")
        }
        return (true, loadMs, ver)
    }

    init() {
        containerView.onSurfaceReadyChange = { [weak self] ready in
            guard let self else { return }
            self.isSurfaceReady = ready
            self.hasFirstFrame = ready && self.firstFrameReceived
            if ready, let api = self.api, self.handleId != 0 {
                let ptr = Unmanaged.passUnretained(self.containerView).toOpaque()
                api.attachView(self.handleId, ptr)
            }
        }
    }

    deinit {
        PlaybackProxy.cancel(hlsProxySessionId)
        hlsProxySessionId = nil
        if let api, handleId != 0 {
            api.destroy(handleId)
        }
    }

    func load(result: PlayResult) {
        load(result: result, startAt: 0)
    }

    func load(result: PlayResult, startAt: Double) {
        PlayerAudioSession.activateIfNeeded()
        teardownCurrentHandle()

        loadedURL = result.url
        loadStartedAt = Date()
        prepared = false
        firstFrameReceived = false
        hasFirstFrame = false
        hasPlaybackRestarted = false
        isPlaying = false
        isBuffering = true
        errorMessage = nil
        duration = 0
        currentTime = max(startAt, 0)
        bufferedTime = 0
        downloadSpeed = 0
        tracks = []
        videoSize = .zero
        streamInfo = VideoStreamInfo()
        activeDecodeMode = ""
        isPictureInPictureActive = false
        seekHoldTarget = nil
        seekHoldDeadline = nil
        state = .loading

        guard let runtime = FSRuntimeAPI.load() else {
            PlaybackProxy.cancel(hlsProxySessionId)
            hlsProxySessionId = nil
            cloudProxyActive = false
            let msg = FSRuntimeAPI.loadError ?? "FSPlayer 运行时未加载"
            errorMessage = msg
            isBuffering = false
            state = .failed(msg)
            return
        }
        self.api = runtime

        let box = FSEventBox(engine: self)
        self.eventBox = box
        let userdata = Unmanaged.passUnretained(box).toOpaque()
        let containerPtr = Unmanaged.passUnretained(containerView).toOpaque()
        let hwEnabled: Int32 = AppStore.shared.settings.mpvHardwareDecode ? 1 : 0
        let previousSessionId = hlsProxySessionId
        let proxied = PlaybackProxy.prepare(for: result, startAt: startAt)
        if previousSessionId != proxied.sessionId {
            PlaybackProxy.cancel(previousSessionId)
        }
        hlsProxySessionId = proxied.sessionId
        cloudProxyActive = proxied.isCloud
        let effectiveURL = proxied.urlString
        let effectiveHeaders = proxied.sessionId != nil ? [:] : result.headers
        let headersJson: String? = {
            guard !effectiveHeaders.isEmpty,
                  let data = try? JSONSerialization.data(withJSONObject: effectiveHeaders),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return text
        }()

        // 网盘多连接会话走 v2 大缓冲档（packet 队列放大吃满流入）；
        // 旧框架无 v2 符号时回退 v1 默认档，行为不回退。
        let cloudFlag: Int32 = cloudProxyActive ? 1 : 0
        // 闭包捕获前取本地值（withCString 闭包内引用 self 属性
        // 需显式 self，且此处本就应以 load 时刻状态为准）。
        let autoplayFlag: Int32 = wantsToPlay ? 1 : 0
        let loadRate = rate
        let loadAspect = aspectCode(currentAspect)
        let newId: Int64 = effectiveURL.withCString { urlC in
            let create: (UnsafePointer<CChar>?) -> Int64 = { hdrC in
                if let createV2 = runtime.createAndLoadV2 {
                    return createV2(
                        urlC, hdrC, max(startAt, 0), hwEnabled,
                        autoplayFlag, loadRate, loadAspect,
                        containerPtr, fsEventTrampoline, userdata, cloudFlag)
                }
                return runtime.createAndLoad(
                    urlC, hdrC, max(startAt, 0), hwEnabled,
                    autoplayFlag, loadRate, loadAspect,
                    containerPtr, fsEventTrampoline, userdata)
            }
            if let headersJson {
                return headersJson.withCString { create($0) }
            }
            return create(nil)
        }
        guard newId != 0 else {
            PlaybackProxy.cancel(hlsProxySessionId)
            hlsProxySessionId = nil
            cloudProxyActive = false
            let msg = "FSPlayer 初始化失败"
            errorMessage = msg
            isBuffering = false
            state = .failed(msg)
            return
        }
        handleId = newId
        AppLogger.shared.log("PLAYER", "FSPlayer load startAt=\(Int(startAt))s hw=\(hwEnabled) proxy=\(proxied.sessionId != nil) cloud=\(proxied.isCloud) host=\(URL(string: result.url)?.host ?? "local")")
    }

    func play() {
        wantsToPlay = true
        guard let api, handleId != 0 else { return }
        api.play(handleId)
    }

    func pause() {
        wantsToPlay = false
        isPlaying = false
        if state == .playing || state == .buffering {
            state = .paused
        }
        guard let api, handleId != 0 else { return }
        api.pause(handleId)
    }

    func stop() {
        wantsToPlay = false
        PlaybackProxy.cancel(hlsProxySessionId)
        hlsProxySessionId = nil
        cloudProxyActive = false
        teardownCurrentHandle()
        loadedURL = nil
        loadStartedAt = nil
        prepared = false
        firstFrameReceived = false
        hasFirstFrame = false
        hasPlaybackRestarted = false
        isPlaying = false
        isBuffering = false
        errorMessage = nil
        duration = 0
        currentTime = 0
        bufferedTime = 0
        downloadSpeed = 0
        tracks = []
        videoSize = .zero
        streamInfo = VideoStreamInfo()
        activeDecodeMode = ""
        isPictureInPictureActive = false
        seekHoldTarget = nil
        seekHoldDeadline = nil
        state = .idle
    }

    func seek(to seconds: Double) {
        let target = max(seconds, 0)
        seekHoldTarget = target
        seekHoldDeadline = Date().addingTimeInterval(2.5)
        currentTime = target
        guard let api, handleId != 0 else { return }
        api.seek(handleId, target)
    }

    func setRate(_ newRate: Float) {
        let clamped = max(0.25, min(newRate, 3.0))
        rate = clamped
        guard let api, handleId != 0 else { return }
        api.setRate(handleId, clamped)
    }

    func setAspect(_ mode: PlayerAspectMode) {
        currentAspect = mode
        guard let api, handleId != 0 else { return }
        api.setAspect(handleId, aspectCode(mode))
    }

    func setHardwareDecode(enabled: Bool) {
        guard let api, handleId != 0 else { return }
        let ok = api.switchHWDec(handleId, enabled ? 1 : 0) != 0
        if ok {
            activeDecodeMode = enabled ? "VT硬解" : "软解"
        }
    }

    func refreshTracks() {
        guard let api, handleId != 0,
              let ptr = api.getTracksJson(handleId) else {
            tracks = []
            return
        }
        defer { api.freeBuffer(ptr) }
        guard let data = String(cString: ptr).data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            tracks = []
            return
        }
        var parsed: [PlayerTrack] = raw.compactMap { item in
            guard let id = item["id"] as? String,
                  let kindStr = item["kind"] as? String,
                  let title = item["title"] as? String else { return nil }
            let kind: PlayerTrack.Kind = (kindStr == "audio") ? .audio : .subtitle
            let selected = (item["selected"] as? Bool) ?? false
            return PlayerTrack(id: id, kind: kind, title: title, selected: selected)
        }
        if parsed.contains(where: { $0.kind == .subtitle }) {
            let anySubSelected = parsed.contains(where: { $0.kind == .subtitle && $0.selected })
            parsed.append(PlayerTrack(id: "sub_off", kind: .subtitle, title: "关闭字幕", selected: !anySubSelected))
        }
        tracks = parsed
    }

    func selectTrack(_ track: PlayerTrack) {
        guard let api, handleId != 0 else { return }
        if track.id == "sub_off" {
            api.selectTrack(handleId, -1, 1)
        } else if let idx = Int32(track.id) {
            api.selectTrack(handleId, idx, 0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.refreshTracks()
        }
    }

    func captureFrame(completion: @escaping (Data?) -> Void) {
        guard let api, handleId != 0 else {
            completion(nil)
            return
        }
        var len: Int32 = 0
        guard let buf = api.captureJpeg(handleId, &len), len > 0 else {
            completion(nil)
            return
        }
        let data = Data(bytes: buf, count: Int(len))
        api.freeBuffer(buf)
        completion(data)
    }

    var isPictureInPictureSupported: Bool {
        guard let api, handleId != 0 else { return false }
        return api.pipSupported(handleId) != 0
    }

    @discardableResult
    func togglePictureInPicture() -> Bool {
        guard let api, handleId != 0 else { return false }
        if api.pipActive(handleId) != 0 {
            api.pipStop(handleId)
            return true
        }
        guard api.pipSupported(handleId) != 0 else { return false }
        return api.pipStart(handleId) != 0
    }

    // MARK: - 桥接事件处理（主线程）

    fileprivate func handleBridgeEvent(
        handleId eventHandleId: Int64,
        eventKind: Int32,
        intVal: Int64,
        d1: Double,
        d2: Double,
        text: String?
    ) {
        guard eventHandleId == handleId, handleId != 0 else { return }
        switch eventKind {
        case 1: // PREPARED
            prepared = true
            if d1 > 0 { duration = d1 }
            updateDecodeLabel(raw: text)
            let prepMs = loadStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
            AppLogger.shared.log("PLAYER", "FSPlayer PREPARED 耗时=\(prepMs)ms dur=\(Int(duration))s dec=\(activeDecodeMode)(raw=\(text ?? "")) wantsPlay=\(wantsToPlay)")
            if state == .loading {
                state = wantsToPlay ? .playing : .ready
            }
            // 切引擎竞态修复：load 时 wantsToPlay 多为 false（createAndLoad
            // autoplay=0），紧随的 play() 在 PREPARED 前发出可能被运行时
            // 丢弃；模拟器 prepare 快常赢竞态，真机慢则永不出首帧直至
            // 看门狗超时。PREPARED 时按播放意图补发 play。
            if wantsToPlay, let api {
                api.play(handleId)
                AppLogger.shared.log("PLAYER", "FSPlayer PREPARED 补发 play（防切引擎起播丢失）")
            }
            refreshTracks()
        case 2: // FIRST_VIDEO_FRAME
            firstFrameReceived = true
            hasPlaybackRestarted = true
            if d2 > 0 { duration = d2 }
            updateDecodeLabel(raw: text)
            isBuffering = false
            isPlaying = wantsToPlay
            state = wantsToPlay ? .playing : .paused
            containerView.refreshSurfaceReady()
            hasFirstFrame = isSurfaceReady
            let wallMs = loadStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
            let fpsStr = intVal > 0 ? String(format: "%.2f", Double(intVal) / 100.0) : "?"
            AppLogger.shared.log("PLAYER", "FSPlayer 首帧出画 wall=\(wallMs)ms ffLatency=\(Int(d1))ms fps=\(fpsStr) dec=\(activeDecodeMode)(raw=\(text ?? ""))")
            // 首帧就绪后按官方建议预备 PiP 控制器（支持后台自动画中画）
            if let api {
                _ = api.pipPrepare(handleId)
            }
        case 3: // PLAYBACK_STATE
            switch intVal {
            case 1:
                isPlaying = true
                isBuffering = false
                state = .playing
            case 2:
                isPlaying = false
                if state != .ended && errorMessage == nil { state = .paused }
            case 0:
                isPlaying = false
            default:
                break
            }
        case 4: // LOAD_STATE (1=playable, 2=playthroughOK, 4=stalled)
            let stalled = (intVal & 4) != 0
            let playable = (intVal & 1) != 0 || (intVal & 2) != 0
            if stalled {
                isBuffering = true
                if wantsToPlay && firstFrameReceived { state = .buffering }
            } else if playable {
                isBuffering = false
                if wantsToPlay && firstFrameReceived {
                    isPlaying = true
                    state = .playing
                }
            }
        case 5: // TIME_TICK
            if !firstFrameReceived && d1 <= 0.1 && currentTime > 1 {
                // 首帧出画前内核上报 0s，保留 load(startAt:) 传入的续播点，避免兜底切换丢失进度。
            } else if let target = seekHoldTarget, let deadline = seekHoldDeadline {
                if abs(d1 - target) <= 1.2 || Date() >= deadline {
                    seekHoldTarget = nil
                    seekHoldDeadline = nil
                    currentTime = d1
                }
            } else {
                currentTime = d1
            }
            if d2 > 0 { bufferedTime = d2 }
            // 口径统一：网盘会话显示代理上游流入（网盘加速），
            // FS currentDownloadSpeed 是 demux 读速，受解码消费
            // pace 限住，旧浮层 1.7MB/s 即此口径而非流入。
            let proxyRate = cloudProxyActive
                ? PlaybackProxy.cloudThroughput(sessionId: hlsProxySessionId) : nil
            let resolved = PlaybackProxy.resolveSpeed(
                proxyRate: proxyRate, engineRate: Double(max(intVal, 0)))
            timeline.updateDownloadSpeed(resolved.rate, label: resolved.label)
        case 6: // NATURAL_SIZE
            if d1 > 0 && d2 > 0 {
                videoSize = CGSize(width: d1, height: d2)
                let w = Int(d1.rounded()), h = Int(d2.rounded())
                if streamInfo.width != w || streamInfo.height != h {
                    var next = streamInfo
                    next.width = w
                    next.height = h
                    streamInfo = next
                }
            }
        case 7: // FINISHED
            isPlaying = false
            isBuffering = false
            if intVal == 0 {
                wantsToPlay = false
                state = .ended
            } else if intVal == 1 {
                let msg = text ?? "FSPlayer 播放失败"
                errorMessage = msg
                state = .failed(msg)
                AppLogger.shared.log("PLAYER", msg)
            }
        case 8: // PIP_STATE
            let active = (intVal != 0)
            isPictureInPictureActive = active
            onPictureInPictureStateChange?(active)
            if let text, !text.isEmpty {
                AppLogger.shared.log("PLAYER", "FSPlayer PiP 状态异常：\(text)")
            }
        case 9: // SEEK_COMPLETE
            if intVal == 0 {
                seekHoldTarget = nil
                seekHoldDeadline = nil
            }
        case 10: // STREAM_INFO
            if let text, let data = text.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let w = (dict["w"] as? NSNumber)?.intValue ?? 0
                let h = (dict["h"] as? NSNumber)?.intValue ?? 0
                let fps = (dict["fps"] as? NSNumber)?.doubleValue ?? 0
                let vcodec = dict["vcodec"] as? String
                let acodec = dict["acodec"] as? String
                let profile = dict["profile"] as? String
                let transfer = dict["transfer"] as? String
                let primaries = dict["primaries"] as? String
                let pixfmt = dict["pixfmt"] as? String
                let bpc = (dict["bpc"] as? NSNumber)?.intValue ?? 0
                let isHDR = (dict["isHDR"] as? NSNumber)?.boolValue ?? false
                var next = streamInfo
                if w > 0, h > 0 {
                    next.width = w
                    next.height = h
                    if videoSize == .zero { videoSize = CGSize(width: w, height: h) }
                }
                if fps > 0 { next.fps = fps }
                let normV = VideoStreamInfo.normalizeVideoCodec(vcodec)
                if !normV.isEmpty { next.videoCodec = normV }
                let normA = VideoStreamInfo.normalizeAudioCodec(acodec)
                if !normA.isEmpty { next.audioCodec = normA }
                let inferredBit = VideoStreamInfo.inferBitDepth(
                    pixelFormat: pixfmt, profile: profile, bitsPerComponent: bpc
                )
                if inferredBit > 0 { next.bitDepth = inferredBit }
                let dr = VideoStreamInfo.classifyDynamicRange(
                    transfer: transfer,
                    primaries: primaries,
                    codec: vcodec,
                    profile: profile,
                    isHDRHint: isHDR
                )
                if dr != .sdr || next.dynamicRange == .sdr {
                    next.dynamicRange = dr
                }
                if streamInfo != next {
                    streamInfo = next
                }
            }
        default:
            break
        }
    }

    private func updateDecodeLabel(raw: String?) {
        #if targetEnvironment(simulator)
        let isSim = true
        #else
        let isSim = false
        #endif
        activeDecodeMode = Self.decodeModeLabel(
            vdecoder: raw,
            isSimulator: isSim,
            hardwareDecodePreferred: AppStore.shared.settings.mpvHardwareDecode
        )
    }

    private func aspectCode(_ mode: PlayerAspectMode) -> Int32 {
        switch mode {
        case .fit: return 0
        case .fill: return 1
        case .stretch: return 2
        case .ratio16x9: return 3
        case .ratio4x3: return 4
        }
    }

    private func teardownCurrentHandle() {
        if let api, handleId != 0 {
            let oldId = handleId
            handleId = 0
            api.destroy(oldId)
        }
        eventBox = nil
    }
}

#else

/// 无 FSPlayer 构建时的占位引擎（允许脚本剥离 FS ENGINE 块独立降级）。
final class FSPlayerEngine: ObservableObject, PlayerEngine {
    let timeline = PlaybackTimeline()
    @Published private(set) var isPlaying = false
    var currentTime: Double { timeline.currentTime }
    @Published private(set) var duration: Double = 0
    @Published private(set) var isBuffering = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var state: PlayerState = .idle
    @Published private(set) var rate: Float = 1.0
    var bufferedTime: Double { timeline.bufferedTime }
    var downloadSpeed: Double { timeline.downloadSpeed }
    @Published private(set) var tracks: [PlayerTrack] = []
    @Published private(set) var videoSize: CGSize = .zero
    @Published private(set) var streamInfo = VideoStreamInfo()
    @Published private(set) var hasFirstFrame = false
    @Published private(set) var hasPlaybackRestarted = false
    @Published private(set) var isSurfaceReady = false
    @Published private(set) var activeDecodeMode: String = ""
    @Published private(set) var isPictureInPictureActive = false
    private(set) var loadedURL: String?
    private(set) var wantsToPlay = false
    var hasFileLoaded: Bool { false }
    var secondsSinceLoad: TimeInterval { 0 }
    var isPictureInPictureSupported: Bool { false }
    var onPictureInPictureStateChange: ((Bool) -> Void)?

    static var isRuntimeLoaded: Bool { false }
    static func runRuntimeSelfTest() -> (ok: Bool, loadMs: Double, detail: String)? { nil }

    func load(result: PlayResult) { load(result: result, startAt: 0) }
    func load(result: PlayResult, startAt: Double) {
        let msg = "当前构建未包含 FSPlayer 引擎"
        errorMessage = msg
        state = .failed(msg)
    }
    func play() {}
    func pause() {}
    func stop() { state = .idle; errorMessage = nil }
    func seek(to seconds: Double) {}
    func setRate(_ newRate: Float) { rate = newRate }
    func setAspect(_ mode: PlayerAspectMode) {}
    func setHardwareDecode(enabled: Bool) {}
    func refreshTracks() {}
    func selectTrack(_ track: PlayerTrack) {}
    func captureFrame(completion: @escaping (Data?) -> Void) { completion(nil) }
    @discardableResult func togglePictureInPicture() -> Bool { false }
}

#endif

extension FSPlayerEngine {
    /// 将 FSPlayer `monitor.vdecoder` 真实值（硬解为 `avcodec-hw x.y.z`，软解为 `avcodec x.y.z`）映射为解码模式标签。
    static func decodeModeLabel(vdecoder: String?,
                                isSimulator: Bool,
                                hardwareDecodePreferred: Bool) -> String {
        if isSimulator { return "软解" }
        let lower = (vdecoder ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if lower.contains("-hw") || lower.contains("videotoolbox") {
            return "VT硬解"
        }
        if !lower.isEmpty && lower != "n/a" {
            return "软解"
        }
        return hardwareDecodePreferred ? "VT硬解" : "软解"
    }
}
