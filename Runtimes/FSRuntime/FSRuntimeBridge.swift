import AVFoundation
import Foundation
import FSPlayer
import UIKit

// MARK: - FSRuntime 动态插件 C ABI 桥接层
//
// 编译进独立动态框架 FSRuntime.framework（链接 Vendor/FSPlayer.xcframework）。
// 宿主仅 embed 不 link，冷启动零映射、零静态构造器；
// 首次切换到 FSPlayer 播片时由 FSPlayerEngine 按需 dlopen(FSPlayer -> FSRuntime)。
// 所有函数以 @_cdecl("mm_fs_*") 导出为平坦 C ABI，避免宿主侧暴露 FSPlayer 头文件或 Swift ABI 依赖。

public typealias MMFSEventCallback = @convention(c) (
    Int64,                          // handleId
    Int32,                          // eventKind
    Int64,                          // intVal
    Double,                         // doubleVal1
    Double,                         // doubleVal2
    UnsafePointer<CChar>?,          // text (仅本次回调同步有效)
    UnsafeMutableRawPointer?        // userdata
) -> Void

/// eventKind 约定：
/// - 1: PREPARED (double1=durationSec, intVal=isHardware?1:0, text=vdecoder)
/// - 2: FIRST_VIDEO_FRAME (double1=firstFrameLatencyMs, double2=durationSec, text=vdecoder)
/// - 3: PLAYBACK_STATE (intVal: 0=stopped 1=playing 2=paused 3=interrupted 4=seeking)
/// - 4: LOAD_STATE (intVal: FSPlayerLoadState bitmask)
/// - 5: TIME_TICK (double1=currentTimeSec, double2=playableDurationSec, intVal=downloadSpeedBps)
/// - 6: NATURAL_SIZE (double1=width, double2=height)
/// - 7: FINISHED (intVal: 0=ended 1=error 2=userExited, text=detail)
/// - 8: PIP_STATE (intVal: 1=active 0=inactive, text=errorMsg?)
/// - 9: SEEK_COMPLETE (intVal=errCode, double1=targetSec)
/// - 10: STREAM_INFO (text=JSON: w/h/fps/vcodec/acodec/profile/transfer/primaries/pixfmt/isHDR)
private final class FSInstanceBox: NSObject, FSVideoRenderingDelegate {
    let id: Int64
    let player: FSPlayer
    let callback: MMFSEventCallback?
    let userdata: UnsafeMutableRawPointer?
    var wantsPlay: Bool
    private var tokens: [NSObjectProtocol] = []
    private var destroyed = false
    private let colorLock = NSLock()
    private var sampledFrameColor = false
    private var frameTransfer: String = ""
    private var framePrimaries: String = ""
    private var framePixFmt: String = ""
    private var frameBitDepth: Int = 0
    private var ownsDisplayDelegate = false

    init(id: Int64,
         player: FSPlayer,
         wantsPlay: Bool,
         callback: MMFSEventCallback?,
         userdata: UnsafeMutableRawPointer?) {
        self.id = id
        self.player = player
        self.wantsPlay = wantsPlay
        self.callback = callback
        self.userdata = userdata
        super.init()
        if let renderer = player.view as? any FSVideoRenderingProtocol, renderer.displayDelegate == nil {
            renderer.displayDelegate = self
            ownsDisplayDelegate = true
        }
        installObservers()
    }

