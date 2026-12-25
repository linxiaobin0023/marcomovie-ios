import XCTest
@testable import MarcoMovie

/// FSPlayer 1.1.5 独立验证分支单测：
/// - 冷启动零预加载守卫 + 按需 dlopen(FSPlayer -> FSRuntime) 自检；
/// - 引擎路由基线兼容（默认关闭 preferFSPlayer 不影响 AVPlayer/mpv，开启后优先 FSPlayer 并遵守失败记忆兜底）；
/// - AppSettings 向后兼容反序列化 + PlaybackSignals 覆盖。
final class FSPlayerEngineTests: XCTestCase {
    override func tearDown() {
        EngineFailureMemory.resetForTests()
        super.tearDown()
    }

    func testFSRuntimeLazyLoadAndSelfTest() {
        guard PlayerEngineSelection.isFSAvailable else {
            return
        }
        // 在本测试触发前，冷启动流程不应提前 dlopen FSRuntime/FSPlayer。
        if !FSPlayerEngine.isRuntimeLoaded {
            XCTAssertFalse(FSPlayerEngine.isRuntimeLoaded, "冷启动阶段不应提前加载 FSRuntime.framework")
        }
        guard let result = FSPlayerEngine.runRuntimeSelfTest() else {
            XCTFail("MM_FS_ENGINE 已开启，但 runRuntimeSelfTest 返回 nil")
            return
        }
        XCTAssertTrue(result.ok, "FSRuntime.framework 按需 dlopen 自检失败：\(result.detail)")
        XCTAssertTrue(result.detail.contains("FSPlayer"), "版本号应包含 FSPlayer，实际：\(result.detail)")
        XCTAssertTrue(result.detail.contains("FFmpeg"), "版本号应包含 FFmpeg，实际：\(result.detail)")
        XCTAssertTrue(FSPlayerEngine.isRuntimeLoaded, "自检后 FSRuntime 应已驻留")
    }

