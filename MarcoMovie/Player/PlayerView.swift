import AVKit
import Combine
import MediaPlayer
import Photos
import SwiftUI
import UniformTypeIdentifiers

/// 播放页（双引擎）。
///
/// 选引擎：`PlayerEngineSelection` 按 format/URL 后缀自动选——
/// m3u8/mp4 走 AVPlayer（`AVPlayerViewController` 提供 PiP/AirPlay/
/// 系统控件），mkv/flv/avi/ts 等 AVPlayer 不支持的走 mpv
/// （CAMetalLayer + MoltenVK 渲染，本页提供播放/暂停/进度条控件）。
/// 顶栏菜单可手动切换引擎，切换保留当前进度与播放意图；
/// 某引擎失败时错误卡提供切到另一引擎的入口。
struct PlayerView: View {
    /// 片名（弹幕/字幕搜索关键词）；title 为「片名 集名」展示名。
    let mediaTitle: String
    /// 续播点（秒），0 = 从头。
    let resumePosition: Double
    /// 进度回写（episodeTitle, position, duration），播放中每 5 秒及离开时调用。
    let onProgress: ((String, Double, Double) -> Void)?
    /// 下一集（详情页传入；无选集上下文时的兜底连播）。
    var onNextEpisode: (() -> Void)? = nil
    var hasNextEpisode: Bool = false
    /// 选集/线路上下文（详情页传入全部线路与当前集，播放器内抽屉切换）。
    var lines: [PlayLine] = []
    var initialLineIndex: Int = 0
    var initialEpisodeTitle: String = ""
    /// 解析某线路某集的播放直链（详情页经引擎解析并记录历史）。
    var onResolveEpisode: ((PlayLine, PlayEpisode) async throws -> PlayResult)? = nil
    /// 播放开始后通知详情页预解析下一集（零等待连播）。
    var onPreloadNextEpisode: ((PlayLine, PlayEpisode) -> Void)? = nil
    /// 从小窗移交的已加载会话标志（true 时直接接管不断流）。
    private let reusingLoadedPlayback: Bool

    @State private var title: String
    @State private var result: PlayResult
    @State private var currentLineIndex: Int
    @State private var currentEpisodeTitle: String
    @State private var resolvingEpisodeId: String?

    @StateObject private var ownedSession: PlayerSession
    @ObservedObject private var avEngine: AVPlayerEngine
    @ObservedObject private var mpvEngine: MPVPlayerEngine
    @State private var kind: PlayerEngineKind
    @Environment(\.dismiss) private var dismiss
    @State private var didLoad = false
    @State private var didAutoFallback = false
    @State private var didPreloadNextForEpisode = false
    @State private var fallbackWatchdog: Task<Void, Never>?
    @State private var danmakuTask: Task<Void, Never>?
    @State private var isPictureInPictureActive = false
    @State private var isViewVisible = false
    @State private var showResumeToast = false
    /// 抽屉内浏览的线路（与正在播放的 currentLineIndex 分离，
    /// 只切 pill 浏览不影响下一集计算，选中剧集成功后才同步）。
    @State private var drawerLineIndex: Int
    /// 抽屉右滑关闭的跟手偏移。
    @State private var drawerDragOffset: CGFloat = 0
    @State private var aspect: PlayerAspectMode = .fit
    @State private var subtitleCues: [SubtitleCue] = []
    @State private var subtitleOffset: Double = 0
    @State private var danmakuItems: [DanmakuItem] = []
    @State private var danmakuOn = false
    @State private var showSubtitleImporter = false
    @State private var showDanmakuImporter = false
    @State private var showTracks = false
    @State private var showEpisodes = false
    /// 当前是否横屏（GeometryReader 同步），驱动旋转布局动画。
    @State private var isLandscapeLayout = false
    @State private var showDanmakuSearch = false
    @State private var showSubtitleSearch = false
    @State private var showCast = false
    @StateObject private var caster = DLNACaster()
    @State private var sleepTask: DispatchWorkItem?
    @State private var toast: String?
    @State private var skipMarks = SkipMarks()
    @State private var didSkipIntro = false
    @State private var pipController: AVPictureInPictureController?

    private static let rateOptions: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    private static let rateDefaultsKey = "mm.playbackRate"
    private let progressTimer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    init(title: String,
         result: PlayResult,
         resumePosition: Double = 0,
         onProgress: ((String, Double, Double) -> Void)? = nil,
         mediaTitle: String? = nil,
         onNextEpisode: (() -> Void)? = nil,
         hasNextEpisode: Bool = false,
         lines: [PlayLine] = [],
         initialLineIndex: Int = 0,
         initialEpisodeTitle: String = "",
         onResolveEpisode: ((PlayLine, PlayEpisode) async throws -> PlayResult)? = nil,
         session: PlayerSession? = nil,
         reusingLoadedPlayback: Bool = false,
         onPreloadNextEpisode: ((PlayLine, PlayEpisode) -> Void)? = nil) {
        self.mediaTitle = mediaTitle ?? title
        self.resumePosition = resumePosition
        self.onProgress = onProgress
        self.onNextEpisode = onNextEpisode
        self.hasNextEpisode = hasNextEpisode
        self.lines = lines
        self.initialLineIndex = initialLineIndex
        self.initialEpisodeTitle = initialEpisodeTitle
        self.onResolveEpisode = onResolveEpisode
        self.onPreloadNextEpisode = onPreloadNextEpisode
        self.reusingLoadedPlayback = reusingLoadedPlayback
        let resolvedSession = session ?? PlayerSession()
        _ownedSession = StateObject(wrappedValue: resolvedSession)
        _avEngine = ObservedObject(wrappedValue: resolvedSession.avEngine)
        _mpvEngine = ObservedObject(wrappedValue: resolvedSession.mpvEngine)
        _title = State(initialValue: title)
        _result = State(initialValue: result)
        _currentLineIndex = State(initialValue: initialLineIndex)
        _drawerLineIndex = State(initialValue: initialLineIndex)
        _currentEpisodeTitle = State(initialValue: initialEpisodeTitle)
        let initialKind: PlayerEngineKind
        if reusingLoadedPlayback, resolvedSession.activeURL == result.url,
           let active = resolvedSession.activeKind {
            initialKind = active
        } else {
            initialKind = PlayerEngineSelection.preferredKind(for: result)
        }
        _kind = State(initialValue: initialKind)
    }