    private func emitStreamInfo() {
        guard !destroyed else { return }
        let monitor = player.monitor
        let vmeta = (monitor.videoMeta as? [String: Any]) ?? [:]
        let ameta = (monitor.audioMeta as? [String: Any]) ?? [:]
        let natSize = player.naturalSize
        let w = natSize.width > 0 ? Int(natSize.width.rounded()) : Int(monitor.width)
        let h = natSize.height > 0 ? Int(natSize.height.rounded()) : Int(monitor.height)
        let fps = player.fpsInMeta > 0 ? Double(player.fpsInMeta) : Double(monitor.fps)
        let vcodec = (vmeta[FS_KEY_CODEC_NAME] as? String) ?? monitor.vcodec ?? ""
        let acodec = (ameta[FS_KEY_CODEC_NAME] as? String) ?? monitor.acodec ?? ""
        let profile = (vmeta[FS_KEY_CODEC_PROFILE] as? String) ?? ""
        var isHDR = false
        if player.view.responds(to: Selector(("hdrContent"))),
           let val = player.view.value(forKey: "hdrContent") as? NSNumber {
            isHDR = val.boolValue
        }
        let (tr, pr, pf, bpc): (String, String, String, Int) = colorLock.withLock {
            (frameTransfer, framePrimaries, framePixFmt, frameBitDepth)
        }
        let payload: [String: Any] = [
            "w": w,
            "h": h,
            "fps": fps,
            "vcodec": vcodec,
            "acodec": acodec,
            "profile": profile,
            "transfer": tr,
            "primaries": pr,
            "pixfmt": pf,
            "bpc": bpc,
            "isHDR": isHDR,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        emit(10, text: json)
    }

    func videoRenderingWillDisplay(_ renderer: any FSVideoRenderingProtocol, videoFrame: CVPixelBuffer) -> CVPixelBuffer? {
        let alreadySampled = colorLock.withLock { () -> Bool in
            if sampledFrameColor { return true }
            sampledFrameColor = true
            return false
        }
        guard !alreadySampled else { return videoFrame }
        let tr = (CVBufferCopyAttachment(videoFrame, kCVImageBufferTransferFunctionKey, nil) as? String) ?? ""
        let pr = (CVBufferCopyAttachment(videoFrame, kCVImageBufferColorPrimariesKey, nil) as? String) ?? ""
        let fmt = CVPixelBufferGetPixelFormatType(videoFrame)
        let fmtStr = String(bytes: [
            UInt8((fmt >> 24) & 0xff),
            UInt8((fmt >> 16) & 0xff),
            UInt8((fmt >> 8) & 0xff),
            UInt8(fmt & 0xff),
        ], encoding: .ascii) ?? ""
        let is10BitFmt = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || fmt == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange
        colorLock.withLock {
            frameTransfer = tr
            framePrimaries = pr
            framePixFmt = fmtStr
            frameBitDepth = is10BitFmt ? 10 : 8
        }
        DispatchQueue.main.async { [weak self] in
            self?.emitStreamInfo()
        }
        return videoFrame
    }

    private func emit(_ kind: Int32,
                      intVal: Int64 = 0,
                      d1: Double = 0,
                      d2: Double = 0,
                      text: String? = nil) {
        guard !destroyed, let cb = callback else { return }
        if let text {
            text.withCString { cStr in
                cb(id, kind, intVal, d1, d2, cStr, userdata)
            }
        } else {
            cb(id, kind, intVal, d1, d2, nil, userdata)
        }
    }

    private func activeDecoderLabel() -> String {
        let raw = (player.monitor.vdecoder ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty { return raw }
        return ""
    }

    private func isHardwareDecoderLabel(_ vdecoder: String) -> Bool {
        let lower = vdecoder.lowercased()
        return lower.contains("-hw") || lower.contains("videotoolbox")
    }

    private func installObservers() {
        let nc = NotificationCenter.default
        let obj = player

        tokens.append(nc.addObserver(
            forName: NSNotification.Name.FSPlayerIsPreparedToPlay,
            object: obj,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.destroyed else { return }
            let dur = self.player.duration
            let vdec = self.activeDecoderLabel()
            let isHW: Int64 = self.isHardwareDecoderLabel(vdec) ? 1 : 0
            unlockDisplayLinkFrameRate(for: self.player.view)
            self.emit(1, intVal: isHW, d1: dur.isFinite ? max(dur, 0) : 0, text: vdec)
            let size = self.player.naturalSize
            if size.width > 0 && size.height > 0 {
                self.emit(6, d1: Double(size.width), d2: Double(size.height))
            }
            self.emitStreamInfo()
            // 若在 PREPARING 阶段调用了 mm_fs_play（手动切引擎/load 后再 play）：
            // ijk 内核在 prepareToPlay() 时已快照 start-on-prepared=0，且 _ijkmp_is_playing()
            // 在 MP_STATE_PREPARED(3) 下也会返回 true（与 MP_STATE_STARTED(4) 同为 true），
            // 不能用 !player.isPlaying() 判断是否已起播——只要 wantsPlay 为真且尚未进入 .started
            // 就必须无条件调用 player.play()（ijkmp_start 幂等去重）。
            if self.wantsPlay && self.player.playbackSchedule != .started {
                self.player.play()
            }
        })

        tokens.append(nc.addObserver(
            forName: NSNotification.Name.FSPlayerFirstVideoFrameRendered,
            object: obj,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.destroyed else { return }
            let latencyMs = Double(self.player.monitor.firstVideoFrameLatency)
            let dur = self.player.duration
            let vdec = self.activeDecoderLabel()
            let fpsX100 = Int64((max(Double(self.player.fpsInMeta), 0) * 100.0).rounded())
            unlockDisplayLinkFrameRate(for: self.player.view)
            self.emit(2, intVal: fpsX100, d1: latencyMs, d2: dur.isFinite ? max(dur, 0) : 0, text: vdec)
            let size = self.player.naturalSize
            if size.width > 0 && size.height > 0 {
                self.emit(6, d1: Double(size.width), d2: Double(size.height))
            }
            self.emitStreamInfo()
        })

        tokens.append(nc.addObserver(
            forName: NSNotification.Name.FSPlayerPlaybackStateDidChange,
            object: obj,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.destroyed else { return }
            let mapped: Int64
            switch self.player.playbackState {
            case .stopped: mapped = 0
            case .playing: mapped = 1
            case .paused: mapped = 2
            case .interrupted: mapped = 3
            case .seekingForward, .seekingBackward: mapped = 4
            @unknown default: mapped = 0
            }
            self.emit(3, intVal: mapped)
        })

        tokens.append(nc.addObserver(
            forName: NSNotification.Name.FSPlayerLoadStateDidChange,
            object: obj,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.destroyed else { return }
            self.emit(4, intVal: Int64(self.player.loadState.rawValue))
        })

        tokens.append(nc.addObserver(
            forName: NSNotification.Name.FSPlayerCurrentPlaybackTimeDidChange,
            object: obj,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.destroyed else { return }
            let pos = self.player.currentPlaybackTime
            let playable = self.player.playableDuration
            let speed = self.player.currentDownloadSpeed()
            self.emit(
                5,
                intVal: max(speed, 0),
                d1: pos.isFinite ? max(pos, 0) : 0,
                d2: playable.isFinite ? max(playable, 0) : 0
            )
        })

        tokens.append(nc.addObserver(
            forName: NSNotification.Name.FSPlayerNaturalSizeAvailable,
            object: obj,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.destroyed else { return }
            let size = self.player.naturalSize
            if size.width > 0 && size.height > 0 {
                self.emit(6, d1: Double(size.width), d2: Double(size.height))
            }
            self.emitStreamInfo()
        })

        tokens.append(nc.addObserver(
            forName: NSNotification.Name.FSPlayerDidFinish,
            object: obj,
            queue: .main
        ) { [weak self] note in
            guard let self, !self.destroyed else { return }
            let rawReason = (note.userInfo?[FSPlayerDidFinishReasonUserInfoKey] as? NSNumber)?.intValue
                ?? FSFinishReason.playbackEnded.rawValue
            let reason = FSFinishReason(rawValue: rawReason) ?? .playbackEnded
            let code: Int64
            let detail: String?
            switch reason {
            case .playbackEnded:
                code = 0
                detail = nil
            case .playbackError:
                code = 1
                let httpCode = self.player.monitor.httpCode
                let httpErr = self.player.monitor.httpError
                let tcpErr = self.player.monitor.tcpError
                if httpCode >= 400 {
                    detail = "FSPlayer 播放失败 (HTTP \(httpCode))"
                } else if tcpErr != 0 {
                    detail = "FSPlayer 网络连接失败 (tcp=\(tcpErr))"
                } else if httpErr != 0 {
                    detail = "FSPlayer 加载失败 (httpErr=\(httpErr))"
                } else {
                    detail = "FSPlayer 无法播放当前片源"
                }
            case .userExited:
                code = 2
                detail = nil
            @unknown default:
                code = 0
                detail = nil
            }
            self.emit(7, intVal: code, text: detail)
        })

        tokens.append(nc.addObserver(
            forName: NSNotification.Name.FSPlayerPictureInPictureStateDidChange,
            object: obj,
            queue: .main
        ) { [weak self] note in
            guard let self, !self.destroyed else { return }
            let active: Int64 = self.player.isPictureInPictureActive ? 1 : 0
            let err = (note.userInfo?[FSPlayerPictureInPictureErrorUserInfoKey] as? NSError)?.localizedDescription
            self.emit(8, intVal: active, text: err)
        })

        tokens.append(nc.addObserver(
            forName: NSNotification.Name.FSPlayerDidSeekComplete,
            object: obj,
            queue: .main
        ) { [weak self] note in
            guard let self, !self.destroyed else { return }
            let err = (note.userInfo?[FSPlayerDidSeekCompleteErrorKey] as? NSNumber)?.int64Value ?? 0
            let target = (note.userInfo?[FSPlayerDidSeekCompleteTargetKey] as? NSNumber)?.doubleValue ?? 0
            self.emit(9, intVal: err, d1: target)
        })
    }

    func tearDown() {
        guard !destroyed else { return }
        destroyed = true
        let nc = NotificationCenter.default
        for token in tokens {
            nc.removeObserver(token)
        }
        tokens.removeAll()
        if ownsDisplayDelegate, let renderer = player.view as? any FSVideoRenderingProtocol {
            renderer.displayDelegate = nil
            ownsDisplayDelegate = false
        }
        player.destroyPictureInPictureController()
        player.view.removeFromSuperview()
        player.shutdown()
    }
}

private final class FSRuntimeRegistry {
    static let shared = FSRuntimeRegistry()

    private let lock = NSLock()
    private var nextId: Int64 = 1
    private var instances: [Int64: FSInstanceBox] = [:]

    func register(_ box: FSInstanceBox) {
        lock.withLock { instances[box.id] = box }
    }

    func allocateId() -> Int64 {
        lock.withLock {
            let id = nextId
            nextId += 1
            return id
        }
    }

    func box(for id: Int64) -> FSInstanceBox? {
        lock.withLock { instances[id] }
    }

    func remove(_ id: Int64) -> FSInstanceBox? {
        lock.withLock { instances.removeValue(forKey: id) }
    }
}

private func runOnMainSync<T>(_ work: () -> T) -> T {
    if Thread.isMainThread {
        return work()
    }
    return DispatchQueue.main.sync(execute: work)
}

private func copyCString(_ value: String) -> UnsafeMutablePointer<CChar>? {
    strdup(value)
}

private func applyAspectMode(_ mode: Int32, to player: FSPlayer) {
    let view = player.view
    let renderer = view as? any FSVideoRenderingProtocol
    switch mode {
    case 1: // fill (铺满裁切)
        renderer?.darPreference = FSDARPreference(ratio: 0)
        player.scalingMode = .aspectFill
    case 2: // stretch (拉伸填充)
        renderer?.darPreference = FSDARPreference(ratio: 0)
        player.scalingMode = .fill
    case 3: // 16:9
        renderer?.darPreference = FSDARPreference(ratio: 16.0 / 9.0)
        player.scalingMode = .aspectFit
    case 4: // 4:3
        renderer?.darPreference = FSDARPreference(ratio: 4.0 / 3.0)
        player.scalingMode = .aspectFit
    default: // fit (原始比例)
        renderer?.darPreference = FSDARPreference(ratio: 0)
        player.scalingMode = .aspectFit
    }
    renderer?.setNeedsRefreshCurrentPic()
}

/// 解锁 FSPlayer 1.1.5 内部 FSDisplayLinkWrapper 硬编码的 `CAFrameRateRange(1, 60, preferred: 30)` 30fps 节拍锁：
/// FSMetalView 内部在无新帧时会直接命中 `currentFrame === lastDrawnFrame` 零绘制返回，
/// 抬升 DisplayLink 刷新上限到屏幕真实最大刷新率（ProMotion 120Hz / 普通屏 60Hz）既几乎零 GPU 额外开销，
/// 又能彻底释放真 60/120fps 片源，并将 24/25fps 片源的显示量化抖动从 33.3ms 降到 8.3ms。
private func unlockDisplayLinkFrameRate(for playerView: UIView) {
    let wrapperSel = Selector(("displayLinkWrapper"))
    guard playerView.responds(to: wrapperSel),
          let wrapper = playerView.value(forKey: "displayLinkWrapper") as? NSObject else { return }
    let linkSel = Selector(("displayLink"))
    guard wrapper.responds(to: linkSel),
          let displayLink = wrapper.value(forKey: "displayLink") as? CADisplayLink else { return }
    let screenMax = playerView.window?.screen.maximumFramesPerSecond ?? UIScreen.main.maximumFramesPerSecond
    let maxFps = max(60, screenMax)
    if #available(iOS 15.0, *) {
        let minFps: Float = maxFps >= 120 ? 60 : 30
        let target = CAFrameRateRange(minimum: minFps, maximum: Float(maxFps), preferred: Float(maxFps))
        if displayLink.preferredFrameRateRange != target {
            displayLink.preferredFrameRateRange = target
        }
    } else {
        displayLink.preferredFramesPerSecond = maxFps
    }
}

private func attachPlayerView(_ playerView: UIView, to container: UIView) {
    for sub in container.subviews where sub !== playerView {
        sub.removeFromSuperview()
    }
    if playerView.superview !== container {
        playerView.removeFromSuperview()
        playerView.frame = container.bounds
        playerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(playerView)
    } else if playerView.frame != container.bounds {
        playerView.frame = container.bounds
    }
    unlockDisplayLinkFrameRate(for: playerView)
}

@_cdecl("mm_fs_version")
public func mm_fs_version() -> UnsafeMutablePointer<CChar>? {
    let pv = FSPlayer.playerVersion()
    let fv = FSPlayer.ffmpegVersion()
    let hevcHW = FSPlayer.isHardwareDecodeSupportedForHEVC() ? "HEVC-VT" : "SW"
    return copyCString("FSPlayer \(pv) / FFmpeg \(fv) (\(hevcHW))")
}

@_cdecl("mm_fs_free_buffer")
public func mm_fs_free_buffer(_ ptr: UnsafeMutableRawPointer?) {
    guard let ptr else { return }
    free(ptr)
}

@_cdecl("mm_fs_create_and_load")
public func mm_fs_create_and_load(
    _ urlPtr: UnsafePointer<CChar>?,
    _ headersJsonPtr: UnsafePointer<CChar>?,
    _ startAtSeconds: Double,
    _ hardwareDecode: Int32,
    _ shouldAutoplay: Int32,
    _ playbackRate: Float,
    _ aspectMode: Int32,
    _ containerViewPtr: UnsafeMutableRawPointer?,
    _ callback: MMFSEventCallback?,
    _ userdata: UnsafeMutableRawPointer?
) -> Int64 {
    mm_fs_create_and_load_impl(
        urlPtr, headersJsonPtr, startAtSeconds, hardwareDecode,
        shouldAutoplay, playbackRate, aspectMode, containerViewPtr,
        callback, userdata, flags: 0)
}

/// v2：flags bit0 = 网盘多连接代理大缓冲档。宿主旧框架无此符号时
/// 回退 v1；新框架对普通线 flags=0 行为与 v1 完全一致。
@_cdecl("mm_fs_create_and_load_v2")
public func mm_fs_create_and_load_v2(
    _ urlPtr: UnsafePointer<CChar>?,
    _ headersJsonPtr: UnsafePointer<CChar>?,
    _ startAtSeconds: Double,
    _ hardwareDecode: Int32,
    _ shouldAutoplay: Int32,
    _ playbackRate: Float,
    _ aspectMode: Int32,
    _ containerViewPtr: UnsafeMutableRawPointer?,
    _ callback: MMFSEventCallback?,
    _ userdata: UnsafeMutableRawPointer?,
    _ flags: Int32
) -> Int64 {
    mm_fs_create_and_load_impl(
        urlPtr, headersJsonPtr, startAtSeconds, hardwareDecode,
        shouldAutoplay, playbackRate, aspectMode, containerViewPtr,
        callback, userdata, flags: flags)
}

private func mm_fs_create_and_load_impl(
    _ urlPtr: UnsafePointer<CChar>?,
    _ headersJsonPtr: UnsafePointer<CChar>?,
    _ startAtSeconds: Double,
    _ hardwareDecode: Int32,
    _ shouldAutoplay: Int32,
    _ playbackRate: Float,
    _ aspectMode: Int32,
    _ containerViewPtr: UnsafeMutableRawPointer?,
    _ callback: MMFSEventCallback?,
    _ userdata: UnsafeMutableRawPointer?,
    flags: Int32
) -> Int64 {
    guard let urlPtr else { return 0 }
    let urlString = String(cString: urlPtr)
    guard !urlString.isEmpty else { return 0 }

    var headers: [String: String] = [:]
    if let headersJsonPtr,
       let data = String(cString: headersJsonPtr).data(using: .utf8),
       let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
        headers = parsed
    }