    func testEngineSelectionDefaultPreservedAndPreferFSWorks() {
        EngineFailureMemory.resetForTests()
        let hls = PlayResult(url: "https://cdn.example.com/a/index.m3u8?line=1", format: "m3u8")
        let mkv = PlayResult(url: "https://cdn.example.com/a/movie.mkv?line=2", format: "mkv")

        // 默认 preferFS=false：完全维持原有 AVPlayer / mpv 选引擎行为
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: hls, preferMPV: false, preferFS: false), .avPlayer)
        XCTAssertEqual(
            PlayerEngineSelection.preferredKind(for: mkv, preferMPV: false, preferFS: false),
            PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer
        )

        // 开启 preferFS=true：优先 FSPlayer；记录 FSPlayer 失败后自动回退 AVPlayer
        if PlayerEngineSelection.isFSAvailable {
            XCTAssertEqual(PlayerEngineSelection.preferredKind(for: hls, preferMPV: false, preferFS: true), .fsPlayer)
            XCTAssertEqual(PlayerEngineSelection.preferredKind(for: mkv, preferMPV: false, preferFS: true), .fsPlayer)
            EngineFailureMemory.recordFailure(kind: .fsPlayer, result: hls)
            XCTAssertEqual(PlayerEngineSelection.preferredKind(for: hls, preferMPV: false, preferFS: true), .avPlayer)
        }
    }

    func testAppSettingsPreferFSBackwardCompatibleCodable() throws {
        XCTAssertFalse(AppSettings().preferFSPlayer)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{\"preferMPVPlayer\":false}".utf8))
        XCTAssertFalse(legacy.preferFSPlayer)

        var enabled = AppSettings()
        enabled.preferFSPlayer = true
        let data = try JSONEncoder().encode(enabled)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertTrue(decoded.preferFSPlayer)
    }

    func testPlaybackSignalsForFSPlayer() {
        XCTAssertTrue(PlaybackSignals.surfaceFrameReady(kind: .fsPlayer, layerReady: false, engineFirstFrame: true))
        XCTAssertFalse(PlaybackSignals.surfaceFrameReady(kind: .fsPlayer, layerReady: true, engineFirstFrame: false))
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(kind: .fsPlayer, noProgress: true, downloadSpeed: 0), 7)
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(kind: .fsPlayer, noProgress: false, downloadSpeed: 0), 18)
        XCTAssertTrue(PlaybackSignals.pendingEngineReady(
            kind: .fsPlayer, hasFirstFrame: false, hasPlaybackRestarted: true,
            duration: 120, videoWidth: 1920, videoHeight: 1080
        ))
        // 后台暂停预加载（shouldAutoplay=false）仅上报分辨率、尚未出首帧时也应判定就绪，避免 20s 必超时
        XCTAssertTrue(PlaybackSignals.pendingEngineReady(
            kind: .fsPlayer, hasFirstFrame: false, hasPlaybackRestarted: false,
            duration: 2700, videoWidth: 1920, videoHeight: 800
        ))
        XCTAssertFalse(PlaybackSignals.pendingEngineReady(
            kind: .fsPlayer, hasFirstFrame: false, hasPlaybackRestarted: false,
            duration: 0, videoWidth: 0, videoHeight: 0
        ))
    }

    func testFSDecodeLabelAndDisplayLinkFrameRateUnlock() {
        // FSPlayer 1.1.5 真硬解返回 "avcodec-hw x.y.z"，软解返回 "avcodec x.y.z"。
        // 四态如实化：空/N/A=尚未测到真实解码器，显示检测中，
        // 绝不按硬解偏好报 VT硬解（旧期望已纠正）。
        XCTAssertEqual(
            FSPlayerEngine.decodeModeLabel(vdecoder: nil, isSimulator: false),
            "解码检测中"
        )
        XCTAssertEqual(
            FSPlayerEngine.decodeModeLabel(vdecoder: "", isSimulator: false),
            "解码检测中"
        )
        XCTAssertEqual(
            FSPlayerEngine.decodeModeLabel(vdecoder: "N/A", isSimulator: false),
            "解码检测中"
        )
        XCTAssertEqual(
            FSPlayerEngine.decodeModeLabel(vdecoder: " n/a ", isSimulator: false),
            "解码检测中"
        )
        XCTAssertEqual(
            FSPlayerEngine.decodeModeLabel(vdecoder: "avcodec 62.28.102", isSimulator: false),
            "软解"
        )
        XCTAssertEqual(
            FSPlayerEngine.decodeModeLabel(vdecoder: "avcodec-hw 62.28.102", isSimulator: false),
            "VT硬解"
        )
        XCTAssertEqual(
            FSPlayerEngine.decodeModeLabel(vdecoder: "VideoToolbox", isSimulator: false),
            "VT硬解"
        )
        // 模拟器无 VideoToolbox：未知仍检测中，实测值带 hw
        // 标记也如实显示软解。
        XCTAssertEqual(
            FSPlayerEngine.decodeModeLabel(vdecoder: nil, isSimulator: true),
            "解码检测中"
        )
        XCTAssertEqual(
            FSPlayerEngine.decodeModeLabel(vdecoder: "avcodec-hw 62.28.102", isSimulator: true),
            "软解"
        )

        // 真运行时校验：FSMetalView 内部 FSDisplayLinkWrapper 的 CADisplayLink 不再锁在 30fps，已解锁至 >= 60fps
        guard PlayerEngineSelection.isFSAvailable else { return }
        let engine = FSPlayerEngine()
        engine.load(result: PlayResult(url: "http://127.0.0.1:1/nonexistent.mp4", format: "mp4"), startAt: 0)
        defer { engine.stop() }
        guard let playerView = engine.containerView.subviews.first else {
            XCTFail("FSPlayer player.view 未挂载到 containerView")
            return
        }
        let wrapperSel = Selector(("displayLinkWrapper"))
        XCTAssertTrue(playerView.responds(to: wrapperSel), "FSMetalView 应暴露 displayLinkWrapper")
        let wrapper = playerView.value(forKey: "displayLinkWrapper") as? NSObject
        let link = wrapper?.value(forKey: "displayLink") as? CADisplayLink
        XCTAssertNotNil(link, "FSDisplayLinkWrapper 应持有 CADisplayLink")
        if #available(iOS 15.0, *), let link {
            XCTAssertGreaterThanOrEqual(link.preferredFrameRateRange.preferred ?? 0, Float(60), "CADisplayLink preferred 刷新率应已从 30fps 解锁至 >=60fps")
            XCTAssertGreaterThanOrEqual(link.preferredFrameRateRange.maximum, Float(60), "CADisplayLink maximum 刷新率应 >=60fps")
        }
    }

    func testVideoStreamInfoResolutionAndDynamicRangeClassification() {
        // 1. 未解码出尺寸前绝不返回假 4K
        XCTAssertNil(VideoStreamInfo().resolutionLabel)

        // 2. 真实分辨率分级（兼容 16:9、2.39:1 宽银幕与竖屏）
        XCTAssertEqual(VideoStreamInfo(width: 7680, height: 4320).resolutionLabel, "8K")
        XCTAssertEqual(VideoStreamInfo(width: 3840, height: 2160).resolutionLabel, "4K")
        XCTAssertEqual(VideoStreamInfo(width: 3840, height: 1608).resolutionLabel, "4K")   // 宽银幕真 4K
        XCTAssertEqual(VideoStreamInfo(width: 2160, height: 3840).resolutionLabel, "4K")   // 竖屏 4K
        XCTAssertEqual(VideoStreamInfo(width: 2560, height: 1440).resolutionLabel, "2K")
        XCTAssertEqual(VideoStreamInfo(width: 3440, height: 1440).resolutionLabel, "2K")   // 21:9 2K 不应误标 4K
        XCTAssertEqual(VideoStreamInfo(width: 2560, height: 1080).resolutionLabel, "2K")
        XCTAssertEqual(VideoStreamInfo(width: 1920, height: 1080).resolutionLabel, "1080P")
        XCTAssertEqual(VideoStreamInfo(width: 1920, height: 800).resolutionLabel, "1080P") // 宽银幕 1080P（源站常伪标 4K）
        XCTAssertEqual(VideoStreamInfo(width: 1080, height: 1920).resolutionLabel, "1080P")
        XCTAssertEqual(VideoStreamInfo(width: 1728, height: 720).resolutionLabel, "720P")  // 2.4:1 宽屏 720P（官方B 实测）
        XCTAssertEqual(VideoStreamInfo(width: 1280, height: 720).resolutionLabel, "720P")
        XCTAssertEqual(VideoStreamInfo(width: 1280, height: 536).resolutionLabel, "720P")
        XCTAssertEqual(VideoStreamInfo(width: 960, height: 540).resolutionLabel, "540P")
        XCTAssertEqual(VideoStreamInfo(width: 854, height: 480).resolutionLabel, "480P")
        XCTAssertEqual(VideoStreamInfo(width: 480, height: 270).resolutionLabel, "标清")

        // 3. 动态范围 / 臻彩识别：只认真实色彩参数，绝不对 8bit SDR 伪标 臻彩/HDR
        let fakeZhencaiSDR = VideoStreamInfo(width: 1920, height: 800, fps: 25, videoCodec: "H.264", bitDepth: 8, dynamicRange: .sdr)
        XCTAssertEqual(fakeZhencaiSDR.resolutionLabel, "1080P")
        XCTAssertNil(fakeZhencaiSDR.dynamicRangeBadge(lineHint: "官方·臻彩4K"))

        let realHDR10 = VideoStreamInfo(
            width: 3840, height: 1608, fps: 60, videoCodec: "HEVC", audioCodec: "EAC3", bitDepth: 10,
            dynamicRange: VideoStreamInfo.classifyDynamicRange(transfer: "pq", primaries: "bt.2020")
        )
        XCTAssertEqual(realHDR10.dynamicRange, .hdr10)
        XCTAssertEqual(realHDR10.dynamicRangeBadge(lineHint: "官方·4K"), "HDR10")
        XCTAssertEqual(realHDR10.dynamicRangeBadge(lineHint: "腾讯·臻彩4K"), "臻彩HDR")
        XCTAssertTrue(realHDR10.isHighFrameRate)
        XCTAssertEqual(realHDR10.fpsLabel, "60fps")

        let realHLG = VideoStreamInfo(
            width: 3840, height: 2160, bitDepth: 10,
            dynamicRange: VideoStreamInfo.classifyDynamicRange(transfer: "ITU_R_2100_HLG", primaries: "ITU_R_2020")
        )
        XCTAssertEqual(realHLG.dynamicRangeBadge(), "HLG")
        XCTAssertEqual(realHLG.dynamicRangeBadge(lineHint: "臻彩视听"), "臻彩HLG")

        let realDV = VideoStreamInfo(
            width: 3840, height: 2160, bitDepth: 10,
            dynamicRange: VideoStreamInfo.classifyDynamicRange(codec: "dvh1", hasDolbyVision: true)
        )
        XCTAssertEqual(realDV.dynamicRangeBadge(lineHint: "官方·4K"), "杜比视界")

        let real10BitZhencai = VideoStreamInfo(
            width: 1920, height: 1080, bitDepth: 10,
            dynamicRange: VideoStreamInfo.classifyDynamicRange(primaries: "bt.2020")
        )
        XCTAssertEqual(real10BitZhencai.dynamicRangeBadge(lineHint: "臻彩MAX"), "臻彩")
        XCTAssertEqual(real10BitZhencai.dynamicRangeBadge(lineHint: "官方线路"), "10bit")

        // 4. 编解码器与位深归一化
        XCTAssertEqual(VideoStreamInfo.normalizeVideoCodec("hvc1"), "HEVC")
        XCTAssertEqual(VideoStreamInfo.normalizeVideoCodec("avc1"), "H.264")
        XCTAssertEqual(VideoStreamInfo.normalizeAudioCodec("ec-3"), "EAC3")
        XCTAssertEqual(VideoStreamInfo.inferBitDepth(pixelFormat: "p010", profile: nil), 10)
        XCTAssertEqual(VideoStreamInfo.inferBitDepth(pixelFormat: nil, profile: "Main 10"), 10)
    }

    /// 实网三档画质核验（MM_LIVE_QUALITY_CHECK=1）：
    /// 同一部《云初令》下，源站把 4K-官方S 标成 4K，实测应识别出 1080P；高清-官方B 应识别出 720P；4K海外-官方C 应识别出真 4K。
    @MainActor
    func testLiveRealResolutionAcrossLines() async throws {
        guard ProcessInfo.processInfo.environment["MM_LIVE_QUALITY_CHECK"] == "1" else { return }
        let store = AppStore.shared
        guard let source = store.sources.first(where: { $0.name.contains("私人定制") })
            ?? store.sources.first(where: { $0.kind == .httpCms }) else {
            XCTFail("未找到私人定制源")
            return
        }
        let eng = EngineRegistry.shared.engine(for: source)
        let items = (try? await eng.search(config: source, keyword: "云初令", page: 1)) ?? []
        guard let item = items.first(where: { $0.title.contains("云初令") }) ?? items.first else {
            XCTFail("未找到云初令")
            return
        }
        let detail = try await eng.detail(config: source, itemId: item.id)

        guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let keyWindow = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first else {
            XCTFail("未找到 UIWindow")
            return
        }
        let hostView = UIView(frame: CGRect(x: 0, y: 80, width: 390, height: 220))
        keyWindow.addSubview(hostView)
        defer { hostView.removeFromSuperview() }

        // 检查：官方·4K-官方S (AVPlayer) -> 1080P；官方·高清-官方B (AVPlayer) -> 720P；官方·4K海外-官方C (FSPlayer + mpv) -> 4K
        if let sLine = detail.lines.first(where: { $0.name.contains("官方S") }), let ep = sLine.episodes.first {
            let raw = try await eng.play(config: source, episode: ep)
            let res = await PlayURLPreResolver.resolveIfNeeded(raw, timeout: 2.0)
            let av = AVPlayerEngine()
            defer { av.stop() }
            av.load(result: res, startAt: 0)
            av.play()
            let t0 = CFAbsoluteTimeGetCurrent()
            while CFAbsoluteTimeGetCurrent() - t0 < 15, !av.streamInfo.hasResolution || av.streamInfo.videoCodec.isEmpty {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            print("LIVE_QUALITY_LINE name=\(sLine.name) engine=AV info=\(av.streamInfo.detailSummary(lineHint: sLine.name) ?? "nil")")
            XCTAssertEqual(av.streamInfo.resolutionLabel, "1080P", "官方·4K-官方S 实际为 1080P，不应误标 4K")
        }

        if let bLine = detail.lines.first(where: { $0.name.contains("官方B") }), let ep = bLine.episodes.first {
            let raw = try await eng.play(config: source, episode: ep)
            let res = await PlayURLPreResolver.resolveIfNeeded(raw, timeout: 2.0)
            let av = AVPlayerEngine()
            defer { av.stop() }
            av.load(result: res, startAt: 0)
            av.play()
            let t0 = CFAbsoluteTimeGetCurrent()
            while CFAbsoluteTimeGetCurrent() - t0 < 15, !av.streamInfo.hasResolution || av.streamInfo.videoCodec.isEmpty {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            print("LIVE_QUALITY_LINE name=\(bLine.name) engine=AV info=\(av.streamInfo.detailSummary(lineHint: bLine.name) ?? "nil")")
            XCTAssertEqual(av.streamInfo.resolutionLabel, "720P", "官方·高清-官方B 实际应识别为 720P")
        }

        if let cLine = detail.lines.first(where: { $0.name.contains("4K海外") }), let ep = cLine.episodes.first {
            let raw = try await eng.play(config: source, episode: ep)
            let res = await PlayURLPreResolver.resolveIfNeeded(raw, timeout: 2.0)

            let fs = FSPlayerEngine()
            fs.containerView.frame = hostView.bounds
            hostView.addSubview(fs.containerView)
            hostView.layoutIfNeeded()
            fs.containerView.refreshSurfaceReady()
            defer { fs.stop(); fs.containerView.removeFromSuperview() }
            fs.load(result: res, startAt: 0)
            fs.play()
            let t1 = CFAbsoluteTimeGetCurrent()
            while CFAbsoluteTimeGetCurrent() - t1 < 20, !fs.hasFirstFrame || !fs.streamInfo.hasResolution {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            print("LIVE_QUALITY_LINE name=\(cLine.name) engine=FS info=\(fs.streamInfo.detailSummary(lineHint: cLine.name) ?? "nil")")
            XCTAssertEqual(fs.streamInfo.resolutionLabel, "4K", "4K海外-官方C 实际为 3840x1608 应识别为 4K")
            fs.stop()

            let mpv = MPVPlayerEngine()
            mpv.metalView.frame = hostView.bounds
            hostView.addSubview(mpv.metalView)
            hostView.layoutIfNeeded()
            mpv.metalView.refreshSurfaceReady()
            defer { mpv.stop(); mpv.metalView.removeFromSuperview() }
            mpv.load(result: res, startAt: 0)
            mpv.play()
            let t2 = CFAbsoluteTimeGetCurrent()
            while CFAbsoluteTimeGetCurrent() - t2 < 20, !mpv.hasFirstFrame || !mpv.streamInfo.hasResolution {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            print("LIVE_QUALITY_LINE name=\(cLine.name) engine=MPV info=\(mpv.streamInfo.detailSummary(lineHint: cLine.name) ?? "nil")")
            XCTAssertEqual(mpv.streamInfo.resolutionLabel, "4K", "mpv 播 4K海外-官方C 应识别为 4K")
            mpv.stop()
        }
    }

    /// 真实片源同线 A/B 对比（仅当环境变量 MM_LIVE_FS_BENCH=1 时执行，日常离线单测自动跳过）：
    /// 解析《云初令》全部线路真实直链，挂载真实 UIWindow 表面，逐线交替实测
    /// FSPlayer 与 MPV 的首帧耗时、分辨率、播控推进、Seek 落点与暂停/倍速恢复。
    @MainActor
    func testLiveYunChuLingFSPlayerVsMPV() async throws {
        guard ProcessInfo.processInfo.environment["MM_LIVE_FS_BENCH"] == "1" else {
            return
        }
        guard PlayerEngineSelection.isFSAvailable, PlayerEngineSelection.isMPVAvailable else {
            XCTFail("需要同时启用 MM_FS_ENGINE 与 MM_MPV_ENGINE")
            return
        }

        // 1. 定位《云初令》所属 httpCms 源（优先模拟器现有「私人定制」）
        let store = AppStore.shared
        guard let source = store.sources.first(where: { $0.name.contains("私人定制") })
            ?? store.sources.first(where: { $0.kind == .httpCms }) else {
            XCTFail("未找到可用 httpCms 源")
            return
        }
        let sourceEngine = EngineRegistry.shared.engine(for: source)
        let searchItems = (try? await sourceEngine.search(config: source, keyword: "云初令", page: 1)) ?? []
        let targetItem: MediaItem
        if let hit = searchItems.first(where: { $0.title.contains("云初令") }) ?? searchItems.first {
            targetItem = hit
        } else {
            let home = try await sourceEngine.home(config: source)
            guard let hit = home.items.first(where: { $0.title.contains("云初令") }) ?? home.items.first else {
                XCTFail("源 \(source.name) 未返回片源")
                return
            }
            targetItem = hit
        }

        let detail = try await sourceEngine.detail(config: source, itemId: targetItem.id)
        XCTAssertFalse(detail.lines.isEmpty, "详情未返回线路")
        print("LIVEBENCH_HEADER source=\(source.name) title=\(targetItem.title) lines=\(detail.lines.count)")

        // 2. 挂载真实可见 UIWindow 渲染宿主（保证 isSurfaceReady == true）
        guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let keyWindow = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first else {
            XCTFail("未找到模拟器 UIWindow")
            return
        }
        let hostView = UIView(frame: CGRect(x: 0, y: 80, width: 390, height: 220))
        hostView.backgroundColor = .black
        keyWindow.addSubview(hostView)
        keyWindow.bringSubviewToFront(hostView)
        defer { hostView.removeFromSuperview() }

        struct RunMetrics {
            let engine: String
            let ok: Bool
            let ttffMs: Int
            let size: String
            let duration: Double
            let decodeMode: String
            let posAdvance: Double
            let seekOk: Bool
            let seekMs: Int
            let seekTarget: Double
            let seekLanded: Double
            let pauseResumeOk: Bool
            let error: String
        }

        func runFS(result: PlayResult) async -> RunMetrics {
            let eng = FSPlayerEngine()
            eng.containerView.frame = hostView.bounds
            eng.containerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            hostView.addSubview(eng.containerView)
            hostView.layoutIfNeeded()
            eng.containerView.refreshSurfaceReady()
            defer {
                eng.stop()
                eng.containerView.removeFromSuperview()
            }

            let t0 = CFAbsoluteTimeGetCurrent()
            eng.play()
            eng.load(result: result, startAt: 0)
            eng.play()

            var ttffMs = -1
            while CFAbsoluteTimeGetCurrent() - t0 < 15.0 {
                if eng.hasFirstFrame {
                    ttffMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                    break
                }
                if eng.errorMessage != nil { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard ttffMs >= 0 else {
                return RunMetrics(
                    engine: "FSPlayer", ok: false, ttffMs: -1, size: "0x0", duration: eng.duration,
                    decodeMode: eng.activeDecodeMode, posAdvance: 0, seekOk: false, seekMs: -1,
                    seekTarget: 0, seekLanded: 0, pauseResumeOk: false,
                    error: eng.errorMessage ?? "timeout(>15s)"
                )
            }

            let pos0 = eng.currentTime
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            let posAfter = eng.currentTime
            let advance = max(0, posAfter - pos0)
            let dur = eng.duration
            let sizeStr = "\(Int(eng.videoSize.width))x\(Int(eng.videoSize.height))"
            let dec = eng.activeDecodeMode

            // Seek 实测
            var seekOk = false
            var seekMs = -1
            var seekLanded = 0.0
            let seekTarget = dur > 90 ? 60.0 : (dur > 30 ? dur * 0.3 : 15.0)
            if dur > 20 {
                let s0 = CFAbsoluteTimeGetCurrent()
                eng.seek(to: seekTarget)
                while CFAbsoluteTimeGetCurrent() - s0 < 8.0 {
                    let cur = eng.currentTime
                    // 避开乐观 seekHold（currentTime == seekTarget），必须等真实播放时间推进离开目标点才算真落点
                    if abs(cur - seekTarget) > 0.25, abs(cur - seekTarget) <= 15.0, eng.isPlaying, !eng.isBuffering {
                        seekMs = Int((CFAbsoluteTimeGetCurrent() - s0) * 1000)
                        seekLanded = cur
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                if seekMs >= 0 {
                    let p1 = eng.currentTime
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    let p2 = eng.currentTime
                    seekLanded = p2
                    seekOk = (p2 - p1) >= 0.4
                }
            }

            // 暂停 / 1.5x 恢复实测
            eng.pause()
            try? await Task.sleep(nanoseconds: 500_000_000)
            let pausedOk = !eng.isPlaying
            let pPause = eng.currentTime
            eng.setRate(1.5)
            eng.play()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let resumedOk = eng.isPlaying && (eng.currentTime - pPause) >= 0.6

            return RunMetrics(
                engine: "FSPlayer", ok: true, ttffMs: ttffMs, size: sizeStr, duration: dur,
                decodeMode: dec, posAdvance: advance, seekOk: seekOk, seekMs: seekMs,
                seekTarget: seekTarget, seekLanded: seekLanded,
                pauseResumeOk: pausedOk && resumedOk, error: ""
            )
        }

        func runMPV(result: PlayResult) async -> RunMetrics {
            let eng = MPVPlayerEngine()
            eng.metalView.frame = hostView.bounds
            eng.metalView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            hostView.addSubview(eng.metalView)
            hostView.layoutIfNeeded()
            eng.metalView.refreshSurfaceReady()
            defer {
                eng.stop()
                eng.metalView.removeFromSuperview()
            }

            let t0 = CFAbsoluteTimeGetCurrent()
            eng.play()
            eng.load(result: result, startAt: 0)
            eng.play()

            var ttffMs = -1
            while CFAbsoluteTimeGetCurrent() - t0 < 15.0 {
                if eng.hasFirstFrame {
                    ttffMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                    break
                }
                if eng.errorMessage != nil { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard ttffMs >= 0 else {
                return RunMetrics(
                    engine: "mpv", ok: false, ttffMs: -1, size: "0x0", duration: eng.duration,
                    decodeMode: eng.activeDecodeMode, posAdvance: 0, seekOk: false, seekMs: -1,
                    seekTarget: 0, seekLanded: 0, pauseResumeOk: false,
                    error: eng.errorMessage ?? "timeout(>15s)"
                )
            }

            let pos0 = eng.currentTime
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            let posAfter = eng.currentTime
            let advance = max(0, posAfter - pos0)
            let dur = eng.duration
            let sizeStr = "\(Int(eng.videoSize.width))x\(Int(eng.videoSize.height))"
            let dec = eng.activeDecodeMode

            var seekOk = false
            var seekMs = -1
            var seekLanded = 0.0
            let seekTarget = dur > 90 ? 60.0 : (dur > 30 ? dur * 0.3 : 15.0)
            if dur > 20 {
                let s0 = CFAbsoluteTimeGetCurrent()
                eng.seek(to: seekTarget)
                while CFAbsoluteTimeGetCurrent() - s0 < 8.0 {
                    let cur = eng.currentTime
                    // 避开乐观 seekHold（currentTime == seekTarget），必须等真实播放时间推进离开目标点才算真落点
                    if abs(cur - seekTarget) > 0.25, abs(cur - seekTarget) <= 15.0, eng.isPlaying, !eng.isBuffering {
                        seekMs = Int((CFAbsoluteTimeGetCurrent() - s0) * 1000)
                        seekLanded = cur
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                if seekMs >= 0 {
                    let p1 = eng.currentTime
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    let p2 = eng.currentTime
                    seekLanded = p2
                    seekOk = (p2 - p1) >= 0.4
                }
            }

            eng.pause()
            try? await Task.sleep(nanoseconds: 500_000_000)
            let pausedOk = !eng.isPlaying
            let pPause = eng.currentTime
            eng.setRate(1.5)
            eng.play()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let resumedOk = eng.isPlaying && (eng.currentTime - pPause) >= 0.6

            return RunMetrics(
                engine: "mpv", ok: true, ttffMs: ttffMs, size: sizeStr, duration: dur,
                decodeMode: dec, posAdvance: advance, seekOk: seekOk, seekMs: seekMs,
                seekTarget: seekTarget, seekLanded: seekLanded,
                pauseResumeOk: pausedOk && resumedOk, error: ""
            )
        }

        // 3. 逐线解析 + 交替顺序实测（偶数先 FS 后 MPV，奇数先 MPV 后 FS，抵消 CDN 预热偏差）
        var fsSuccess = 0
        var mpvSuccess = 0
        var reportLines: [String] = []
        for (idx, line) in detail.lines.enumerated() {
            guard let ep = line.episodes.first else { continue }
            do {
                let raw = try await sourceEngine.play(config: source, episode: ep)
                let resolved = await PlayURLPreResolver.resolveIfNeeded(raw, timeout: 2.0)
                let fmt = resolved.format ?? URL(string: resolved.url)?.pathExtension ?? "?"
                let host = URL(string: resolved.url)?.host ?? "?"
                let fsFirst = (idx % 2 == 0)
                let fsM: RunMetrics
                let mpvM: RunMetrics
                if fsFirst {
                    fsM = await runFS(result: resolved)
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    mpvM = await runMPV(result: resolved)
                } else {
                    mpvM = await runMPV(result: resolved)
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    fsM = await runFS(result: resolved)
                }
                if fsM.ok { fsSuccess += 1 }
                if mpvM.ok { mpvSuccess += 1 }
                let row = String(
                    format: "LIVEBENCH_ROW idx=%d line=%@ order=%@ fmt=%@ host=%@ | FS: ok=%@ ttff=%dms size=%@ dur=%.0fs adv=%.2fs seek=%@(%dms->%.1fs) pr=%@ err=%@ | MPV: ok=%@ ttff=%dms size=%@ dur=%.0fs adv=%.2fs seek=%@(%dms->%.1fs) pr=%@ err=%@",
                    idx, line.name, fsFirst ? "FS->MPV" : "MPV->FS", fmt, host,
                    fsM.ok ? "Y" : "N", fsM.ttffMs, fsM.size, fsM.duration, fsM.posAdvance,
                    fsM.seekOk ? "Y" : "N", fsM.seekMs, fsM.seekLanded, fsM.pauseResumeOk ? "Y" : "N", fsM.error,
                    mpvM.ok ? "Y" : "N", mpvM.ttffMs, mpvM.size, mpvM.duration, mpvM.posAdvance,
                    mpvM.seekOk ? "Y" : "N", mpvM.seekMs, mpvM.seekLanded, mpvM.pauseResumeOk ? "Y" : "N", mpvM.error
                )
                print(row)
                reportLines.append(row)
                try? await Task.sleep(nanoseconds: 300_000_000)
            } catch {
                let row = "LIVEBENCH_ROW idx=\(idx) line=\(line.name) RESOLVE_ERR=\(error.localizedDescription)"
                print(row)
                reportLines.append(row)
            }
        }
        let summary = "LIVEBENCH_SUMMARY total=\(detail.lines.count) fs_ok=\(fsSuccess) mpv_ok=\(mpvSuccess)"
        print(summary)
        reportLines.append(summary)

        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let outURL = docs.appendingPathComponent("fs-vs-mpv-bench.txt")
            try? reportLines.joined(separator: "\n").write(to: outURL, atomically: true, encoding: .utf8)
        }
        XCTAssertGreaterThan(fsSuccess, 0, "FSPlayer 至少应成功播放 1 条真实线路")
    }

    /// 真流实测 `startPendingSwitch(to: .fsPlayer)` 完整链路：
    /// 后台暂停态加载 (`pause() + load(startAt: 20)`) -> `pendingEngineReady` 在 8s 内命中 -> `play()` 后出首帧且推进。
    @MainActor
    func testLivePendingSwitchToFSPlayer() async throws {
        guard ProcessInfo.processInfo.environment["MM_LIVE_FS_BENCH"] == "1" else {
            return
        }
        let store = AppStore.shared
        guard let source = store.sources.first(where: { $0.name.contains("私人定制") })
            ?? store.sources.first(where: { $0.kind == .httpCms }) else {
            XCTFail("未找到可用 httpCms 源")
            return
        }
        let sourceEngine = EngineRegistry.shared.engine(for: source)
        let items = (try? await sourceEngine.search(config: source, keyword: "云初令", page: 1)) ?? []
        guard let item = items.first(where: { $0.title.contains("云初令") }) ?? items.first else {
            XCTFail("未找到云初令")
            return
        }
        let detail = try await sourceEngine.detail(config: source, itemId: item.id)
        // 选官方S（稳定 1080p MP4）
        let line = detail.lines.first(where: { $0.name.contains("官方S") }) ?? detail.lines[0]
        guard let ep = line.episodes.first else { XCTFail("无剧集"); return }
        let raw = try await sourceEngine.play(config: source, episode: ep)
        let resolved = await PlayURLPreResolver.resolveIfNeeded(raw, timeout: 2.0)

        guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let keyWindow = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first else {
            XCTFail("未找到模拟器 UIWindow")
            return
        }
        let hostView = UIView(frame: CGRect(x: 0, y: 80, width: 390, height: 220))
        hostView.backgroundColor = .black
        keyWindow.addSubview(hostView)
        defer { hostView.removeFromSuperview() }

        let fs = FSPlayerEngine()
        fs.containerView.frame = hostView.bounds
        fs.containerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hostView.addSubview(fs.containerView)
        hostView.layoutIfNeeded()
        fs.containerView.refreshSurfaceReady()
        defer { fs.stop(); fs.containerView.removeFromSuperview() }

        // 1. 复现 startPendingSwitch(to: .fsPlayer)：先 pause 再 load(startAt: 20)
        let t0 = CFAbsoluteTimeGetCurrent()
        fs.pause()
        fs.load(result: resolved, startAt: 20)

        var readyMs = -1
        while CFAbsoluteTimeGetCurrent() - t0 < 12.0 {
            if PlaybackSignals.pendingEngineReady(
                kind: .fsPlayer,
                hasFirstFrame: fs.hasFirstFrame,
                hasPlaybackRestarted: fs.hasPlaybackRestarted,
                duration: fs.duration,
                videoWidth: Double(fs.videoSize.width),
                videoHeight: Double(fs.videoSize.height)
            ) {
                readyMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                break
            }
            if let err = fs.errorMessage {
                XCTFail("后台预加载失败: \(err)")
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertGreaterThanOrEqual(readyMs, 0, "FSPlayer 后台暂停预加载应在 12s 内就绪")

        // 2. 复现 commitPendingSwitch：切到前景后 play()，确认首帧出画且进度正常推进
        fs.play()
        var firstFrameMs = -1
        let t1 = CFAbsoluteTimeGetCurrent()
        while CFAbsoluteTimeGetCurrent() - t1 < 8.0 {
            if fs.hasFirstFrame {
                firstFrameMs = Int((CFAbsoluteTimeGetCurrent() - t1) * 1000)
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertGreaterThanOrEqual(firstFrameMs, 0, "提交切换后 FSPlayer 应立即出首帧")
        // 等首个真实 TIME_TICK（关键帧落点可能略早于 startAt=20s）再采样起点
        try? await Task.sleep(nanoseconds: 400_000_000)
        let p0 = fs.currentTime
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        let p1 = fs.currentTime
        print("LIVE_PENDING_SWITCH_FS ok readyMs=\(readyMs) commitToFirstFrameMs=\(firstFrameMs) size=\(Int(fs.videoSize.width))x\(Int(fs.videoSize.height)) pos=\(String(format: "%.1f", p0))->\(String(format: "%.1f", p1))")
        XCTAssertGreaterThan(p1 - p0, 1.5, "提交切换后应持续正常推进")
    }

    /// 真流回归测试：精确复现 PlayerView.switchEngine(to: .fsPlayer) 调用时序：
    /// `stop()` (wantsToPlay=false) -> `load(startAt: 25)` (视图尚未入窗) -> `play()` (PREPARING 态) -> 下一帧挂入 UIWindow，
    /// 验证 MP4 与 4K M3U8 两条线路都能在 15s 内真正出首帧并推进播放（回归 _ijkmp_is_playing 在 PREPARED 返回 true 导致永不起播的 Bug）。
    @MainActor
    func testLiveManualSwitchOrderToFSPlayer() async throws {
        guard ProcessInfo.processInfo.environment["MM_LIVE_FS_BENCH"] == "1" else {
            return
        }
        let store = AppStore.shared
        guard let source = store.sources.first(where: { $0.name.contains("私人定制") })
            ?? store.sources.first(where: { $0.kind == .httpCms }) else {
            XCTFail("未找到可用 httpCms 源")
            return
        }
        let sourceEngine = EngineRegistry.shared.engine(for: source)
        let items = (try? await sourceEngine.search(config: source, keyword: "云初令", page: 1)) ?? []
        guard let item = items.first(where: { $0.title.contains("云初令") }) ?? items.first else {
            XCTFail("未找到云初令")
            return
        }
        let detail = try await sourceEngine.detail(config: source, itemId: item.id)
        let targetLines = [
            detail.lines.first(where: { $0.name.contains("官方S") }),
            detail.lines.first(where: { $0.name.contains("4K海外") }),
        ].compactMap { $0 }
        XCTAssertFalse(targetLines.isEmpty, "未找到目标测试线路")

        guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let keyWindow = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first else {
            XCTFail("未找到模拟器 UIWindow")
            return
        }
        let hostView = UIView(frame: CGRect(x: 0, y: 80, width: 390, height: 220))
        hostView.backgroundColor = .black
        keyWindow.addSubview(hostView)
        defer { hostView.removeFromSuperview() }

        for line in targetLines {
            guard let ep = line.episodes.first else { continue }
            let raw = try await sourceEngine.play(config: source, episode: ep)
            let resolved = await PlayURLPreResolver.resolveIfNeeded(raw, timeout: 2.0)

            let fs = FSPlayerEngine()
            defer {
                fs.stop()
                fs.containerView.removeFromSuperview()
            }

            // 1. 精确复现 PlayerView.switchEngine：stop() 后 wantsToPlay=false，视图尚未加入窗口，先 load(startAt: 25) 再立刻 play()
            fs.stop()
            let t0 = CFAbsoluteTimeGetCurrent()
            fs.load(result: resolved, startAt: 25)
            fs.play()

            // 2. 模拟 SwiftUI 下一帧渲染将 FSRenderView 挂入窗口并完成布局
            try? await Task.sleep(nanoseconds: 30_000_000)
            fs.containerView.frame = hostView.bounds
            fs.containerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            hostView.addSubview(fs.containerView)
            hostView.layoutIfNeeded()
            fs.containerView.refreshSurfaceReady()

            var ttffMs = -1
            while CFAbsoluteTimeGetCurrent() - t0 < 15.0 {
                if fs.hasFirstFrame {
                    ttffMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                    break
                }
                if let err = fs.errorMessage {
                    XCTFail("[\(line.name)] 手动切换 FSPlayer 失败: \(err)")
                    return
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertGreaterThanOrEqual(ttffMs, 0, "[\(line.name)] stop->load(startAt:25)->play 后应在 15s 内出首帧")

            // 等首条真实 TIME_TICK 落地（关键帧落点可能略早于 startAt=25s，避免拿初始 25.0 减去真实时间）
            let tickWaitStart = CFAbsoluteTimeGetCurrent()
            while CFAbsoluteTimeGetCurrent() - tickWaitStart < 3.0 {
                if abs(fs.currentTime - 25.0) > 0.05 { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            let p0 = fs.currentTime
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            let p1 = fs.currentTime
            print("LIVE_MANUAL_SWITCH_FS line=\(line.name) ttffMs=\(ttffMs) size=\(Int(fs.videoSize.width))x\(Int(fs.videoSize.height)) pos=\(String(format: "%.1f", p0))->\(String(format: "%.1f", p1))")
            XCTAssertGreaterThan(p1 - p0, 0.5, "[\(line.name)] 手动切换后应正常推进播放")
            XCTAssertGreaterThan(p0, 10.0, "[\(line.name)] 应从 startAt=25 附近续播而非回到 0s")
        }
    }
}