    /// 当前线路内下一集（选集上下文优先，无上下文用详情页传入的 hasNextEpisode）。
    private var nextEpisode: PlayEpisode? {
        guard lines.indices.contains(currentLineIndex) else { return nil }
        let episodes = lines[currentLineIndex].episodes
        guard let idx = episodes.firstIndex(where: { $0.title == currentEpisodeTitle }),
              idx + 1 < episodes.count else { return nil }
        return episodes[idx + 1]
    }
    private var effectiveHasNext: Bool { nextEpisode != nil || hasNextEpisode }

    static func formatTime(_ seconds: Double) -> String {
        let total = max(Int(seconds), 0)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s)
                     : String(format: "%d:%02d", m, s)
    }

    // MARK: - 当前引擎状态（UI 统一读这里）

    private var isPlaying: Bool { kind == .avPlayer ? avEngine.isPlaying : mpvEngine.isPlaying }
    private var currentTime: Double { kind == .avPlayer ? avEngine.currentTime : mpvEngine.currentTime }
    private var duration: Double { kind == .avPlayer ? avEngine.duration : mpvEngine.duration }
    private var isBuffering: Bool { kind == .avPlayer ? avEngine.isBuffering : mpvEngine.isBuffering }
    private var errorMessage: String? { kind == .avPlayer ? avEngine.errorMessage : mpvEngine.errorMessage }
    private var rate: Float { kind == .avPlayer ? avEngine.rate : mpvEngine.rate }

    var body: some View {
        GeometryReader { geo in
        ZStack {
            Color.black
                .ignoresSafeArea()

            if kind == .avPlayer {
                PlayerControllerRepresentable(player: avEngine.player, aspect: aspect, onPiPController: { pipController = $0 }) { active in
                    isPictureInPictureActive = active
                    // PiP 结束且播放页已离开时才暂停，避免 PiP 播放被 onDisappear 打断。
                    if !active && !isViewVisible {
                        avEngine.pause()
                    }
                }
                .ignoresSafeArea()
            } else {
                MPVRenderView(engine: mpvEngine)
                    .ignoresSafeArea()
            }

            if danmakuOn && !danmakuItems.isEmpty {
                DanmakuOverlay(items: danmakuItems, currentTime: currentTime)
                    .ignoresSafeArea()
            }
            if !subtitleCues.isEmpty {
                SubtitleOverlay(cues: subtitleCues, currentTime: currentTime, offset: subtitleOffset)
                    .ignoresSafeArea()
            }

            PlayerControlsOverlay(
                title: title,
                isPlaying: isPlaying,
                currentTime: currentTime,
                duration: duration,
                rate: rate,
                engineName: kind.displayName,
                onTogglePlay: { isPlaying ? pauseCurrent() : playCurrent() },
                onSeek: { seek(to: $0) },
                onSetRate: { setRate($0) },
                onSwitchEngine: { switchEngine(to: otherKind) },
                onClose: { closePlayer() },
                bufferedTime: kind == .avPlayer ? avEngine.bufferedTime : mpvEngine.bufferedTime,
                hasNext: effectiveHasNext,
                onNext: { playNextEpisode() },
                aspectLabel: aspect.rawValue,
                onCycleAspect: { cycleAspect() },
                onScreenshot: { takeScreenshot() },
                onToggleDanmaku: { toggleDanmaku() },
                danmakuOn: danmakuOn,
                onOpenSubtitle: { showSubtitleImporter = true },
                onOpenTracks: { refreshTracks(); showTracks = true },
                onSleepTimer: { setSleepTimer(minutes: $0) },
                onMarkIntro: { markIntro() },
                onMarkOutro: { markOutro() },
                onPictureInPicture: { pipController?.startPictureInPicture() },
                onOpenEpisodes: lines.isEmpty ? nil : { openEpisodes() },
                onCast: { showCast = true },
                onSearchDanmaku: { showDanmakuSearch = true },
                onSearchSubtitle: { showSubtitleSearch = true },
                hasError: errorMessage != nil
            )

            // 选集右侧抽屉（压在控制层之上、toast 之下：解析失败提示仍可见）
            // 必须常驻渲染、靠 offset 位移滑入滑出：此前条件插入整个
            // GeometryReader 容器，子视图的 .transition(.move) 不触发，
            // 只剩系统默认淡入淡出，用户看不到右滑。
            if !lines.isEmpty {
                episodeDrawerOverlay
            }

            if showResumeToast {
                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        Text("已续播至 \(Self.formatTime(resumePosition))")
                            .font(.subheadline)
                            .foregroundStyle(.white)
                        Button("从头播放") {
                            seek(to: 0)
                            withMMAnimation(MMDesign.Motion.fade) { showResumeToast = false }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.65), in: Capsule())
                    .padding(.bottom, 168)
                }
                .transition(.mmFloatUp)
                .allowsHitTesting(true)
            }

            if let toast {
                VStack {
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .mmPlayerGlass(radius: 20)
                        .padding(.top, 56)
                    Spacer()
                }
                .transition(.mmFloatUp)
                .allowsHitTesting(false)
            }

            if isBuffering && errorMessage == nil {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.4)
                    .transition(.opacity)
            }

            if let errorMessage = errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(.white)
                    Text("播放失败")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(errorMessage)
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button {
                            loadCurrent(startAt: currentTime)
                            playCurrent()
                        } label: {
                            Text("重试")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.black)
                                .frame(height: 46)
                                .padding(.horizontal, 28)
                                .background(.white, in: Capsule())
                        }
                        .buttonStyle(MMPressStyle())
                        Button {
                            switchEngine(to: otherKind)
                        } label: {
                            Text("切换 \(otherKind.displayName)")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(height: 46)
                                .padding(.horizontal, 24)
                                .mmPlayerGlass(radius: 23)
                        }
                        .buttonStyle(MMPressStyle())
                    }
                }
                .padding(24)
                .mmPlayerGlass(radius: MMDesign.Radius.card)
                .padding(.horizontal, 32)
                .transition(.mmStateSwap)
            }
        }
        // 进/退全屏旋转动画：方向变化时整层布局（控制栏/抽屉/浮层）
        // 以 rotation 曲线平滑重排，与系统几何旋转同节奏，不硬跳。
        .mmAnimation(MMDesign.Motion.rotation, value: isLandscapeLayout)
        .mmAnimation(MMDesign.Motion.drawer, value: showEpisodes)
        .mmAnimation(MMDesign.Motion.spring, value: showResumeToast)
        .mmAnimation(MMDesign.Motion.spring, value: toast)
        .mmAnimation(MMDesign.Motion.fade, value: isBuffering)
        .mmAnimation(MMDesign.Motion.spring, value: errorMessage)
        .onChange(of: geo.size.width > geo.size.height) { landscape in
            withMMAnimation(MMDesign.Motion.rotation) { isLandscapeLayout = landscape }
        }
        .onAppear { isLandscapeLayout = geo.size.width > geo.size.height }
        }
        .onAppear {
            // 全屏播放页默认强制横屏（点小窗全屏/继续播放都应横屏）。
            // 延迟到 fullScreenCover 呈现动画结束后再请求旋转：
            // 呈现期间发几何请求会被系统合并成瞬间跳变，看不到旋转动画。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                if isViewVisible { OrientationManager.forceLandscape() }
            }
            if ProcessInfo.processInfo.arguments.contains("player-drawer") { openEpisodes() }
            isViewVisible = true
            // onAppear 在 PiP/全屏返回时也会触发，只首次 load，避免进度被重置。
            guard !didLoad else { return }
            didLoad = true
            let savedRate = UserDefaults.standard.float(forKey: Self.rateDefaultsKey)
            if savedRate > 0 {
                avEngine.setRate(savedRate)
                mpvEngine.setRate(savedRate)
            }
            skipMarks = SkipMarkStore.marks(for: title)
            let canReuse = reusingLoadedPlayback
                && ownedSession.activeURL == result.url
                && ownedSession.activeKind == kind
            if canReuse {
                AppLogger.shared.log("PLAYER", "小窗→全屏无缝接管 \(kind.displayName) (零重载)")
                if !isPlaying { playCurrent() }
            } else {
                AppLogger.shared.log("PLAYER", "自动选引擎 \(kind.displayName) format=\(result.format ?? "未知")")
                let effectiveStart: Double
                if skipMarks.introEnd > 0 && resumePosition < skipMarks.introEnd {
                    effectiveStart = skipMarks.introEnd
                    didSkipIntro = true
                    showToast("已自动跳过片头")
                } else {
                    effectiveStart = resumePosition
                }
                loadCurrent(startAt: effectiveStart)
                playCurrent()
                scheduleFallbackWatchdog()
                if resumePosition > 0 && !didSkipIntro {
                    withMMAnimation(MMDesign.Motion.spring) { showResumeToast = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        withMMAnimation(MMDesign.Motion.fade) { showResumeToast = false }
                    }
                }
            }
            loadSourceDanmakuDeferred()
        }
        .onChange(of: isPlaying) { playing in
            if playing {
                fallbackWatchdog?.cancel()
                fallbackWatchdog = nil
                triggerNextEpisodePreloadIfNeeded()
            }
        }
        .onChange(of: errorMessage) { msg in
            guard msg != nil, isViewVisible, !didAutoFallback,
                  PlayerEngineSelection.isMPVAvailable else { return }
            fallbackWatchdog?.cancel()
            fallbackWatchdog = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled, isViewVisible, errorMessage != nil, !didAutoFallback else { return }
                didAutoFallback = true
                switchEngine(to: otherKind, isAutoFallback: true)
            }
        }
        .onDisappear {
            fallbackWatchdog?.cancel()
            fallbackWatchdog = nil
            danmakuTask?.cancel()
            danmakuTask = nil
            OrientationManager.restorePortrait()
            isViewVisible = false
            reportProgress()
            // PiP 播放中离开页面不暂停；PiP 结束回调会负责暂停。mpv 无 PiP，直接暂停。
            if kind == .mpv {
                mpvEngine.pause()
            } else if !isPictureInPictureActive {
                avEngine.pause()
            }
        }
        .onReceive(progressTimer) { _ in
            if isPlaying {
                reportProgress()
                checkSkipMarks()
                updateNowPlaying()
            }
        }
        .fileImporter(isPresented: $showSubtitleImporter,
                      allowedContentTypes: [.item]) { result in
            importSubtitle(result)
        }
        .fileImporter(isPresented: $showDanmakuImporter,
                      allowedContentTypes: [.item]) { result in
            importDanmaku(result)
        }
        .sheet(isPresented: $showTracks) { tracksSheet }
        .sheet(isPresented: $showDanmakuSearch) { danmakuSearchSheet }
        .sheet(isPresented: $showSubtitleSearch) { subtitleSearchSheet }
        .sheet(isPresented: $showCast) { castSheet }
    }

    // MARK: - 引擎调度

    private var otherKind: PlayerEngineKind { kind == .avPlayer ? .mpv : .avPlayer }

    private func loadCurrent(startAt: Double) {
        ownedSession.activeURL = result.url
        ownedSession.activeKind = kind
        switch kind {
        case .avPlayer:
            mpvEngine.pause()
            avEngine.load(result: result, startAt: startAt)
        case .mpv:
            avEngine.pause()
            mpvEngine.load(result: result, startAt: startAt)
        }
    }

    private func scheduleFallbackWatchdog() {
        fallbackWatchdog?.cancel()
        guard PlayerEngineSelection.isMPVAvailable, !didAutoFallback else { return }
        let expectedURL = result.url
        fallbackWatchdog = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            guard !Task.isCancelled, isViewVisible,
                  result.url == expectedURL,
                  !isPlaying, !didAutoFallback else { return }
            didAutoFallback = true
            AppLogger.shared.log("PLAYER", "7s 首帧看门狗触发，自动切换 -> \(otherKind.displayName)")
            switchEngine(to: otherKind, isAutoFallback: true)
        }
    }

    private func triggerNextEpisodePreloadIfNeeded() {
        guard !didPreloadNextForEpisode,
              let next = nextEpisode,
              lines.indices.contains(currentLineIndex) else { return }
        didPreloadNextForEpisode = true
        onPreloadNextEpisode?(lines[currentLineIndex], next)
    }

    private func playCurrent() {
        switch kind {
        case .avPlayer: avEngine.play()
        case .mpv: mpvEngine.play()
        }
    }

    private func pauseCurrent() {
        switch kind {
        case .avPlayer: avEngine.pause()
        case .mpv: mpvEngine.pause()
        }
    }

    private func seek(to seconds: Double) {
        switch kind {
        case .avPlayer: avEngine.seek(to: seconds)
        case .mpv: mpvEngine.seek(to: seconds)
        }
    }

    private func setRate(_ newRate: Float) {
        avEngine.setRate(newRate)
        mpvEngine.setRate(newRate)
    }

    /// 切换引擎：保留进度与播放意图，旧引擎暂停。
    private func switchEngine(to newKind: PlayerEngineKind, isAutoFallback: Bool = false) {
        guard newKind != kind else { return }
        fallbackWatchdog?.cancel()
        let position = currentTime
        let wasPlaying = isPlaying || errorMessage != nil || isAutoFallback
        switch kind {
        case .avPlayer: avEngine.pause()
        case .mpv: mpvEngine.pause()
        }
        kind = newKind
        AppLogger.shared.log("PLAYER", "\(isAutoFallback ? "自动兜底" : "手动")切换引擎 -> \(newKind.displayName) at=\(Int(position))s")
        if isAutoFallback {
            showToast("已自动切换至 \(newKind.displayName)")
        }
        loadCurrent(startAt: position)
        if wasPlaying {
            playCurrent()
        }
    }

    // MARK: - 安卓还原扩展

    private func showToast(_ text: String) {
        withMMAnimation(MMDesign.Motion.spring) { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if toast == text { withMMAnimation(MMDesign.Motion.fade) { toast = nil } }
        }
    }

    private func cycleAspect() {
        aspect = aspect.next
        mpvEngine.setAspect(aspect)
        showToast(aspect.rawValue)
    }

    /// 源自带弹幕延迟拉取 + 后台解析，避免在首帧抢带宽和主线程 CPU。
    private func loadSourceDanmakuDeferred() {
        danmakuTask?.cancel()
        guard let raw = result.danmakuURL, let url = URL(string: raw) else {
            danmakuItems = []
            danmakuOn = false
            return
        }
        let fileName = url.lastPathComponent
        danmakuTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return }
            guard !Task.isCancelled else { return }
            let items = DanmakuParser.parse(data: data, fileName: fileName)
            await MainActor.run {
                guard result.danmakuURL == raw else { return }  // 已切集则丢弃
                danmakuItems = items
                danmakuOn = !items.isEmpty
                if !items.isEmpty {
                    showToast("弹幕已加载 \(items.count) 条")
                }
                AppLogger.shared.log("PLAYER", "源弹幕拉取 \(items.count) 条")
            }
        }
    }

    private func toggleDanmaku() {
        if danmakuItems.isEmpty {
            showDanmakuSearch = true
        } else {
            danmakuOn.toggle()
            showToast(danmakuOn ? "弹幕已开启" : "弹幕已关闭")
        }
    }

    private func importSubtitle(_ result: Result<URL, Error>) {
        guard case .success(let url) = result,
              url.startAccessingSecurityScopedResource() else { return }
        defer { url.stopAccessingSecurityScopedResource() }
        guard let data = try? Data(contentsOf: url) else { return }
        subtitleCues = SubtitleParser.parse(data: data, fileName: url.lastPathComponent)
        showToast(subtitleCues.isEmpty ? "字幕解析失败" : "字幕已加载 \(subtitleCues.count) 条")
    }

    private func importDanmaku(_ result: Result<URL, Error>) {
        guard case .success(let url) = result,
              url.startAccessingSecurityScopedResource() else { return }
        defer { url.stopAccessingSecurityScopedResource() }
        guard let data = try? Data(contentsOf: url) else { return }
        danmakuItems = DanmakuParser.parse(data: data, fileName: url.lastPathComponent)
        danmakuOn = !danmakuItems.isEmpty
        showToast(danmakuItems.isEmpty ? "弹幕解析失败" : "已加载弹幕 \(danmakuItems.count) 条")
    }

    private func refreshTracks() {
        if kind == .avPlayer { avEngine.refreshTracks() } else { mpvEngine.refreshTracks() }
    }

    private var tracksSheet: some View {
        NavigationStack {
            MMFormPage(bottomInset: 32) {
                let tracks = kind == .avPlayer ? avEngine.tracks : mpvEngine.tracks
                MMFormSection(title: "音轨 / 字幕轨") {
                    if tracks.isEmpty {
                        Text("当前媒体没有可切换的音轨/字幕轨")
                            .foregroundColor(MMDesign.textSecondary)
                            .mmFormRow()
                    }
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        if index > 0 { MMFormDivider() }
                        Button {
                            if kind == .avPlayer { avEngine.selectTrack(track) }
                            else { mpvEngine.selectTrack(track) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: track.kind == .audio ? "waveform" : "captions.bubble")
                                    .font(.system(size: 17))
                                    .frame(width: 28)
                                Text(track.title)
                                Spacer()
                                if track.selected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 14, weight: .semibold))
                                }
                            }
                            .mmFormRow()
                        }
                        .buttonStyle(MMPressStyle(scale: 0.99))
                    }
                }
                MMFormSection(title: "外挂字幕偏移") {
                    HStack {
                        Button("-0.5s") { subtitleOffset -= 0.5 }
                        Spacer()
                        Text(String(format: "%+.1fs", subtitleOffset)).monospacedDigit()
                        Spacer()
                        Button("+0.5s") { subtitleOffset += 0.5 }
                    }
                    .mmFormRow()
                }
            }
            .navigationTitle("音轨 / 字幕轨")
            .mmNavigationBar()
        }
        .presentationDetents([.medium])
    }

    private func takeScreenshot() {
        let save: (Data?) -> Void = { data in
            guard let data, let image = UIImage(data: data) else {
                showToast("截图失败"); return
            }
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized || status == .limited else {
                    DispatchQueue.main.async { showToast("没有相册权限") }; return
                }
                PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAsset(from: image)
                } completionHandler: { ok, _ in
                    DispatchQueue.main.async { showToast(ok ? "截图已保存到相册" : "截图保存失败") }
                }
            }
        }
        if kind == .avPlayer { avEngine.captureFrame(completion: save) }
        else { mpvEngine.captureFrame(completion: save) }
    }

    private func setSleepTimer(minutes: Int) {
        sleepTask?.cancel()
        guard minutes > 0 else { showToast("定时关闭已取消"); return }
        let task = DispatchWorkItem { [self] in
            pauseCurrent()
            showToast("定时关闭：已暂停")
        }
        sleepTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(minutes * 60), execute: task)
        showToast("\(minutes) 分钟后暂停")
    }

    private func markIntro() {
        skipMarks.introEnd = currentTime
        SkipMarkStore.save(skipMarks, for: title)
        showToast("已设片头为 \(Self.formatTime(currentTime))")
    }

    private func markOutro() {
        skipMarks.outroStart = currentTime
        SkipMarkStore.save(skipMarks, for: title)
        showToast("已设片尾为当前位置")
    }

    /// 自动跳片头/片尾（安卓同款；片尾触发下一集或暂停）。
    private func checkSkipMarks() {
        if !didSkipIntro, skipMarks.introEnd > 0, currentTime < skipMarks.introEnd {
            didSkipIntro = true
            seek(to: skipMarks.introEnd)
            showToast("已自动跳过片头")
            return
        }
        if skipMarks.outroStart > 0, duration > 0, currentTime >= skipMarks.outroStart {
            skipMarks.outroStart = 0
            if effectiveHasNext {
                showToast("已跳过片尾，切换下一集")
                playNextEpisode()
            } else {
                pauseCurrent()
                showToast("已到片尾")
            }
        }
    }

    /// 锁屏/控制中心信息（安卓后台锁屏听剧对应）。
    private func updateNowPlaying() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0,
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func reportProgress() {
        guard currentTime > 0 else { return }
        onProgress?(currentEpisodeTitle, currentTime, duration)
    }

    // MARK: - 选集 / 线路右侧抽屉（ZStack 玻璃浮层，非 sheet）

    private func playNextEpisode() {
        if let next = nextEpisode, lines.indices.contains(currentLineIndex) {
            selectEpisode(lines[currentLineIndex], next)
        } else {
            onNextEpisode?()
        }
    }

    /// 抽屉内切换线路/剧集：经详情页回调解析直链，成功后换源续播。
    /// 同集换线路自动保留当前进度；切新集自动应用片头跳过点，减少双倍缓冲。
    private func selectEpisode(_ line: PlayLine, _ episode: PlayEpisode) {
        guard let onResolveEpisode, resolvingEpisodeId == nil else { return }
        resolvingEpisodeId = episode.id
        Task {
            do {
                let newResult = try await onResolveEpisode(line, episode)
                reportProgress()
                let isSameEpisode = (episode.title == currentEpisodeTitle)
                let preservedTime = isSameEpisode ? currentTime : 0
                let newKind = PlayerEngineSelection.preferredKind(for: newResult)
                if newKind != kind {
                    pauseCurrent()
                }
                result = newResult
                currentLineIndex = lines.firstIndex(where: { $0.id == line.id }) ?? currentLineIndex
                currentEpisodeTitle = episode.title
                title = "\(mediaTitle) \(episode.title)"
                didAutoFallback = false
                didPreloadNextForEpisode = false
                skipMarks = SkipMarkStore.marks(for: title)
                let startAt: Double
                if !isSameEpisode && skipMarks.introEnd > 0 {
                    startAt = skipMarks.introEnd
                    didSkipIntro = true
                } else {
                    startAt = preservedTime
                    didSkipIntro = isSameEpisode && didSkipIntro
                }
                kind = newKind
                loadCurrent(startAt: startAt)
                playCurrent()
                scheduleFallbackWatchdog()
                loadSourceDanmakuDeferred()
                closeEpisodes()
                showToast(isSameEpisode ? "已切换线路 \(line.name)" : "已切换到 \(episode.title)")
                AppLogger.shared.log("PLAYER", "抽屉切换 \(line.name) \(episode.title) startAt=\(Int(startAt))s")
            } catch {
                showToast("解析失败：\(error.localizedDescription)")
            }
            resolvingEpisodeId = nil
        }
    }

    /// 退出播放页：先旋转回竖屏（动画可见）再关闭呈现。
    /// 此前 restorePortrait 与 dismiss 同帧执行，关闭动画盖住旋转，
    /// 用户看不到退出旋转。横屏时等旋转完成再 dismiss；竖屏直接关。
    private func closePlayer() {
        guard isLandscapeLayout else {
            OrientationManager.restorePortrait()
            dismiss()
            return
        }
        OrientationManager.restorePortrait()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { dismiss() }
    }

    private func openEpisodes() {
        drawerLineIndex = currentLineIndex
        drawerDragOffset = 0
        withMMAnimation(MMDesign.Motion.drawer) { showEpisodes = true }
    }

    private func closeEpisodes() {
        withMMAnimation(MMDesign.Motion.drawer) { showEpisodes = false }
        // drawerDragOffset 不在此清零：右滑关闭时清零会与滑出转场打架，
        // 下次 openEpisodes 插入前重置。
    }

    /// 抽屉当前浏览的线路。
    private var drawerLine: PlayLine? {
        lines.indices.contains(drawerLineIndex) ? lines[drawerLineIndex] : nil
    }

    /// 正在解析的剧集名（抽屉顶部解析中状态条）。
    private var resolvingEpisodeTitle: String? {
        guard let resolvingEpisodeId else { return nil }
        return lines.flatMap { $0.episodes }
            .first(where: { $0.id == resolvingEpisodeId })?.title
    }

    /// 右侧滑入抽屉：暗色遮罩点按关闭 + 玻璃面板右滑跟手关闭。
    /// 紧凑宽度：横屏约 26%（240~280），竖屏约 260，至少留 64pt 遮罩可点区，
    /// 不大面积遮挡画面，选集时仍能看到播放内容。
    private var episodeDrawerOverlay: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            let drawerWidth = min(isLandscape ? max(geo.size.width * 0.26, 240) : 260,
                                  280, max(geo.size.width - 64, 220))
            ZStack(alignment: .trailing) {
                Color.black.opacity(showEpisodes ? 0.45 : 0)
                    .ignoresSafeArea()
                    .onTapGesture { closeEpisodes() }
                    .allowsHitTesting(showEpisodes)
                    .mmAnimation(MMDesign.Motion.drawer, value: showEpisodes)
                episodeDrawerPanel(width: drawerWidth)
                    // 关闭态整块移出右边缘外，打开时滑入；右滑跟手叠加。
                    .offset(x: showEpisodes ? drawerDragOffset : drawerWidth + 30)
                    .allowsHitTesting(showEpisodes)
                    .accessibilityHidden(!showEpisodes)
                    .mmAnimation(MMDesign.Motion.drawer, value: showEpisodes)
            }
        }
    }

    private func episodeDrawerPanel(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("选集")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                    Text(currentEpisodeTitle.isEmpty
                         ? mediaTitle : "\(mediaTitle) · 正在播放 \(currentEpisodeTitle)")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.6))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
                Button {
                    closeEpisodes()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white.opacity(0.85))
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.14))
                        .clipShape(Circle())
                }
                .accessibilityLabel("关闭选集")
            }
            .padding(.horizontal, 14)
            .padding(.top, 13)
            .padding(.bottom, 10)

            // 线路 pill（横滑，只切换浏览线路，不动正在播放的线路）
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Button {
                            withMMAnimation(MMDesign.Motion.snappy) {
                                drawerLineIndex = index
                            }
                        } label: {
                            Text(line.name)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(index == drawerLineIndex
                                                 ? .black : .white.opacity(0.85))
                                .padding(.horizontal, 11)
                                .frame(height: 30)
                                .background(index == drawerLineIndex
                                            ? Color.white : Color.white.opacity(0.14))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
            }
            .padding(.bottom, 10)

            if let resolvingEpisodeTitle {
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.8)
                    Text("正在解析「\(resolvingEpisodeTitle)」…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white.opacity(0.9))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 0.5)
                .padding(.horizontal, 14)

            if let line = drawerLine {
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 52, maximum: 72),
                                                      spacing: 6)],
                                  spacing: 6) {
                            ForEach(line.episodes) { episode in
                                episodeCell(line: line, episode: episode)
                            }
                        }
                        .padding(10)
                    }
                    .onAppear {
                        // 打开时定位到当前集（仅浏览线路即播放线路时），
                        // 略延迟避开滑入转场叠加抖动。
                        guard drawerLineIndex == currentLineIndex,
                              let current = line.episodes.first(
                                where: { $0.title == currentEpisodeTitle })
                        else { return }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            proxy.scrollTo(current.id, anchor: .center)
                        }
                    }
                }
            } else {
                Spacer()
            }
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .mmPlayerGlass(radius: 22)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        // 手势隔离：面板内点按/滑动不穿透到下层控制层手势
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onTapGesture {}
        .simultaneousGesture(drawerDragGesture)
    }

    /// 剧集格：当前集白底黑字 + 播放图标；同集在其他线路时白描边；
    /// 解析中该格转圈、其余格变暗锁定。点当前集直接关抽屉不重解析。
    private func episodeCell(line: PlayLine, episode: PlayEpisode) -> some View {
        let isPlayingEpisode = drawerLineIndex == currentLineIndex
            && episode.title == currentEpisodeTitle
        let isSameEpisodeOtherLine = drawerLineIndex != currentLineIndex
            && episode.title == currentEpisodeTitle
        let isResolving = resolvingEpisodeId == episode.id
        return Button {
            if isPlayingEpisode {
                closeEpisodes()
            } else {
                selectEpisode(line, episode)
            }
        } label: {
            HStack(spacing: 5) {
                if isResolving {
                    ProgressView()
                        .tint(isPlayingEpisode ? .black : .white)
                        .scaleEffect(0.65)
                } else if isPlayingEpisode {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10, weight: .bold))
                }
                Text(episode.title)
                    .font(.system(size: 12.5,
                                  weight: isPlayingEpisode ? .semibold : .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundColor(isPlayingEpisode ? .black : .white)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background(isPlayingEpisode ? Color.white
                        : Color.white.opacity(isResolving ? 0.22 : 0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.white.opacity(isSameEpisodeOtherLine ? 0.65 : 0),
                            lineWidth: 1)
            )
            .opacity(resolvingEpisodeId != nil && !isResolving ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .disabled(resolvingEpisodeId != nil)
        .id(episode.id)
    }

    /// 右滑关闭：横向主导才跟手（竖滑选集列表不受影响），
    /// 过 90pt 或甩出速度够快则关闭，否则弹回。
    private var drawerDragGesture: some Gesture {
        DragGesture(minimumDistance: 16)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                guard dx > 0, abs(dx) > abs(dy) * 1.4 else { return }
                drawerDragOffset = dx
            }
            .onEnded { value in
                let horizontalDominant = value.translation.width > 24
                    && abs(value.translation.width) > abs(value.translation.height) * 1.4
                if drawerDragOffset > 70
                    || (horizontalDominant && value.predictedEndTranslation.width > 180) {
                    closeEpisodes()
                } else {
                    withMMAnimation(MMDesign.Motion.drawer) { drawerDragOffset = 0 }
                }
            }
    }

    // MARK: - 在线弹幕搜索（弹弹Play）

    private var danmakuSearchSheet: some View {
        DanmakuSearchView(keyword: mediaTitle, episodeTitle: currentEpisodeTitle) { items, hit in
            danmakuItems = items
            danmakuOn = !items.isEmpty
            showDanmakuSearch = false
            showToast(items.isEmpty ? "该集暂无弹幕" : "弹幕已加载 \(items.count) 条（\(hit.episodeTitle)）")
        } onImportFile: {
            showDanmakuSearch = false
            showDanmakuImporter = true
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - 在线字幕搜索（assrt / OpenSubtitles）

    private var subtitleSearchSheet: some View {
        SubtitleSearchView(keyword: mediaTitle) { cues in
            subtitleCues = cues
            showSubtitleSearch = false
            showToast(cues.isEmpty ? "字幕解析失败" : "字幕已加载 \(cues.count) 条")
        } onImportFile: {
            showSubtitleSearch = false
            showSubtitleImporter = true
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - DLNA 投屏

    private var castSheet: some View {
        NavigationStack {
            MMFormPage(bottomInset: 32) {
                MMFormSection(footer: "电视/盒子需与手机同一 Wi-Fi。渲染器直接拉取播放直链，源站要求 Referer/Cookie 时可能拉不到，可改用 AirPlay。") {
                    Button {
                        caster.scan()
                    } label: {
                        HStack(spacing: 12) {
                            if caster.scanning { ProgressView().scaleEffect(0.8) }
                            Text(caster.scanning ? "正在发现设备…" : "扫描投屏设备")
                            Spacer(minLength: 0)
                        }
                        .mmFormRow()
                    }
                    .buttonStyle(MMPressStyle(scale: 0.99))
                    .disabled(caster.scanning)
                    if !caster.statusText.isEmpty {
                        MMFormDivider()
                        Text(caster.statusText)
                            .font(.system(size: 13))
                            .foregroundColor(MMDesign.textSecondary)
                            .mmFormRow()
                    }
                }
                if !caster.renderers.isEmpty {
                    MMFormSection(title: "设备") {
                        ForEach(Array(caster.renderers.enumerated()), id: \.element.id) { index, renderer in
                            if index > 0 { MMFormDivider() }
                            Button {
                                Task {
                                    await caster.cast(to: renderer, url: result.url,
                                                      title: title, startAt: currentTime)
                                    pauseCurrent()
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "tv")
                                        .font(.system(size: 17))
                                        .frame(width: 28)
                                    Text(renderer.name)
                                    Spacer()
                                    if caster.activeRenderer?.id == renderer.id {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 14, weight: .semibold))
                                    }
                                }
                                .mmFormRow()
                            }
                            .buttonStyle(MMPressStyle(scale: 0.99))
                        }
                    }
                }
                if caster.activeRenderer != nil {
                    MMFormSection(title: "投屏控制") {
                        HStack {
                            Button(caster.isPlaying ? "暂停" : "播放") {
                                Task { await caster.togglePlay() }
                            }
                            Spacer()
                            Text("\(Self.formatTime(caster.position)) / \(Self.formatTime(caster.duration))")
                                .monospacedDigit()
                                .foregroundColor(MMDesign.textSecondary)
                        }
                        .mmFormRow()
                        MMFormDivider()
                        HStack {
                            Button("-30s") { Task { try? await caster.seek(to: max(caster.position - 30, 0)) } }
                            Spacer()
                            Button("+30s") { Task { try? await caster.seek(to: caster.position + 30) } }
                            Spacer()
                            Button("停止投屏", role: .destructive) {
                                Task { await caster.stop() }
                            }
                        }
                        .mmFormRow()
                    }
                }
            }
            .navigationTitle("DLNA 投屏")
            .mmNavigationBar()
        }
        .presentationDetents([.medium, .large])
        .onAppear { if caster.renderers.isEmpty { caster.scan() } }
    }

    private static func rateLabel(_ rate: Float) -> String {
        rate == 1.0 ? "1.0x" : String(format: "%gx", rate)
    }
}

/// `AVPlayerViewController` 的 SwiftUI 包装：系统控件 + PiP + AirPlay。
private struct PlayerControllerRepresentable: UIViewControllerRepresentable {
    let player: AVPlayer
    var aspect: PlayerAspectMode = .fit
    var onPiPController: ((AVPictureInPictureController?) -> Void)? = nil
    var onPictureInPictureChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPictureInPictureChange: onPictureInPictureChange)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.delegate = context.coordinator
        controller.showsPlaybackControls = false // 自绘控制层 PlayerControlsOverlay
        controller.allowsPictureInPicturePlayback = true
        // 离开页面/切后台时自动进入画中画（iOS 14.2+）。
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.view.backgroundColor = .black
        applyAspect(controller)
        if AVPictureInPictureController.isPictureInPictureSupported(),
           let layer = controller.view.layer.sublayers?
               .compactMap({ $0 as? AVPlayerLayer }).first {
            onPiPController?(AVPictureInPictureController(playerLayer: layer))
        }
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.onPictureInPictureChange = onPictureInPictureChange
        if controller.player !== player {
            controller.player = player
        }
        applyAspect(controller)
    }

    private func applyAspect(_ controller: AVPlayerViewController) {
        switch aspect {
        case .fit, .ratio16x9, .ratio4x3:
            controller.videoGravity = .resizeAspect
        case .fill:
            controller.videoGravity = .resizeAspectFill
        case .stretch:
            controller.videoGravity = .resize
        }
    }

    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        var onPictureInPictureChange: (Bool) -> Void

        init(onPictureInPictureChange: @escaping (Bool) -> Void) {
            self.onPictureInPictureChange = onPictureInPictureChange
        }

        func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
            onPictureInPictureChange(true)
        }

        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
            onPictureInPictureChange(false)
        }
    }
}


extension View {
    /// 毛玻璃 sheet 背景（iOS 16.4+ presentationBackground，旧系统默认）。
    @ViewBuilder
    func mmSheetGlass() -> some View {
        if #available(iOS 16.4, *) {
            self.presentationBackground(.ultraThinMaterial)
        } else {
            self
        }
    }
}