    return runOnMainSync {
        FSPlayer.setLogReport(false)
        FSPlayer.setLogLevel(FS_LOG_WARN)

        let options = FSOptions.byDefault()
        options.automaticallySetupAudioSession = false
        options.pictureInPictureEnabled = true
        options.currentPlaybackTimeNotificationInterval = 0.25

        // 解锁 60/120fps（optionsByDefault 默认 max-fps=30、framedrop=0、video-pictq-size=3）
        options.setPlayerOptionIntValue(120, forKey: "max-fps")
        options.setPlayerOptionIntValue(1, forKey: "framedrop")
        options.setPlayerOptionIntValue(6, forKey: "video-pictq-size")
        #if targetEnvironment(simulator)
        let effectiveHW: Int64 = 0
        #else
        let effectiveHW: Int64 = hardwareDecode != 0 ? 1 : 0
        #endif
        options.setPlayerOptionIntValue(effectiveHW, forKey: "videotoolbox_hwaccel")
        options.setPlayerOptionIntValue(1, forKey: "soundtouch")
        // 对齐 mpv 的 hr-seek=no：按关键帧快跳，避免长 GOP 视频 seek 后逐帧解码丢弃拖慢 1~2s
        options.setPlayerOptionIntValue(0, forKey: "enable-accurate-seek")
        options.setPlayerOptionIntValue(1, forKey: "packet-buffering")
        options.setPlayerOptionIntValue(100, forKey: "first-high-water-mark-ms")
        if flags & 1 != 0 {
            // 网盘多连接大缓冲档：默认 packet 队列上限（ijk 系
            // max-buffer-size 默认约 15MB）对 50GB REMUX 约
            // 9.8MB/s 码率仅 ~1.5s，demux 读速被解码消费 pace
            // 限住、代理流入再快也攒不下，抖动即缓冲。放大到
            // 192MiB（约 20s 码率）+ 高水位 5s/15s，与 mpv
            // demuxer 256MiB 档对齐量级；first 水位保持 100ms
            // 不拖首帧。参数待线B模拟器实测校准（内存/首帧）。
            options.setPlayerOptionIntValue(192 * 1024 * 1024,
                                            forKey: "max-buffer-size")
            options.setPlayerOptionIntValue(5000,
                                            forKey: "next-high-water-mark-ms")
            options.setPlayerOptionIntValue(15000,
                                            forKey: "last-high-water-mark-ms")
        }
        options.setPlayerOptionIntValue(shouldAutoplay != 0 ? 1 : 0, forKey: "start-on-prepared")
        if startAtSeconds > 1 {
            options.setPlayerOptionIntValue(Int64(startAtSeconds * 1000.0), forKey: "seek-at-start")
        }

        // 对齐 mpv 探测与网络策略：
        // - allowed_extensions/allowed_segment_extensions=ALL 放行国内/海外 CDN 伪装成 .png/.jpg 的 HLS 分片；
        // - http_persistent=0 消除 HTTPS HLS 分片复用半关连接报 Invalid argument 重试；
        // - probesize=128KB / analyzeduration=0.5s 缩短首帧探测耗时。
        options.setFormatOptionValue("ALL", forKey: "allowed_extensions")
        options.setFormatOptionValue("ALL", forKey: "allowed_segment_extensions")
        options.setFormatOptionIntValue(0, forKey: "extension_picky")
        if flags & 1 != 0 {
            // 网盘大文件（mkv 多轨/REMUX）：128KB/0.5s 探测易漏轨
            // 并触发头尾反复 seek 探针；代理已并行预取，放大探测
            // 窗口成本低。待线B实测首帧影响后校准。
            options.setFormatOptionIntValue(5 * 1024 * 1024, forKey: "probesize")
            options.setFormatOptionIntValue(2_000_000, forKey: "analyzeduration")
        } else {
            options.setFormatOptionIntValue(131072, forKey: "probesize")
            options.setFormatOptionIntValue(500_000, forKey: "analyzeduration")
        }
        options.setFormatOptionIntValue(1, forKey: "reconnect")
        options.setFormatOptionIntValue(1, forKey: "reconnect_on_network_error")
        options.setFormatOptionIntValue(1, forKey: "reconnect_delay_max")
        options.setFormatOptionIntValue(2, forKey: "reconnect_max_retries")
        options.setFormatOptionIntValue(10 * 1000 * 1000, forKey: "timeout")
        options.setFormatOptionIntValue(0, forKey: "tls_verify")
        options.setFormatOptionIntValue(0, forKey: "http_persistent")

        var customUA: String?
        var headerLines: [String] = []
        for (k, v) in headers {
            let trimmedKey = k.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty else { continue }
            if trimmedKey.caseInsensitiveCompare("User-Agent") == .orderedSame {
                customUA = v
            } else {
                headerLines.append("\(trimmedKey): \(v)")
            }
        }
        let defaultBrowserUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        options.setFormatOptionValue((customUA?.isEmpty == false) ? customUA! : defaultBrowserUA, forKey: "user_agent")
        if !headerLines.isEmpty {
            options.setFormatOptionValue(headerLines.joined(separator: "\r\n") + "\r\n", forKey: "headers")
        }

        let player = FSPlayer(content: urlString, options: options)
        player.shouldAutoplay = (shouldAutoplay != 0)
        player.playbackRate = max(0.25, min(playbackRate, 3.0))
        player.enableAccurateSeek(false)

        if #available(iOS 16.0, *), let renderer = player.view as? any FSVideoRenderingProtocol {
            renderer.allowHDRDirectDisplay = true
        }
        applyAspectMode(aspectMode, to: player)

        if let containerViewPtr {
            let container = Unmanaged<UIView>.fromOpaque(containerViewPtr).takeUnretainedValue()
            attachPlayerView(player.view, to: container)
        } else {
            unlockDisplayLinkFrameRate(for: player.view)
        }

        let handleId = FSRuntimeRegistry.shared.allocateId()
        let box = FSInstanceBox(
            id: handleId,
            player: player,
            wantsPlay: shouldAutoplay != 0,
            callback: callback,
            userdata: userdata
        )
        FSRuntimeRegistry.shared.register(box)
        player.prepareToPlay()
        return handleId
    }
}

@_cdecl("mm_fs_attach_view")
public func mm_fs_attach_view(_ handleId: Int64, _ containerViewPtr: UnsafeMutableRawPointer?) {
    guard let containerViewPtr, let box = FSRuntimeRegistry.shared.box(for: handleId) else { return }
    runOnMainSync {
        let container = Unmanaged<UIView>.fromOpaque(containerViewPtr).takeUnretainedValue()
        attachPlayerView(box.player.view, to: container)
    }
}

@_cdecl("mm_fs_play")
public func mm_fs_play(_ handleId: Int64) {
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return }
    runOnMainSync {
        box.wantsPlay = true
        box.player.shouldAutoplay = true
        if box.player.isPreparedToPlay {
            box.player.play()
        }
    }
}

@_cdecl("mm_fs_pause")
public func mm_fs_pause(_ handleId: Int64) {
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return }
    runOnMainSync {
        box.wantsPlay = false
        box.player.shouldAutoplay = false
        box.player.pause()
    }
}

@_cdecl("mm_fs_seek")
public func mm_fs_seek(_ handleId: Int64, _ seconds: Double) {
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return }
    runOnMainSync {
        box.player.currentPlaybackTime = max(seconds, 0)
    }
}

@_cdecl("mm_fs_set_rate")
public func mm_fs_set_rate(_ handleId: Int64, _ rate: Float) {
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return }
    runOnMainSync {
        box.player.playbackRate = max(0.25, min(rate, 3.0))
    }
}

@_cdecl("mm_fs_set_aspect")
public func mm_fs_set_aspect(_ handleId: Int64, _ mode: Int32) {
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return }
    runOnMainSync {
        applyAspectMode(mode, to: box.player)
    }
}

@_cdecl("mm_fs_switch_hwdec")
public func mm_fs_switch_hwdec(_ handleId: Int64, _ hardware: Int32) -> Int32 {
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return 0 }
    return runOnMainSync {
        box.player.switchVideoDecoder(hardware != 0) ? 1 : 0
    }
}

@_cdecl("mm_fs_get_tracks_json")
public func mm_fs_get_tracks_json(_ handleId: Int64) -> UnsafeMutablePointer<CChar>? {
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return nil }
    return runOnMainSync {
        let meta = box.player.monitor.mediaMeta ?? [:]
        let streams = (meta[FS_KEY_STREAMS] as? [[String: Any]]) ?? []
        let activeAudioIdx = (box.player.monitor.audioMeta?[FS_KEY_STREAM_IDX] as? NSNumber)?.intValue
        let activeSubIdx = (box.player.monitor.subtitleMeta?[FS_KEY_STREAM_IDX] as? NSNumber)?.intValue

        var items: [[String: Any]] = []
        for s in streams {
            guard let type = s[FS_KEY_STREAM_TYPE] as? String,
                  let idxNum = s[FS_KEY_STREAM_IDX] as? NSNumber else { continue }
            let idx = idxNum.intValue
            let kind: String
            let selected: Bool
            if type == FS_VAL_TYPE__AUDIO {
                kind = "audio"
                selected = (activeAudioIdx == idx)
            } else if type == FS_VAL_TYPE__SUBTITLE {
                kind = "subtitle"
                selected = (activeSubIdx == idx)
            } else {
                continue
            }
            let titlePart = (s[FS_KEY_TITLE] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let langPart = (s[FS_KEY_LANGUAGE] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let codecPart = (s[FS_KEY_CODEC_NAME] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let label = [titlePart, langPart, codecPart].filter { !$0.isEmpty }.joined(separator: " · ")
            items.append([
                "id": "\(idx)",
                "kind": kind,
                "title": label.isEmpty ? "\(kind == "audio" ? "音轨" : "字幕") #\(idx)" : label,
                "selected": selected,
            ])
        }
        guard let data = try? JSONSerialization.data(withJSONObject: items),
              let json = String(data: data, encoding: .utf8) else {
            return copyCString("[]")
        }
        return copyCString(json)
    }
}

@_cdecl("mm_fs_select_track")
public func mm_fs_select_track(_ handleId: Int64, _ streamIdx: Int32, _ closeSubtitle: Int32) {
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return }
    runOnMainSync {
        if closeSubtitle != 0 {
            box.player.closeCurrentStream(FS_VAL_TYPE__SUBTITLE)
        } else if streamIdx >= 0 {
            box.player.exchangeSelectedStream(streamIdx)
        }
    }
}

@_cdecl("mm_fs_capture_jpeg")
public func mm_fs_capture_jpeg(_ handleId: Int64, _ outLen: UnsafeMutablePointer<Int32>?) -> UnsafeMutableRawPointer? {
    outLen?.pointee = 0
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return nil }
    return runOnMainSync {
        let img = box.player.thumbnailImageAtCurrentTime()
        guard let data = img?.jpegData(compressionQuality: 0.9), !data.isEmpty else { return nil }
        guard let buf = malloc(data.count) else { return nil }
        data.copyBytes(to: buf.assumingMemoryBound(to: UInt8.self), count: data.count)
        outLen?.pointee = Int32(data.count)
        return buf
    }
}

@_cdecl("mm_fs_pip_supported")
public func mm_fs_pip_supported(_ handleId: Int64) -> Int32 {
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return 0 }
    return runOnMainSync { box.player.isPictureInPictureSupported() ? 1 : 0 }
}

@_cdecl("mm_fs_pip_active")
public func mm_fs_pip_active(_ handleId: Int64) -> Int32 {
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return 0 }
    return runOnMainSync { box.player.isPictureInPictureActive ? 1 : 0 }
}

@_cdecl("mm_fs_pip_prepare")
public func mm_fs_pip_prepare(_ handleId: Int64) -> Int32 {
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return 0 }
    return runOnMainSync { box.player.preparePictureInPictureController() ? 1 : 0 }
}

@_cdecl("mm_fs_pip_start")
public func mm_fs_pip_start(_ handleId: Int64) -> Int32 {
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return 0 }
    return runOnMainSync { box.player.startPictureInPicture() ? 1 : 0 }
}

@_cdecl("mm_fs_pip_stop")
public func mm_fs_pip_stop(_ handleId: Int64) {
    guard let box = FSRuntimeRegistry.shared.box(for: handleId) else { return }
    runOnMainSync { box.player.stopPictureInPicture() }
}

@_cdecl("mm_fs_destroy")
public func mm_fs_destroy(_ handleId: Int64) {
    guard let box = FSRuntimeRegistry.shared.remove(handleId) else { return }
    runOnMainSync { box.tearDown() }
}
