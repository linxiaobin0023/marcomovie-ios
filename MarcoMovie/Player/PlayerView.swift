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

/// 播放加载浮层：转圈 + 阶段文案 + 已等待秒数 + 网速/已缓冲。
/// 此前只有裸 ProgressView，且 isBuffering 可能被提前清除导致黑屏无状态；
/// 现在只要未出首帧或缓冲中就明确显示，用户能判断是在加载还是卡死。
struct PlayerLoadingOverlay: View {
    let title: String
    var speedBytesPerSec: Double = 0
    /// 速率口径（网盘加速=代理流入 / 引擎缓冲=引擎读速），双引擎统一标注。
    var speedLabel: String = ""
    var bufferedAhead: Double = 0
    @State private var startedAt = Date()

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 0.5)) { context in
            let elapsed = max(Int(context.date.timeIntervalSince(startedAt)), 0)
            VStack(spacing: 10) {
                ProgressView().tint(.white).scaleEffect(1.5)
                Text(title)
                    .font(.system(.subheadline, weight: .semibold)).foregroundStyle(.white)
                Text(detail(elapsed: elapsed))
                    .font(.system(.caption).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
            }
            .padding(.horizontal, 22).padding(.vertical, 18)
            .mmPlayerGlass(radius: 20)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func detail(elapsed: Int) -> String {
        var parts = ["已等待 \(elapsed)s"]
        if speedBytesPerSec > 1024 {
            let speed = Self.formatSpeed(speedBytesPerSec)
            parts.append(speedLabel.isEmpty ? speed : "\(speedLabel) \(speed)")
        } else if elapsed >= 3 {
            // 无速率明示：区分真没拉到数据与浮层没显示。
            parts.append("速率 0 KB/s")
        }
        if bufferedAhead > 0.5 {
            parts.append("已缓冲 \(Int(bufferedAhead))s")
        }
        return parts.joined(separator: " · ")
    }

    static func formatSpeed(_ bps: Double) -> String {
        if bps >= 1024 * 1024 {
            return String(format: "%.1f MB/s", bps / 1024 / 1024)
        }
        return String(format: "%.0f KB/s", bps / 1024)
    }
}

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
    /// 小窗首帧已知的目标方向（横版 true / 竖版 false）；nil = 直达
    /// 全屏（下载/云盘），等引擎报分辨率后按宽高比定向。
    var preferredLandscape: Bool? = nil
    /// 小窗共享引擎：同一 AVPlayer 进全屏免重加载/重缓冲（双重加载主因）。
    var sharedAVEngine: AVPlayerEngine? = nil
    /// 进入时是否应起播：小窗暂停态转全屏保持暂停（默认起播）。
    var initiallyPlaying: Bool = true
    /// 播放开始后通知详情页预解析下一集（零等待连播）。
    var onPreloadNextEpisode: ((PlayLine, PlayEpisode) -> Void)? = nil
    /// 从小窗移交的已加载会话标志（true 时直接接管不断流）。
    private let reusingLoadedPlayback: Bool
    /// 关闭后是否返回详情小窗续播：true 时 onDisappear 两引擎都
    /// 不暂停（小窗接管同一会话续播，暂停归小窗关闭/离开详情管）。
    /// 此前 mpv 无条件 pause、返回 sync 又不恢复，是 mpv 返回
    /// 小窗停播的根因；AV 靠 sharedAVEngine 判空侥幸躲过。
    let returnsToInline: Bool
    /// 抽屉切集真正加载提交后回调（详情页据此写 fullscreenSync/
    /// 历史）；解析完成但未加载/被代次丢弃时绝不提前提交。
    var onEpisodeCommitted: ((PlayLine, PlayEpisode, PlayResult) -> Void)? = nil
    /// 首帧确认出画回调（供详情页记录本源偏好线路）。
    var onFirstFrameConfirmed: ((String) -> Void)? = nil
    /// 真实解码流规格回调（供详情页回标各线路真实画质）。
    var onStreamInfoDetected: ((String, VideoStreamInfo) -> Void)? = nil
    /// 当前源 id（缺网盘 Cookie 弹窗冷却键；无选集上下文时为空）。
    var sourceId: String = ""
    /// 网盘浏览同目录字幕上下文（自有网盘播放入口传入；
    /// 候选为空也传，播放器明示同目录无字幕）。
    var cloudSubtitle: CloudSubtitleContext? = nil

    @EnvironmentObject private var store: AppStore

    @State private var title: String
    @State private var result: PlayResult
    @State private var currentLineIndex: Int
    @State private var currentEpisodeTitle: String
    @State private var resolvingEpisodeId: String?

    /// 双引擎会话容器（Gemini TTFF）：小窗/全屏共享、记录 activeURL/kind
    /// 供零重载接管判定；无外部 session 时自建，生命周期随本页。
    @StateObject private var ownedSession: PlayerSession
    @ObservedObject private var avEngine: AVPlayerEngine
    @ObservedObject private var mpvEngine: MPVPlayerEngine
    @State private var kind: PlayerEngineKind
    @Environment(\.dismiss) private var dismiss
    @State private var didLoad = false
    @State private var didAutoFallback = false
    @State private var didPreloadNextForEpisode = false
    @State private var didPrebufferNextForEpisode = false
    @State private var nextPrebufferTask: Task<Void, Never>?
    @State private var fallbackWatchdog: Task<Void, Never>?
    /// 中途卡顿看门狗：首帧后缓冲超 20s 且进度未推进时提示。
    @State private var stallWatchdog: Task<Void, Never>?
    /// 双引擎均未出画的超时报错（自动兜底第二引擎卡死时展示，
    /// 此前无看门狗重武装、无限转圈）。
    @State private var timeoutMessage: String?
    /// 旧引擎续播切引擎：目标引擎在后台暂停加载、旧引擎继续
    /// 出画出声，新首帧就绪才提交切换；超时/失败放弃切换、
    /// 旧引擎无感续播，不再黑屏干等 22-55s。
    @State private var pendingSwitchKind: PlayerEngineKind?
    @State private var pendingSwitchTask: Task<Void, Never>?
    @State private var danmakuTask: Task<Void, Never>?
    @State private var subtitleTask: Task<Void, Never>?
    /// 网盘同目录字幕上下文只消费一次（绑初始视频，切集不复用）。
    @State private var cloudSubtitleConsumed = false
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
    private enum FileImportKind { case subtitle, danmaku }
    @State private var showFileImporter = false
    @State private var activeImportKind: FileImportKind? = nil
    @State private var queuedImportKind: FileImportKind? = nil
    @State private var sleepTimerMinutes: Int = 0
    @State private var showTracks = false
    @State private var showEpisodes = false
    @State private var showMorePanel = false
    /// 当前是否横屏（GeometryReader 同步），驱动旋转布局动画。
    @State private var isLandscapeLayout = false
    /// 退出全屏等待转回竖屏完成标志（替代固定 550ms 硬等）。
    @State private var pendingCloseAfterPortrait = false
    /// 已按影片宽高比定向到的方向；分辨率类别变化（切集横竖版不同）
    /// 才重新定向，手动点全屏/竖屏切换不被同尺寸回调打回。
    @State private var orientedLandscape: Bool? = nil
    @State private var showDanmakuSearch = false
    @State private var showSubtitleSearch = false
    @State private var showCast = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var caster = DLNACaster()
    @State private var sleepTask: DispatchWorkItem?
    @State private var toast: String?
    @State private var skipMarks = SkipMarks()
    @State private var didSkipIntro = false
    @State private var pipController: AVPictureInPictureController?
    /// 切集解析代次：退出全屏/连点时自增，旧解析结果回来直接丢弃，
    /// 不能劫持共享小窗引擎或让已退出播放复活出声。
    @State private var selectGeneration = 0
    @State private var endedHandled = false
    /// 全屏死线自动换线状态（最多顺延 2 条防断网死循环）。
    @State private var lineFailoverTried: Set<String> = []
    @State private var lineFailoverCount = 0
    /// 播放缺网盘 Cookie 弹窗上下文（抽屉切集解析失败三重门命中）。
    @State private var cloudLoginContext: CloudRetryContext? = nil
    /// 手动选 AV 但容器/编码不支持或未知时的提示（不静默黑屏）。
    @State private var avSwitchPrompt: AVSwitchPrompt? = nil

    struct AVSwitchPrompt: Identifiable {
        let id = UUID()
        let reason: String
        let suggested: PlayerEngineKind
        /// 未知判定允许用户坚持用 AV；明确不支持只给一键切换/取消。
        let allowsOverride: Bool
    }
    @State private var pendingCloudContext: CloudRetryContext? = nil
    @State private var cloudQRContext: CloudRetryContext? = nil
    @State private var wasPlayingBeforeCloudQR = false

    private struct CloudRetryContext: Identifiable {
        let id = UUID()
        let prompt: CloudLoginDetector.Prompt
        let line: PlayLine
        let episode: PlayEpisode
    }

    /// 扫码弹窗：先保存 Cookie 并持久化+同步，视图自动退出弹窗后
    /// 同集同线路重试（preservedTime 由 selectEpisode 同集逻辑保留）。
    private func cloudQRLoginSheet(_ context: CloudRetryContext) -> CloudQRLoginView {
        CloudQRLoginView(kind: context.prompt.provider, onSuccess: { secrets in
            await store.saveCloudSecretsAndSync(
                kind: context.prompt.provider, secrets: secrets)
            CloudLoginDetector.recordSuccess(provider: context.prompt.provider)
        }, onFinished: {
            cloudQRContext = nil
            selectEpisode(context.line, context.episode)
        }, onCancel: {
            CloudLoginDetector.recordDeclined(context.prompt)
            if wasPlayingBeforeCloudQR { playCurrent() }
        })
    }
    /// mpv 硬解设置镜像（避免直接订阅 AppStore.shared 导致每 5 秒历史落盘触发播放页重绘）。
    @State private var mpvHardwareDecodeEnabled = AppStore.shared.settings.mpvHardwareDecode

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
         preferredLandscape: Bool? = nil,
         sharedAVEngine: AVPlayerEngine? = nil,
         initiallyPlaying: Bool = true,
         session: PlayerSession? = nil,
         reusingLoadedPlayback: Bool = false,
         returnsToInline: Bool = false,
         initialDidAutoFallback: Bool = false,
         onEpisodeCommitted: ((PlayLine, PlayEpisode, PlayResult) -> Void)? = nil,
         onFirstFrameConfirmed: ((String) -> Void)? = nil,
         onStreamInfoDetected: ((String, VideoStreamInfo) -> Void)? = nil,
         onPreloadNextEpisode: ((PlayLine, PlayEpisode) -> Void)? = nil,
         sourceId: String = "",
         cloudSubtitle: CloudSubtitleContext? = nil) {
        self.mediaTitle = mediaTitle ?? title
        self.resumePosition = resumePosition
        self.onProgress = onProgress
        self.onNextEpisode = onNextEpisode
        self.hasNextEpisode = hasNextEpisode
        self.lines = lines
        self.initialLineIndex = initialLineIndex
        self.initialEpisodeTitle = initialEpisodeTitle
        self.onResolveEpisode = onResolveEpisode
        self.preferredLandscape = preferredLandscape
        self.sharedAVEngine = sharedAVEngine
        self.initiallyPlaying = initiallyPlaying
        self.onPreloadNextEpisode = onPreloadNextEpisode
        self.sourceId = sourceId
        self.cloudSubtitle = cloudSubtitle
        self.reusingLoadedPlayback = reusingLoadedPlayback
        self.returnsToInline = returnsToInline
        self.onEpisodeCommitted = onEpisodeCommitted
        self.onFirstFrameConfirmed = onFirstFrameConfirmed
        self.onStreamInfoDetected = onStreamInfoDetected
        let resolvedSession = session ?? PlayerSession()
        _ownedSession = StateObject(wrappedValue: resolvedSession)
        // 本地共享引擎优先：详情小窗实际在播的是 sharedAVEngine，
        // 若改用 session.avEngine 会丢弃已缓冲的同一 AVPlayer 重加载；
        // session 此时只提供 mpv 引擎与 active 记录。无共享引擎时
        // 走 Gemini 会话移交（session 双引擎）。
        _avEngine = ObservedObject(wrappedValue: sharedAVEngine ?? resolvedSession.avEngine)
        _mpvEngine = ObservedObject(wrappedValue: resolvedSession.mpvEngine)
        _title = State(initialValue: title)
        _result = State(initialValue: result)
        _currentLineIndex = State(initialValue: initialLineIndex)
        _drawerLineIndex = State(initialValue: initialLineIndex)
        _currentEpisodeTitle = State(initialValue: initialEpisodeTitle)
        // 会话为唯一真相：会话已加载本结果时以 activeKind 为准
        // （含用户手动/自动切引擎后的状态，格式推导会错位）；
        // 会话无此记录才按格式推导待加载引擎。
        let initialKind = resolvedSession.kind(for: result)
        _kind = State(initialValue: initialKind)
        _didAutoFallback = State(initialValue: initialDidAutoFallback)
    }

    /// 当前线路内下一集（选集上下文优先，无上下文用详情页传入的 hasNextEpisode）。
    private var nextEpisode: PlayEpisode? {
        guard lines.indices.contains(currentLineIndex) else { return nil }
        let episodes = lines[currentLineIndex].episodes
        guard let idx = episodes.firstIndex(where: { $0.title == currentEpisodeTitle }),
              idx + 1 < episodes.count else { return nil }
        return episodes[idx + 1]
    }
    private var effectiveHasNext: Bool {
        lines.isEmpty ? hasNextEpisode : (nextEpisode != nil)
    }

    /// 跳过片头/片尾按剧集级片名存储，确保第 1 集设置后切第 2、3… 集自动生效。
    private var skipMarkKey: String { mediaTitle.isEmpty ? title : mediaTitle }

    static func formatTime(_ seconds: Double) -> String {
        let total = max(Int(seconds), 0)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s)
                     : String(format: "%d:%02d", m, s)
    }

    // MARK: - 当前引擎状态（UI 统一读这里）

    private var isPlaying: Bool {
        switch kind {
        case .avPlayer: return avEngine.isPlaying
        case .mpv: return mpvEngine.isPlaying
        }
    }
    private var currentTime: Double {
        switch kind {
        case .avPlayer: return avEngine.currentTime
        case .mpv: return mpvEngine.currentTime
        }
    }
    private var duration: Double {
        switch kind {
        case .avPlayer: return avEngine.duration
        case .mpv: return mpvEngine.duration
        }
    }
    private var isBuffering: Bool {
        switch kind {
        case .avPlayer: return avEngine.isBuffering
        case .mpv: return mpvEngine.isBuffering
        }
    }
    private var errorMessage: String? {
        switch kind {
        case .avPlayer: return avEngine.errorMessage
        case .mpv: return mpvEngine.errorMessage
        }
    }
    private var rate: Float {
        switch kind {
        case .avPlayer: return avEngine.rate
        case .mpv: return mpvEngine.rate
        }
    }
    private var videoSize: CGSize {
        switch kind {
        case .avPlayer: return avEngine.videoSize
        case .mpv: return mpvEngine.videoSize
        }
    }
    private var hasFirstFrameCurrent: Bool {
        // 严格出画（#5）：mpv 只认首帧+表面合成首帧，表面未挂（黑屏）不算出画；
        // AV 的 hasFirstFrame 以 item ready+playing 为准。
        switch kind {
        case .avPlayer: return avEngine.hasFirstFrame
        case .mpv: return mpvEngine.hasFirstFrame
        }
    }
    private var wantsToPlayCurrent: Bool {
        switch kind {
        case .avPlayer: return avEngine.wantsToPlay
        case .mpv: return mpvEngine.wantsToPlay
        }
    }
    private var activeTimeline: PlaybackTimeline {
        switch kind {
        case .avPlayer: return avEngine.timeline
        case .mpv: return mpvEngine.timeline
        }
    }
    private var activeState: PlayerState {
        switch kind {
        case .avPlayer: return avEngine.state
        case .mpv: return mpvEngine.state
        }
    }
    private var activeDecodeModeLabel: String {
        switch kind {
        case .avPlayer:
            // AVPlayer 没有向我们回报实际解码器；顶栏与更多
            // 面板共用此标签，无实测信号不冒充硬解，模拟器
            // 与真机同口径。
            return "系统解码"
        case .mpv: return mpvEngine.activeDecodeMode
        }
    }
    private var activeStreamInfo: VideoStreamInfo {
        switch kind {
        case .avPlayer: return avEngine.streamInfo
        case .mpv: return mpvEngine.streamInfo
        }
    }
    private var currentLineName: String {
        lines.indices.contains(currentLineIndex) ? lines[currentLineIndex].name : ""
    }

    /// 按影片宽高比定向：宽>高横屏，否则竖屏。类别未变不重复请求。
    private func orientToVideoAspect(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let landscape = size.width > size.height
        guard orientedLandscape != landscape else { return }
        orientedLandscape = landscape
        OrientationManager.prepareFullscreen(landscape: landscape, requestRotation: true)
    }

    var body: some View {
        GeometryReader { geo in
        ZStack {
            Color.black
                .ignoresSafeArea()

            // 待切换引擎表面挂在当前表面之下（透明）：mpv 表面须
            // 在窗口内才会出首帧，AV layer 同理；旧引擎在上续播。
            if let pendingSwitchKind {
                switch pendingSwitchKind {
                case .avPlayer:
                    PendingAVSurface(player: avEngine.player)
                        .ignoresSafeArea().opacity(0)
                case .mpv:
                    MPVRenderView(engine: mpvEngine)
                        .ignoresSafeArea().opacity(0)
                }
            }
            switch kind {
            case .avPlayer:
                AVPlayerSurfaceRepresentable(player: avEngine.player, aspect: aspect, onPiPController: { pipController = $0 }) { active in
                    isPictureInPictureActive = active
                    // PiP 结束且播放页已离开时才暂停，避免 PiP 播放被 onDisappear 打断。
                    if !active && !isViewVisible {
                        avEngine.pause()
                    }
                }
                .ignoresSafeArea()
            case .mpv:
                MPVRenderView(engine: mpvEngine)
                    .ignoresSafeArea()
            }

            let activeTimeline = self.activeTimeline
            if danmakuOn && !danmakuItems.isEmpty {
                DanmakuOverlay(items: danmakuItems, timeline: activeTimeline, isPlaying: isPlaying, rate: rate)
                    .ignoresSafeArea(edges: .horizontal)
            }
            if !subtitleCues.isEmpty {
                // SubtitleOverlay 本体在禁止修改的 PlayerExtras 中，
                // 这里整体上移 64pt，让字幕底边离开控制底栏；
                // 字号随 Dynamic Type 放大但封顶 23，避免遮挡画面。
                SubtitleOverlay(cues: subtitleCues, timeline: activeTimeline,
                                offset: subtitleOffset,
                                fontSize: subtitleFontSize)
                    .ignoresSafeArea()
                    .padding(.bottom, 64)
            }

            PlayerControlsOverlay(
                title: title,
                isPlaying: isPlaying,
                wantsToPlay: wantsToPlayCurrent,
                timeline: activeTimeline,
                rate: rate,
                engineName: kind.displayName,
                availableEngines: PlayerEngineSelection.availableKinds,
                currentEngine: kind,
                pendingEngine: pendingSwitchKind,
                // 缓冲中 isPlaying=false 但 wantsToPlay=true：按播放意图切换，缓冲时点按是暂停。
                onTogglePlay: { wantsToPlayCurrent ? pauseCurrent() : playCurrent() },
                onSeek: { seek(to: $0) },
                onSetRate: { setRate($0) },
                onSwitchEngine: { switchEngine(to: manualNextKind) },
                onSelectEngine: { switchEngine(to: $0) },
                onClose: { closePlayer() },
                hasNext: effectiveHasNext,
                onNext: { playNextEpisode() },
                aspectLabel: aspect.rawValue,
                onCycleAspect: { cycleAspect() },
                onScreenshot: { takeScreenshot() },
                onToggleDanmaku: { toggleDanmaku() },
                danmakuOn: danmakuOn,
                onOpenSubtitle: {
                    activeImportKind = .subtitle
                    showFileImporter = true
                },
                onOpenTracks: { refreshTracks(); showTracks = true },
                onSleepTimer: { setSleepTimer(minutes: $0) },
                sleepTimerMinutes: sleepTimerMinutes,
                onMarkIntro: { markIntro() },
                onMarkOutro: { markOutro() },
                onPictureInPicture: { togglePictureInPicture() },
                onOpenEpisodes: lines.isEmpty ? nil : { openEpisodes() },
                onCast: { showCast = true },
                onSearchDanmaku: { showDanmakuSearch = true },
                onSearchSubtitle: { showSubtitleSearch = true },
                isMuted: ownedSession.isMuted,
                onToggleMute: {
                    ownedSession.toggleMuted()
                    // sharedAVEngine 可能与 session.avEngine 不是
                    // 同一实例，实际在播的 AV 引擎单独同步。
                    avEngine.player.isMuted = ownedSession.isMuted
                },
                onSetMuted: { muted in
                    ownedSession.setMuted(muted)
                    avEngine.player.isMuted = ownedSession.isMuted
                },
                hasError: errorMessage != nil,
                suppressChrome: showEpisodes,
                decodeModeLabel: activeDecodeModeLabel,
                streamInfo: activeStreamInfo,
                lineName: currentLineName,
                onToggleMPVHardwareDecode: { toggleMPVHardwareDecode() },
                onMorePanelChange: { showMorePanel = $0 }
            )

            if showResumeToast && !showEpisodes {
                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        Text("已续播至 \(Self.formatTime(resumePosition))")
                            .font(.subheadline)
                            .foregroundStyle(.white)
                        Button {
                            seek(to: 0)
                            withMMAnimation(MMDesign.Motion.fade) { showResumeToast = false }
                        } label: {
                            Text("从头播放")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 44)
                                .contentShape(Capsule())
                        }
                        .accessibilityLabel("从头播放")
                        .accessibilityHint("回到开头重新播放")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.72), in: Capsule())
                    .padding(.bottom, 168)
                }
                .transition(reduceMotion ? .opacity : .mmFloatUp)
                .allowsHitTesting(true)
            }

            if (isBuffering || !hasFirstFrameCurrent) && errorMessage == nil
                && timeoutMessage == nil && wantsToPlayCurrent {
                LivePlayerLoadingOverlay(
                    title: hasFirstFrameCurrent ? "正在缓冲…" : "正在加载…",
                    timeline: activeTimeline,
                    showSpeed: true)
            }

            if let errorMessage = timeoutMessage ?? errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(.largeTitle, weight: .light))
                        .foregroundStyle(.white)
                    Text("播放失败")
                        .font(.system(.headline, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(errorMessage)
                        .font(.system(.subheadline))
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button {
                            // 重试真重载+重武装看门狗：此前只 load+play，
                            // 再卡死仍无限转圈。
                            timeoutMessage = nil
                            didAutoFallback = false
                            loadCurrent(startAt: currentTime, forceFreshAsset: true)
                            playCurrent()
                            scheduleFallbackWatchdog()
                        } label: {
                            Text("重试")
                                .font(.system(.subheadline, weight: .semibold))
                                .foregroundStyle(.black)
                                .frame(minHeight: 46)
                                .padding(.horizontal, 28)
                                .background(.white, in: Capsule())
                        }
                        .buttonStyle(MMPressStyle())
                        .accessibilityLabel("重试播放")
                        .accessibilityHint("重新加载当前剧集")
                        if let context = currentCloudContext() {
                            Button {
                                presentCloudQR(context)
                            } label: {
                                Text("扫码登录\(context.prompt.provider.displayName)")
                                    .font(.system(.subheadline, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(minHeight: 46)
                                    .padding(.horizontal, 24)
                                    .mmPlayerGlass(radius: 23)
                            }
                            .buttonStyle(MMPressStyle())
                            .accessibilityLabel("扫码登录\(context.prompt.provider.displayName)")
                            .accessibilityHint("打开二维码登录")
                        }
                        // otherKind == kind（AV 不支持、mpv 已是唯一
                        // 可播引擎）时不给切向自身的假按钮，只留重试。
                        if otherKind != kind {
                            Button {
                                timeoutMessage = nil
                                switchEngine(to: otherKind)
                            } label: {
                                Text("切换 \(otherKind.displayName)")
                                    .font(.system(.subheadline, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(minHeight: 46)
                                    .padding(.horizontal, 24)
                                    .mmPlayerGlass(radius: 23)
                            }
                            .buttonStyle(MMPressStyle())
                            .accessibilityLabel("切换到 \(otherKind.displayName) 引擎")
                            .accessibilityHint("换一个播放引擎重试")
                        }
                    }
                }
                .padding(24)
                .mmPlayerGlass(radius: MMDesign.Radius.card)
                .padding(.horizontal, 32)
                .transition(reduceMotion ? .opacity : .mmStateSwap)
                .opacity(showEpisodes || showMorePanel ? 0 : 1)
                .allowsHitTesting(!showEpisodes && !showMorePanel)
                .accessibilityHidden(showEpisodes || showMorePanel)
            }

            // 选集右侧抽屉按需挂载：关闭态不常驻参与 diff 与剧集网格布局。
            if !lines.isEmpty && showEpisodes {
                episodeDrawerOverlay
                    .transition(.opacity)
            }

            if let toast, !showMorePanel {
                VStack {
                    if showEpisodes { Spacer() }
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .mmPlayerGlass(radius: 20)
                        .padding(.top, showEpisodes ? 0 : 56)
                        .padding(.bottom, showEpisodes ? 28 : 0)
                    if !showEpisodes { Spacer() }
                }
                .transition(reduceMotion ? .opacity : .mmFloatUp)
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(toast)
            }
        }
        // 旋转不叠加布局 spring：系统几何旋转本身带动画，再叠
        // 0.52s 布局动画会让控制栏滞后于画面旋转，形成残影。
        .mmAnimation(MMDesign.Motion.drawer, value: showEpisodes)
        .mmAnimation(MMDesign.Motion.spring, value: showResumeToast)
        .mmAnimation(MMDesign.Motion.spring, value: toast)
        .mmAnimation(MMDesign.Motion.fade, value: isBuffering)
        .mmAnimation(MMDesign.Motion.spring, value: errorMessage)
        .onChange(of: geo.size.width > geo.size.height) { landscape in
            isLandscapeLayout = landscape
            if pendingCloseAfterPortrait && !landscape {
                pendingCloseAfterPortrait = false
                dismissWithoutAnimation()
            }
        }
        .onAppear { isLandscapeLayout = geo.size.width > geo.size.height }
        }
        .onChange(of: videoSize) { size in
            // 直达全屏（无小窗预知方向）或切集横竖版变化时，
            // 分辨率一到就按宽高比定向，不再固定延迟后无条件横屏。
            if isViewVisible { orientToVideoAspect(size) }
        }
        .onChange(of: activeStreamInfo) { info in
            if info.hasResolution, !currentLineName.isEmpty {
                onStreamInfoDetected?(currentLineName, info)
            }
        }
        .onAppear {
            // 全屏按当前画面比例模式（默认原始比例）恢复 mpv：
            // 小窗为铺满裁切，进全屏不恢复 mpv 会继续裁切。
            mpvEngine.setAspect(aspect)
            // 呈现时序（旋转残影根因修复）：详情页先把不透明 cover
            // 无动画呈现上屏，这里 onAppear 立即按小窗分辨率发单次
            // 系统旋转请求，整窗只转一次。此前呈现前收窄 mask 使
            // 详情页先自己转到横屏、cover 滑入动画随后才来，双重
            // 动画叠出残影（「已转横屏动画才出来」）；再此前延迟
            // 0.45s 强制横屏则是「先竖后横」。两者都不要。
            // preferredLandscape 为 nil（下载/云盘直达）时等 videoSize。
            if !didLoad, let preferredLandscape {
                orientedLandscape = preferredLandscape
                // 延到下一帧：等 cover 呈现提交完成、动画系统就绪后
                // 再发单次旋转请求，避免与呈现事务同帧被合并/吞掉。
                DispatchQueue.main.async {
                    guard isViewVisible else { return }
                    OrientationManager.prepareFullscreen(landscape: preferredLandscape,
                                                         requestRotation: true)
                }
            }
            if ProcessInfo.processInfo.arguments.contains("player-drawer") { openEpisodes() }
            isViewVisible = true
            if activeStreamInfo.hasResolution, !currentLineName.isEmpty {
                onStreamInfoDetected?(currentLineName, activeStreamInfo)
            }
            mpvHardwareDecodeEnabled = AppStore.shared.settings.mpvHardwareDecode
            // 小窗/全屏静音状态同步（sharedAVEngine 独立实例兜底）。
            avEngine.player.isMuted = ownedSession.isMuted
            // onAppear 在 PiP/全屏返回时也会触发，只首次 load，避免进度被重置。
            guard !didLoad else { return }
            didLoad = true
            let savedRate = UserDefaults.standard.float(forKey: Self.rateDefaultsKey)
            if savedRate > 0 {
                avEngine.setRate(savedRate)
                mpvEngine.setRate(savedRate)
            }
            skipMarks = SkipMarkStore.marks(for: skipMarkKey)
            // 零重载接管双路判定：本地共享 AV 引擎以实际 loadedURL/
            // currentItem 为准（不依赖移交标志）；Gemini 会话移交以
            // session.active 记录为准，但 AV 路径额外核对引擎真加载，
            // 防 active 记录与引擎实际状态脱节时误判接管导致黑屏。
            let avAlreadyLoaded = kind == .avPlayer
                && avEngine.loadedURL == result.url
                && avEngine.player.currentItem != nil
            let sessionReuse = reusingLoadedPlayback
                && ownedSession.activeURL == result.url
                && ownedSession.activeKind == kind
                && (kind != .avPlayer || avAlreadyLoaded)
            if avAlreadyLoaded || sessionReuse {
                // 小窗共享引擎/会话：已加载同一集，直接续播不重缓冲。
                // 此前全屏新建引擎重 load，是「等完小窗首帧、全屏再等一遍」
                // 双重加载、体感变慢的主因。
                AppLogger.shared.log("PLAYER", "全屏复用小窗引擎/会话，免重加载 (\(kind.displayName))")
                ownedSession.activeURL = result.url
                ownedSession.activeKind = kind
                if kind == .avPlayer, abs(avEngine.currentTime - resumePosition) > 3 {
                    avEngine.seek(to: resumePosition)
                }
                // 小窗暂停态转全屏保持暂停（本地语义优先于 Gemini
                // 接管即起播）；其余起播。已在播时 onChange(isPlaying)
                // 不会再触发，预解析下一集在此主动触发一次。
                if initiallyPlaying { playCurrent() }
                // 暂停态进入全屏也武装看门狗：循环内暂停不计时，
                // 用户恢复播放后继续累计（此前暂停态进入、恢复后
                // 无看门狗兜底，卡死无限转圈）。复用已卡死 item 同理。
                if !hasFirstFrameCurrent { scheduleFallbackWatchdog() }
                // 首帧未出前不预解析下一集，避免抢当前集首帧带宽；出帧后由 onChange(hasFirstFrameCurrent) 触发。
                if hasFirstFrameCurrent { triggerNextEpisodePreloadIfNeeded() }
            } else {
                AppLogger.shared.log("PLAYER", "自动选引擎 \(kind.displayName) format=\(result.format ?? "未知")")
                // 片头跳过点直接作为起播点，免先缓冲片头再 seek 丢弃。
                let effectiveStart: Double
                if skipMarks.introEnd > 0 && resumePosition < skipMarks.introEnd {
                    effectiveStart = skipMarks.introEnd
                    didSkipIntro = true
                    showToast("已自动跳过片头")
                } else {
                    effectiveStart = resumePosition
                }
                loadCurrent(startAt: effectiveStart)
                if initiallyPlaying { playCurrent() }
                // 暂停态也武装（暂停不计时），恢复播放后有兜底。
                scheduleFallbackWatchdog()
            }
            if preferredLandscape == nil {
                // 直达全屏且分辨率迟迟未到（音频/解析失败/mock）：
                // 3s 后兜底横屏；真分辨率之后到达且类别不同会再纠正。
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    if isViewVisible, orientedLandscape == nil {
                        orientedLandscape = true
                        OrientationManager.prepareFullscreen(landscape: true, requestRotation: true)
                    }
                }
            }
            if resumePosition > 0 && !didSkipIntro && !reusingLoadedPlayback {
                withMMAnimation(MMDesign.Motion.spring) { showResumeToast = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    withMMAnimation(MMDesign.Motion.fade) { showResumeToast = false }
                }
            }
            // 源弹幕延迟+后台拉取（Gemini），不与首帧抢带宽/主线程。
            loadSourceDanmakuDeferred()
            loadExternalSubtitleDeferred()
        }
        .task {
            if AcceptanceMode.scenario == "detail", returnsToInline {
                await runAcceptanceFullscreen()
            } else if AcceptanceMode.scenario == "engine-parity", returnsToInline {
                await runAcceptanceEngineParity()
            }
        }
        .onChange(of: subtitleCues.isEmpty) { empty in
            // 外挂字幕上屏即关内封轨，防双引擎双显；
            // 用户在轨道页选内封轨时清外挂（见 tracksSheet）。
            guard !empty else { return }
            suppressEmbeddedSubtitlesIfExternalActive()
        }
        .onChange(of: kind) { _ in
            // 切引擎时 subtitleCues.isEmpty 不变，补关新引擎内封轨防双显。
            suppressEmbeddedSubtitlesIfExternalActive()
        }
        .onChange(of: isPlaying) { playing in
            // 锁屏信息随播放/暂停即时刷新（此前只在播放中定时器
            // 更新，暂停后锁屏仍显示在播、按键状态对不上）。
            updateNowPlaying()
            if playing {
                // 只有真出画才取消看门狗：isPlaying 状态在黑屏时
                // 也可为 true（假在播），取消了就无人兜底。
                if hasFirstFrameCurrent {
                    fallbackWatchdog?.cancel()
                    fallbackWatchdog = nil
                }
                triggerNextEpisodePreloadIfNeeded()
            }
        }
        .onChange(of: hasFirstFrameCurrent) { ready in
            if ready {
                fallbackWatchdog?.cancel()
                fallbackWatchdog = nil
                timeoutMessage = nil
                // 外挂字幕若在轨道加载前已先就绪，首帧时刻再补关一次内封轨防双显。
                suppressEmbeddedSubtitlesIfExternalActive()
                EngineFailureMemory.recordSuccess(kind: kind, result: result)
                if lines.indices.contains(currentLineIndex) {
                    onFirstFrameConfirmed?(lines[currentLineIndex].name)
                }
                triggerNextEpisodePreloadIfNeeded()
            }
        }
        .onChange(of: isBuffering) { buffering in
            if buffering { armStallWatchdog() }
            else { stallWatchdog?.cancel(); stallWatchdog = nil }
        }
        .onChange(of: wantsToPlayCurrent) { wants in
            updateNowPlaying()
            // 暂停恢复重武装：暂停期间看门狗可能已结束/被取消，
            // 恢复播放且未出首帧时重新武装；中途缓冲则武装 stall。
            guard wants, isViewVisible else { return }
            if !hasFirstFrameCurrent, fallbackWatchdog == nil {
                scheduleFallbackWatchdog()
            }
            if isBuffering { armStallWatchdog() }
        }
        .onChange(of: errorMessage) { msg in
            guard let msg, isViewVisible else { return }
            let canSwitchEngine = !didAutoFallback
                && otherKind != kind
                && PlayerEngineSelection.isMPVAvailable
                && !EngineFailureMemory.isKnownFailed(kind: otherKind, result: result)
            if canSwitchEngine {
                fallbackWatchdog?.cancel()
                fallbackWatchdog = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard !Task.isCancelled, isViewVisible, errorMessage != nil, !didAutoFallback else { return }
                    didAutoFallback = true
                    EngineFailureMemory.recordFailure(
                        kind: kind, result: result,
                        persistent: EngineFailureMemory.isPersistentFailureMessage(msg)
                    )
                    switchEngine(to: otherKind, isAutoFallback: true)
                }
            } else if !hasFirstFrameCurrent {
                fallbackWatchdog?.cancel()
                fallbackWatchdog = nil
                _ = tryAutoLineFailover()
            }
        }
        .onDisappear {
            fallbackWatchdog?.cancel()
            fallbackWatchdog = nil
            stallWatchdog?.cancel()
            stallWatchdog = nil
            cancelPendingSwitch()
            danmakuTask?.cancel()
            danmakuTask = nil
            subtitleTask?.cancel()
            subtitleTask = nil
            nextPrebufferTask?.cancel()
            nextPrebufferTask = nil
            OrientationManager.restorePortrait()
            isViewVisible = false
            selectGeneration += 1
            sleepTask?.cancel()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            reportProgress()
            // 返回详情小窗续播：两引擎都不暂停，小窗接管同一会话
            // 继续出画（暂停归小窗关闭/离开详情时小窗 onDisappear 管）。
            // 此前 mpv 无条件 pause 且返回 sync 不恢复，mpv 返回小窗
            // 必停播；AV 靠 sharedAVEngine 判空才躲过。
            // 非返回小窗：PiP 播放中不暂停（PiP 结束回调负责），其余暂停。
            if returnsToInline {
                // 不暂停：播放意图（wantsToPlay）原样交回小窗。
            } else if kind == .mpv {
                mpvEngine.stop()
            } else if !isPictureInPictureActive, sharedAVEngine == nil {
                avEngine.stop()
            }
        }
        .onChange(of: activeState) { newState in
            guard newState == .ended, !endedHandled else { return }
            endedHandled = true
            reportProgress()
            if effectiveHasNext {
                showToast("自动播放下一集")
                playNextEpisode()
            }
        }
        .onReceive(progressTimer) { _ in
            if isPlaying {
                reportProgress()
                checkSkipMarks()
                maybePrebufferNextEpisode()
                updateNowPlaying()
            }
        }
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: [.item]) { importResult in
            let kind = activeImportKind
            activeImportKind = nil
            switch kind {
            case .subtitle: importSubtitle(importResult)
            case .danmaku: importDanmaku(importResult)
            case nil: break
            }
        }
        // 全屏播放器根层统一上限 AX1：顶栏、toast、错误卡与控制栏
        // 同步缩放，避免 AX5 下错误卡遮满画面；抽屉/更多面板有各自上限。
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .sheet(isPresented: $showTracks) { tracksSheet }
        .sheet(isPresented: $showDanmakuSearch, onDismiss: flushQueuedImporter) { danmakuSearchSheet }
        .sheet(isPresented: $showSubtitleSearch, onDismiss: flushQueuedImporter) { subtitleSearchSheet }
        .sheet(isPresented: $showCast) { castSheet }
        .alert("需要网盘登录", isPresented: Binding(
            get: { cloudLoginContext != nil },
            set: { if !$0 { cloudLoginContext = nil } })) {
            if let context = cloudLoginContext {
                Button("扫码登录\(context.prompt.provider.displayName)") {
                    cloudLoginContext = nil
                    CloudLoginDetector.markShown(context.prompt)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        presentCloudQR(context)
                    }
                }
                Button("暂不", role: .cancel) {
                    CloudLoginDetector.recordDeclined(context.prompt)
                    cloudLoginContext = nil
                }
            }
        } message: {
            Text(cloudAlertMessage)
        }
        .alert("AVPlayer 可能无法播放", isPresented: Binding(
            get: { avSwitchPrompt != nil },
            set: { if !$0 { avSwitchPrompt = nil } })) {
            if let prompt = avSwitchPrompt {
                Button("切换到 \(prompt.suggested.displayName)") {
                    avSwitchPrompt = nil
                    if prompt.suggested == kind {
                        showToast("已在 \(kind.displayName) 播放")
                    } else {
                        switchEngine(to: prompt.suggested)
                    }
                }
                if prompt.allowsOverride {
                    Button("仍用 AVPlayer") {
                        avSwitchPrompt = nil
                        switchEngine(to: .avPlayer, bypassAVPrompt: true)
                    }
                }
                Button("取消", role: .cancel) { avSwitchPrompt = nil }
            }
        } message: {
            Text(avSwitchPrompt?.reason ?? "")
        }
        .sheet(item: $cloudQRContext) { context in
            cloudQRLoginSheet(context)
        }
    }

    // MARK: - 引擎调度

    private var otherKind: PlayerEngineKind {
        PlayerEngineSelection.fallbackKind(
            from: kind, for: result, streamInfo: activeStreamInfo,
            titleHint: "\(title) \(currentLineName)")
    }
    private var manualNextKind: PlayerEngineKind { PlayerEngineSelection.nextManualKind(after: kind) }

    private func loadCurrent(startAt: Double, forceFreshAsset: Bool = false) {
        // 真加载（切集/重试/初载）作废在飞的旧续播切换。
        cancelPendingSwitch()
        ownedSession.activeURL = result.url
        ownedSession.activeKind = kind
        switch kind {
        case .avPlayer:
            mpvEngine.stop()
            avEngine.load(result: result, startAt: startAt, forceFreshAsset: forceFreshAsset)
        case .mpv:
            avEngine.stop()
            mpvEngine.load(result: result, startAt: startAt)
        }
    }

    /// 首帧看门狗：allowAutoSwitch 时到预算自动切另一引擎；
    /// 不允许时（自动兜底后的第二引擎）到预算超时报错。
    /// 此前 switchEngine 自动兜底后不重武装，第二引擎卡死
    /// 无限转圈；手动切已由 fe5d499 重武装，现自动路径同补。
    private func scheduleFallbackWatchdog(minBudget: Double = 0,
                                          allowAutoSwitch: Bool? = nil) {
        fallbackWatchdog?.cancel()
        guard PlayerEngineSelection.isMPVAvailable else { return }
        // otherKind == kind（AV 不支持、mpv 失败返回自身）时无引擎
        // 可切：到预算走 timeoutError 报错/换线，绝不切向自身卡转圈。
        let allowSwitch = (allowAutoSwitch ?? !didAutoFallback) && otherKind != kind
        let expectedURL = result.url
        let expectedKind = kind
        // 预算见 PlaybackSignals.firstFrameBudget：mpv 25s、
        // AV 按下载速度 3~15s。
        fallbackWatchdog = Task { @MainActor in
            var waited = 0.0
            var continuousNoProgress = 0.0
            while true {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, isViewVisible,
                      result.url == expectedURL, kind == expectedKind,
                      pendingSwitchKind == nil,
                      errorMessage == nil, timeoutMessage == nil
                else { return }
                if hasFirstFrameCurrent { return }
                // 用户主动暂停不计时、不擅自切引擎/报错；恢复
                // 播放后继续累计（此前暂停也照样触发切引擎）。
                guard wantsToPlayCurrent else { continue }
                waited += 0.5
                let buffered: Double
                let noProgress: Bool
                let speed: Double
                switch kind {
                case .avPlayer:
                    buffered = avEngine.bufferedTime
                    noProgress = !avEngine.hasLoadingProgress
                    speed = avEngine.downloadSpeed
                case .mpv:
                    buffered = mpvEngine.bufferedTime
                    noProgress = (!mpvEngine.hasFileLoaded && duration == 0 && buffered <= currentTime + 0.5 && mpvEngine.downloadSpeed <= PlaybackSignals.progressSpeedThreshold)
                    speed = mpvEngine.downloadSpeed
                }
                let hasByteFlow = speed > PlaybackSignals.progressSpeedThreshold
                // 有字节流入绝不判超时（保护 9.7GB 夸克大文件）；
                // 无字节流入且未出首帧继续累计，避免已读头但解码卡死/黑屏时永远清零无限转圈。
                continuousNoProgress = hasByteFlow ? 0 : (continuousNoProgress + 0.5)
                let otherFailed = EngineFailureMemory.isKnownFailed(kind: otherKind, result: result)
                // 无响应走短预算（7s/8s），已读头未出画走宽松预算（14s/18s）；有速度永不超时（2026-12-27）。
                let budget = max(PlaybackSignals.firstFrameBudget(
                    kind: kind, noProgress: noProgress,
                    downloadSpeed: speed),
                                 minBudget)
                switch PlaybackSignals.watchdogAction(
                    waited: waited, budget: budget,
                    allowAutoSwitch: allowSwitch,
                    hasFirstFrame: hasFirstFrameCurrent,
                    wantsToPlay: wantsToPlayCurrent,
                    otherEngineKnownFailed: otherFailed,
                    continuousNoProgress: continuousNoProgress,
                    downloadSpeed: speed) {
                case .wait:
                    continue
                case .switchEngine:
                    didAutoFallback = true
                    if noProgress {
                        EngineFailureMemory.recordFailure(kind: kind, result: result)
                    }
                    AppLogger.shared.log("PLAYER", "首帧看门狗触发(\(Int(waited))s \(noProgress ? "无进展" : "无首帧"))，自动切换 -> \(otherKind.displayName)")
                    switchEngine(to: otherKind, isAutoFallback: true)
                    return
                case .timeoutError:
                    stopCurrent()
                    if tryAutoLineFailover() { return }
                    timeoutMessage = "加载超时：引擎未出画，源站响应过慢或不支持断点续传，请换一条线路或稍后重试。"
                    AppLogger.shared.log("PLAYER", "第二引擎首帧超时报错 engine=\(kind.displayName) waited=\(Int(waited))s")
                    return
                }
            }
        }
    }

    private func suppressEmbeddedSubtitlesIfExternalActive() {
        guard !subtitleCues.isEmpty else { return }
        switch kind {
        case .avPlayer: avEngine.disableEmbeddedSubtitles()
        case .mpv: mpvEngine.disableEmbeddedSubtitles()
        }
    }

    /// 中途卡顿提示：首帧已出后缓冲持续 20s 且进度未推进，
    /// 给明确超时卡（重试/切引擎），不再无限转圈。进度有推进
    /// 或用户暂停则不触发；缓冲结束即取消。
    private func armStallWatchdog() {
        stallWatchdog?.cancel()
        guard hasFirstFrameCurrent, wantsToPlayCurrent,
              timeoutMessage == nil, errorMessage == nil else { return }
        let expectedURL = result.url
        let startPosition = currentTime
        stallWatchdog = Task { @MainActor in
            var waited = 0.0
            while waited < 20 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, isViewVisible,
                      result.url == expectedURL,
                      timeoutMessage == nil, errorMessage == nil
                else { return }
                if !isBuffering { return }
                guard wantsToPlayCurrent else { continue }
                if currentTime > startPosition + 1 { return }
                // 有下载速度不判卡顿超时，连续无速度才累计。
                let stallSpeed: Double
                switch kind {
                case .avPlayer: stallSpeed = avEngine.downloadSpeed
                case .mpv: stallSpeed = mpvEngine.downloadSpeed
                }
                waited = stallSpeed > PlaybackSignals.progressSpeedThreshold ? 0 : waited + 0.5
            }
            guard isBuffering, wantsToPlayCurrent,
                  currentTime <= startPosition + 1 else { return }
            timeoutMessage = "播放卡顿：缓冲超过 20 秒仍未恢复，源站响应过慢，请重试或切换引擎/线路。"
            AppLogger.shared.log("PLAYER", "中途 stall 超时提示 engine=\(kind.displayName) at=\(Int(currentTime))s")
        }
    }

    private func triggerNextEpisodePreloadIfNeeded() {
        guard !didPreloadNextForEpisode,
              let next = nextEpisode,
              lines.indices.contains(currentLineIndex) else { return }
        didPreloadNextForEpisode = true
        onPreloadNextEpisode?(lines[currentLineIndex], next)
    }

    /// 末尾 35s 触发下一集真预缓冲：重新拿有效直链并排入 AVQueuePlayer（仅前 3s），
    /// 自动连播或点「下一集」时零重载接管，告别切集再等 2~6s。
    private func maybePrebufferNextEpisode() {
        guard !didPrebufferNextForEpisode,
              kind == .avPlayer,
              let onResolveEpisode,
              let next = nextEpisode,
              lines.indices.contains(currentLineIndex),
              PlaybackSignals.shouldPrebufferNextEpisode(
                currentTime: currentTime,
                duration: duration,
                outroStart: skipMarks.outroStart
              ) else { return }
        didPrebufferNextForEpisode = true
        let line = lines[currentLineIndex]
        let expectedEp = currentEpisodeTitle
        nextPrebufferTask?.cancel()
        nextPrebufferTask = Task {
            guard let nextResult = try? await onResolveEpisode(line, next),
                  !Task.isCancelled else { return }
            await MainActor.run {
                guard isViewVisible, kind == .avPlayer,
                      currentEpisodeTitle == expectedEp,
                      PlayerEngineSelection.preferredKind(for: nextResult) == .avPlayer else { return }
                avEngine.prebufferNext(result: nextResult)
            }
        }
    }

    private func playCurrent() {
        let ended = activeState == .ended
        if ended { seek(to: 0); endedHandled = false }
        switch kind {
        case .avPlayer: avEngine.play()
        case .mpv: mpvEngine.play()
        }
        // 暂停恢复重武装（onAppear/切集等路径已武装时不重复：
        // fallbackWatchdog 非空即跳过，避免重置已累计等待）。
        if isViewVisible, !hasFirstFrameCurrent, fallbackWatchdog == nil,
           timeoutMessage == nil {
            scheduleFallbackWatchdog()
        }
    }

    private func pauseCurrent() {
        switch kind {
        case .avPlayer: avEngine.pause()
        case .mpv: mpvEngine.pause()
        }
    }

    private func stopCurrent() {
        switch kind {
        case .avPlayer: avEngine.stop()
        case .mpv: mpvEngine.stop()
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

    /// 切换引擎：保留进度与播放意图（wantsToPlay）。
    /// 旧引擎已出画的手动切换走旧续播路径：新引擎后台暂停
    /// 加载、旧引擎继续播，新首帧就绪才提交，超时/失败放弃
    /// 切换旧引擎无感续播——不再黑屏干等慢引擎探针。
    /// 自动兜底（旧引擎本就卡死）与旧未出画时立即切换，并
    /// 重武装看门狗：手动切 20s 无首帧自动切回，自动兜底的
    /// 第二引擎卡死超时报错（此前自动路径不重武装）。
    private func switchEngine(to newKind: PlayerEngineKind,
                              isAutoFallback: Bool = false,
                              bypassAVPrompt: Bool = false) {
        guard newKind != kind else { cancelPendingSwitch(); return }
        // 手动选 AV 且容器/编码不支持或未知：先提示 + 一键切换，
        // 不静默黑屏等看门狗。自动兜底已由 fallbackKind(for:)
        // 避开不支持的 AV，不在此拦截。
        if !isAutoFallback, !bypassAVPrompt, newKind == .avPlayer {
            switch PlayerEngineSelection.manualSwitchDecision(
                to: newKind, for: result, streamInfo: activeStreamInfo,
                titleHint: "\(title) \(currentLineName)") {
            case .allow:
                break
            case .promptUnsupported(let reason, let suggested):
                avSwitchPrompt = AVSwitchPrompt(
                    reason: reason, suggested: suggested, allowsOverride: false)
                AppLogger.shared.log("PLAYER", "手动选 AV 被拦截（不支持）：\(reason)，建议 \(suggested.displayName)")
                return
            case .promptUnknown(let reason, let suggested):
                avSwitchPrompt = AVSwitchPrompt(
                    reason: reason, suggested: suggested, allowsOverride: true)
                AppLogger.shared.log("PLAYER", "手动选 AV 提示（未知）：\(reason)，建议 \(suggested.displayName)")
                return
            }
        }
        cancelPendingSwitch()
        fallbackWatchdog?.cancel()
        fallbackWatchdog = nil
        timeoutMessage = nil
        // wasPlaying 只取播放意图：缓冲中 isPlaying=false、出错/
        // 自动兜底也不代表用户要播，暂停态切引擎保持暂停。
        let wants = wantsToPlayCurrent
        // 手动切引擎立即停旧引擎、释放源站连接与硬解资源，直接在前景层切目标引擎：
        // 后台并发预加载在单连接/限速源及真机 opacity(0) 隐藏 Metal 层下会让 mpv 20s 超时。
        let position = currentTime
        stopCurrent()
        kind = newKind
        AppLogger.shared.log("PLAYER", "\(isAutoFallback ? "自动兜底" : "手动")切换引擎 -> \(newKind.displayName) at=\(Int(position))s")
        showToast(isAutoFallback ? "已自动切换至 \(newKind.displayName)" : "已切换至 \(newKind.displayName)")
        loadCurrent(startAt: position, forceFreshAsset: true)
        if wants {
            playCurrent()
            if isAutoFallback {
                scheduleFallbackWatchdog(
                    minBudget: newKind == .avPlayer ? 20 : 22,
                    allowAutoSwitch: false)
            } else {
                didAutoFallback = false
                scheduleFallbackWatchdog(minBudget: 18,
                                         allowAutoSwitch: true)
            }
        }
    }

    /// 旧续播切换发起：目标引擎暂停加载当前集（表面挂在旧
    /// 表面之下），轮询就绪/报错/20s 超时。
    private func startPendingSwitch(to newKind: PlayerEngineKind) {
        pendingSwitchKind = newKind
        showToast("正在切换至 \(newKind.displayName)…")
        AppLogger.shared.log("PLAYER", "旧引擎续播切换 -> \(newKind.displayName) at=\(Int(currentTime))s（旧引擎继续播）")
        switch newKind {
        case .avPlayer:
            avEngine.pause()
            avEngine.load(result: result, startAt: currentTime)
        case .mpv:
            mpvEngine.pause()
            mpvEngine.load(result: result, startAt: currentTime)
        }
        pendingSwitchTask = Task { @MainActor in
            var waited = 0.0
            while waited < 20 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                waited += 0.25
                guard !Task.isCancelled, isViewVisible,
                      pendingSwitchKind == newKind else { return }
                let newError: String?
                let newFirstFrame: Bool
                let newRestarted: Bool
                let newDuration: Double
                let newSize: CGSize
                switch newKind {
                case .avPlayer:
                    newError = avEngine.errorMessage
                    newFirstFrame = avEngine.hasFirstFrame
                    newRestarted = avEngine.hasFirstFrame
                    newDuration = avEngine.duration
                    newSize = avEngine.videoSize
                case .mpv:
                    newError = mpvEngine.errorMessage
                    newFirstFrame = mpvEngine.hasFirstFrame
                    newRestarted = mpvEngine.hasPlaybackRestarted
                    newDuration = mpvEngine.duration
                    newSize = mpvEngine.videoSize
                }
                if newError != nil {
                    abandonPendingSwitch(
                        toast: "\(newKind.displayName) 加载失败，已继续当前引擎")
                    return
                }
                let ready = PlaybackSignals.pendingEngineReady(
                    kind: newKind,
                    hasFirstFrame: newFirstFrame,
                    hasPlaybackRestarted: newRestarted,
                    duration: newDuration,
                    videoWidth: Double(newSize.width),
                    videoHeight: Double(newSize.height))
                if ready {
                    commitPendingSwitch(to: newKind, waited: waited)
                    return
                }
            }
            guard pendingSwitchKind == newKind else { return }
            abandonPendingSwitch(
                toast: "\(newKind.displayName) 加载超时，已继续当前引擎")
        }
    }

    /// 新首帧就绪提交切换：对齐旧引擎当前进度后换表面，
    /// 播放意图以提交时刻旧引擎 wantsToPlay 为准。
    private func commitPendingSwitch(to newKind: PlayerEngineKind,
                                     waited: Double) {
        let wants = wantsToPlayCurrent
        let position = currentTime
        pendingSwitchTask = nil
        pendingSwitchKind = nil
        stopCurrent()
        kind = newKind
        ownedSession.activeURL = result.url
        ownedSession.activeKind = newKind
        let newPosition: Double
        switch newKind {
        case .avPlayer: newPosition = avEngine.currentTime
        case .mpv: newPosition = mpvEngine.currentTime
        }
        if abs(newPosition - position) > 1.5 {
            seek(to: position)
        }
        if wants {
            playCurrent()
            didAutoFallback = false
            scheduleFallbackWatchdog(minBudget: 15, allowAutoSwitch: true)
        }
        showToast("已切换至 \(newKind.displayName)")
        AppLogger.shared.log("PLAYER", "旧续播切换提交 -> \(newKind.displayName) 等待=\(String(format: "%.1f", waited))s at=\(Int(position))s")
    }

    /// 放弃待切换：停目标引擎，旧引擎全程未停、无感续播。
    private func abandonPendingSwitch(toast: String) {
        guard let pending = pendingSwitchKind else { return }
        pendingSwitchTask = nil
        pendingSwitchKind = nil
        switch pending {
        case .avPlayer: avEngine.stop()
        case .mpv: mpvEngine.stop()
        }
        showToast(toast)
        AppLogger.shared.log("PLAYER", "旧续播切换放弃 -> \(pending.displayName)，继续 \(kind.displayName)")
    }

    private func toggleMPVHardwareDecode() {
        var updated = AppStore.shared.settings
        updated.mpvHardwareDecode.toggle()
        AppStore.shared.saveSettings(updated)
        mpvHardwareDecodeEnabled = updated.mpvHardwareDecode
        mpvEngine.setHardwareDecode(enabled: updated.mpvHardwareDecode)
        if MPVPlayerEngine.isSimulatorBuild {
            showToast(updated.mpvHardwareDecode ? "已开启硬解偏好（模拟器仅软解）" : "已关闭硬解偏好")
        } else {
            // 开关只下发偏好，真实解码器以引擎回报标签为准。
            showToast(updated.mpvHardwareDecode ? "已开启硬解偏好" : "已关闭硬解偏好")
        }
    }

    private func cancelPendingSwitch() {
        pendingSwitchTask?.cancel()
        pendingSwitchTask = nil
        if let pending = pendingSwitchKind {
            pendingSwitchKind = nil
            switch pending {
            case .avPlayer: avEngine.stop()
            case .mpv: mpvEngine.stop()
            }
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

    /// 外挂字幕自动加载（引擎无关渲染，双引擎共用）：
    /// 源 subt 直链优先；无 subt 时用网盘浏览同目录上下文
    /// （只消费一次）。有候选但下载/解析失败、或网盘同目录
    /// 确无字幕，都明示 toast，不静默。用户已手动导入/搜索
    /// 字幕时不覆盖。
    private func loadExternalSubtitleDeferred() {
        subtitleTask?.cancel()
        let playURL = URL(string: result.url)
        let playHeaders = result.headers
        let resultURL = result.url
        if let raw = result.subtitleURL, let url = URL(string: raw) {
            let headers = ExternalSubtitleLoader.headers(
                forSubtitleURL: url, playURL: playURL,
                playHeaders: playHeaders)
            let fileName = url.lastPathComponent.isEmpty
                ? "subtitle.srt" : url.lastPathComponent
            subtitleTask = Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                let cues = await ExternalSubtitleLoader.fetch(
                    url: url, headers: headers, fileName: fileName)
                await MainActor.run {
                    guard result.url == resultURL,
                          result.subtitleURL == raw else { return }
                    applyExternalSubtitle(
                        cues: cues,
                        loadedToast: "同目录字幕已加载 \(cues.count) 条",
                        failedToast: "同目录字幕加载失败，可在设置中在线搜索或导入")
                }
            }
            return
        }
        guard let context = cloudSubtitle, !cloudSubtitleConsumed else {
            return
        }
        cloudSubtitleConsumed = true
        subtitleTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            let outcome = await context.load()
            await MainActor.run {
                guard result.url == resultURL else { return }
                switch outcome {
                case .loaded(let fileName, let cues):
                    applyExternalSubtitle(
                        cues: cues,
                        loadedToast: "同目录字幕已加载：\(fileName)（\(cues.count) 条）",
                        failedToast: "同目录字幕「\(fileName)」解析失败，可在设置中在线搜索或导入")
                case .none:
                    if subtitleCues.isEmpty {
                        showToast("同目录未找到字幕文件，可在设置中在线搜索或导入")
                    }
                    AppLogger.shared.log("PLAYER", "网盘同目录无字幕候选")
                case .failed(let fileName):
                    if subtitleCues.isEmpty {
                        showToast("同目录字幕「\(fileName)」下载失败，可在设置中在线搜索或导入")
                    }
                    AppLogger.shared.log(
                        "PLAYER", "网盘同目录字幕下载失败 file=\(fileName)")
                }
            }
        }
    }

    private func applyExternalSubtitle(cues: [SubtitleCue],
                                       loadedToast: String,
                                       failedToast: String) {
        // 用户已手动加载字幕：不覆盖他的选择。
        guard subtitleCues.isEmpty else { return }
        if cues.isEmpty {
            showToast(failedToast)
            AppLogger.shared.log("PLAYER", "外挂字幕自动加载为空/失败")
        } else {
            subtitleCues = cues
            subtitleOffset = 0
            showToast(loadedToast)
            AppLogger.shared.log(
                "PLAYER", "外挂字幕自动加载 \(cues.count) 条 engine=\(kind.displayName)")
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
        guard case .success(let url) = result else { return }
        let fileName = url.lastPathComponent
        Task.detached(priority: .userInitiated) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { return }
            let parsed = SubtitleParser.parse(data: data, fileName: fileName)
            await MainActor.run {
                subtitleCues = parsed
                showToast(parsed.isEmpty ? "字幕解析失败" : "字幕已加载 \(parsed.count) 条")
            }
        }
    }

    private func importDanmaku(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let fileName = url.lastPathComponent
        Task.detached(priority: .userInitiated) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { return }
            let parsed = DanmakuParser.parse(data: data, fileName: fileName)
            await MainActor.run {
                danmakuItems = parsed
                danmakuOn = !parsed.isEmpty
                showToast(parsed.isEmpty ? "弹幕解析失败" : "已加载弹幕 \(parsed.count) 条")
            }
        }
    }

    private func refreshTracks() {
        switch kind {
        case .avPlayer: avEngine.refreshTracks()
        case .mpv: mpvEngine.refreshTracks()
        }
    }

    private var subtitleFontSize: CGFloat {
        switch dynamicTypeSize {
        case .xSmall, .small, .medium, .large: return 17
        case .xLarge: return 19
        case .xxLarge, .xxxLarge: return 21
        default: return 23
        }
    }

    private var tracksSheet: some View {
        NavigationStack {
            MMFormPage(bottomInset: 32) {
                let tracks: [PlayerTrack] = {
                    switch kind {
                    case .avPlayer: return avEngine.tracks
                    case .mpv: return mpvEngine.tracks
                    }
                }()
                MMFormSection(title: "音轨 / 字幕轨") {
                    if tracks.isEmpty {
                        Text("当前媒体没有可切换的音轨/字幕轨")
                            .foregroundColor(MMDesign.textSecondary)
                            .mmFormRow()
                    }
                    if !subtitleCues.isEmpty {
                        // 外挂字幕独立于内封轨：无内封轨时也要有关闭入口。
                        Button {
                            subtitleCues = []
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "captions.bubble")
                                    .font(.system(.headline))
                                    .frame(width: 28)
                                Text("关闭外挂字幕")
                                Spacer()
                            }
                            .mmFormRow()
                        }
                        .buttonStyle(MMPressStyle(scale: 0.99))
                        .accessibilityLabel("关闭外挂字幕")
                    }
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        if index > 0 { MMFormDivider() }
                        Button {
                            // 选内封字幕轨 = 切回内封，清外挂防双显；
                            // 选「关闭字幕」同样清外挂，否则关不掉。
                            if track.kind == .subtitle {
                                subtitleCues = []
                            }
                            switch kind {
                            case .avPlayer: avEngine.selectTrack(track)
                            case .mpv: mpvEngine.selectTrack(track)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: track.kind == .audio ? "waveform" : "captions.bubble")
                                    .font(.system(.headline))
                                    .frame(width: 28)
                                Text(track.title)
                                Spacer()
                                if track.selected {
                                    Image(systemName: "checkmark")
                                        .font(.system(.subheadline, weight: .semibold))
                                }
                            }
                            .mmFormRow()
                        }
                        .buttonStyle(MMPressStyle(scale: 0.99))
                        .accessibilityLabel("\(track.kind == .audio ? "音轨" : "字幕轨") \(track.title)")
                        .accessibilityHint(track.selected ? "当前轨道" : "切换到这条轨道")
                        .accessibilityAddTraits(track.selected ? [.isButton, .isSelected] : [.isButton])
                    }
                }
                MMFormSection(title: "外挂字幕偏移") {
                    HStack {
                        Button { subtitleOffset -= 0.5 } label: {
                            Text("-0.5s")
                                .frame(minWidth: 64, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("字幕提前 0.5 秒")
                        Spacer()
                        Text(String(format: "%+.1fs", subtitleOffset))
                            .monospacedDigit()
                            .accessibilityLabel("当前字幕偏移 \(String(format: "%+.1f", subtitleOffset)) 秒")
                        Spacer()
                        Button { subtitleOffset += 0.5 } label: {
                            Text("+0.5s")
                                .frame(minWidth: 64, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("字幕延后 0.5 秒")
                    }
                    .mmFormRow()
                }
            }
            .navigationTitle("音轨 / 字幕轨")
            .mmNavigationBar()
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .presentationDetents([.medium, .large])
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
        switch kind {
        case .avPlayer: avEngine.captureFrame(completion: save)
        case .mpv: mpvEngine.captureFrame(completion: save)
        }
    }

    private func setSleepTimer(minutes: Int) {
        sleepTask?.cancel()
        sleepTimerMinutes = minutes
        guard minutes > 0 else { showToast("定时关闭已取消"); return }
        let task = DispatchWorkItem { [self] in
            sleepTimerMinutes = 0
            pauseCurrent()
            showToast("定时关闭：已暂停")
        }
        sleepTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(minutes * 60), execute: task)
        showToast("\(minutes) 分钟后暂停")
    }

    private func togglePictureInPicture() {
        // 画中画仅 AVPlayer（mpv 无 PiP，控制层已禁用入口）。
        guard let pip = pipController else {
            showToast("当前设备不支持画中画")
            return
        }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else if pip.isPictureInPicturePossible {
            pip.startPictureInPicture()
        } else {
            showToast("请等待视频出画后再开启画中画")
        }
    }

    private func flushQueuedImporter() {
        guard let queued = queuedImportKind else { return }
        queuedImportKind = nil
        activeImportKind = queued
        showFileImporter = true
    }

    private func markIntro() {
        skipMarks.introEnd = currentTime
        SkipMarkStore.save(skipMarks, for: skipMarkKey)
        showToast("已设片头为 \(Self.formatTime(currentTime))")
    }

    private func markOutro() {
        skipMarks.outroStart = currentTime
        SkipMarkStore.save(skipMarks, for: skipMarkKey)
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
        if !currentEpisodeTitle.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = currentEpisodeTitle
        }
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
        } else if lines.isEmpty {
            onNextEpisode?()
        }
    }

    private var cloudAlertMessage: String {
        guard let context = cloudLoginContext else { return "" }
        let provider = context.prompt.provider.displayName
        let head = context.prompt.isExpired
            ? "\(provider)登录已失效，重新扫码后自动重试播放。"
            : "这条线路需要\(provider)登录，扫码存 Cookie 后自动重试播放。"
        let raw = context.prompt.message
        return raw.isEmpty ? head : "\(raw)\n\(head)"
    }

    /// 引擎加载失败错误卡的扫码上下文（provider 可推断且无账号才挂按钮）。
    private func currentCloudContext() -> CloudRetryContext? {
        guard lines.indices.contains(currentLineIndex) else { return nil }
        let line = lines[currentLineIndex]
        guard let episode = line.episodes.first(where: { $0.title == currentEpisodeTitle }),
              let provider = CloudLoginDetector.engineErrorProvider(
                lineName: line.name, episode: episode,
                proxyURL: result.url, accounts: store.cloudAccounts)
        else { return nil }
        return CloudRetryContext(
            prompt: CloudLoginDetector.Prompt(
                provider: provider, message: "",
                sourceId: sourceId, isExpired: false),
            line: line, episode: episode)
    }

    /// 呈现扫码 sheet：先暂停在播（同机操作必然打断），取消后恢复。
    private func presentCloudQR(_ context: CloudRetryContext) {
        wasPlayingBeforeCloudQR = isPlaying
        pauseCurrent()
        closeEpisodes()
        cloudQRContext = context
    }

    /// 缺 Cookie 时先换到不依赖该网盘的线路（同集），能播不弹窗。
    private func tryCloudLineFailover(context: CloudRetryContext) -> Bool {
        guard lineFailoverCount < LineFailoverPolicy.maxAutoSwitches else { return false }
        var tried = lineFailoverTried
        tried.insert(context.line.name)
        for line in lines where !tried.contains(line.name) {
            guard let candidate = line.episodes.first(
                where: { $0.title == context.episode.title }) else { continue }
            let lineProvider = CloudLoginDetector.inferProvider(
                message: nil, urlHint: candidate.urlHint,
                lineName: line.name, flag: candidate.flag, proxyURL: nil)
            if let lineProvider,
               lineProvider == context.prompt.provider
                || !store.cloudAccounts.contains(where: { $0.kind == lineProvider }) {
                continue
            }
            lineFailoverTried = tried
            lineFailoverCount += 1
            pendingCloudContext = context
            AppLogger.shared.log(
                "PLAYER",
                "缺Cookie先换线 \(context.line.name) -> \(line.name) \(candidate.title)")
            selectEpisode(line, candidate, isAutoLineFailover: true)
            return true
        }
        return false
    }

    /// 全屏死线自动顺延换线：双引擎均失败且未出画时自动跳到下一条含目标集的线路（最多 2 次）。
    @discardableResult
    private func tryAutoLineFailover() -> Bool {
        guard onResolveEpisode != nil, lines.indices.contains(currentLineIndex) else { return false }
        let failedLine = lines[currentLineIndex]
        var tried = lineFailoverTried
        tried.insert(failedLine.name)
        let epIdx = failedLine.episodes.firstIndex(where: { $0.title == currentEpisodeTitle })
        guard let candidate = LineFailoverPolicy.nextCandidate(
            lines: lines,
            currentLineIndex: currentLineIndex,
            episodeTitle: currentEpisodeTitle,
            episodeIndex: epIdx,
            triedLineNames: tried,
            switchesSoFar: lineFailoverCount
        ) else {
            return false
        }
        lineFailoverTried = tried
        lineFailoverCount += 1
        AppLogger.shared.log(
            "PLAYER",
            "全屏死线自动换线(\(lineFailoverCount)/\(LineFailoverPolicy.maxAutoSwitches)) \(failedLine.name) -> \(candidate.line.name) \(candidate.episode.title)"
        )
        selectEpisode(candidate.line, candidate.episode, isAutoLineFailover: true)
        return true
    }

    /// 抽屉内切换线路/剧集：经详情页回调解析直链，成功后换源续播。
    /// 同集换线路自动保留当前进度；切新集自动应用片头跳过点，减少双倍缓冲。
    private func selectEpisode(_ line: PlayLine, _ episode: PlayEpisode,
                               isAutoLineFailover: Bool = false) {
        guard let onResolveEpisode else { return }
        if !isAutoLineFailover {
            lineFailoverTried.removeAll()
            lineFailoverCount = 0
        }
        selectGeneration += 1
        let generation = selectGeneration
        resolvingEpisodeId = episode.id
        Task {
            do {
                let newResult = try await onResolveEpisode(line, episode)
                guard generation == selectGeneration, isViewVisible else { return }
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
                didPrebufferNextForEpisode = false
                nextPrebufferTask?.cancel()
                nextPrebufferTask = nil
                endedHandled = false
                // 抽屉切集清旧集超时卡/stall：此前 timeoutMessage
                // 残留，新集已在加载仍盖着旧集失败卡且看门狗被挡。
                timeoutMessage = nil
                stallWatchdog?.cancel()
                stallWatchdog = nil
                // 切集清残留：旧字幕/弹幕不能串到新集（弹幕随后延迟重拉）。
                subtitleCues = []
                subtitleOffset = 0
                danmakuItems = []
                danmakuOn = false
                skipMarks = SkipMarkStore.marks(for: skipMarkKey)
                // 跳片头起播：新集直接从片头结束点 load，同集换线保留进度。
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
                // 加载已提交才通知详情页写 fullscreenSync/历史：
                // 解析阶段提前写会在连点/退出丢弃本集时污染小窗同步。
                pendingCloudContext = nil
                onEpisodeCommitted?(line, episode, newResult)
                scheduleFallbackWatchdog()
                loadSourceDanmakuDeferred()
                loadExternalSubtitleDeferred()
                closeEpisodes()
                if isAutoLineFailover {
                    showToast("原线路不可用，已自动切换至 \(line.name)")
                } else {
                    showToast(isSameEpisode ? "已切换线路 \(line.name)" : "已切换到 \(episode.title)")
                }
                AppLogger.shared.log("PLAYER", "抽屉切换 \(line.name) \(episode.title) startAt=\(Int(startAt))s")
            } catch {
                if generation == selectGeneration, isViewVisible {
                    // 缺网盘 Cookie：先换非该网盘线路，能播不弹窗；
                    // 换线耗尽/无可换才弹窗扫码（替代原 toast）。
                    if let prompt = CloudLoginDetector.prompt(
                        error: error, lineName: line.name, episode: episode,
                        sourceId: sourceId, accounts: store.cloudAccounts) {
                        let context = CloudRetryContext(
                            prompt: prompt, line: line, episode: episode)
                        if tryCloudLineFailover(context: context) { return }
                        closeEpisodes()
                        cloudLoginContext = context
                        CloudLoginDetector.markShown(prompt)
                        return
                    }
                    if isAutoLineFailover {
                        currentLineIndex = lines.firstIndex(where: { $0.id == line.id }) ?? currentLineIndex
                        if tryAutoLineFailover() { return }
                        if let pending = pendingCloudContext {
                            pendingCloudContext = nil
                            closeEpisodes()
                            cloudLoginContext = pending
                            CloudLoginDetector.markShown(pending.prompt)
                            return
                        }
                    }
                    showToast("解析失败：\(error.localizedDescription)")
                }
            }
            if generation == selectGeneration { resolvingEpisodeId = nil }
        }
    }

    // MARK: - 复验收驱动（-MMAcceptance detail，无参数不动作）
    /// 全屏段：确认方向/在播/进度推进 → 切引擎验画面状态一致 → 关闭返回小窗。
    /// 双引擎加速一致性验收（-MMAcceptance engine-parity
    /// -MMAcceptanceEngineSteps <步骤表>）：步骤逗号分隔——
    /// observe:<秒> 观察卡顿/速率/进度推进；<kind> 手动切引擎
    /// 计首帧；avPrompt:<停留秒> 手动选 AV 验弹窗（停留供截图）；
    /// avSuggested 点弹窗一键切换；autoFallback 走 otherKind
    /// 自动兜底验不落 AV。全部走与控制层相同的 switchEngine
    /// 路径，结果逐行写 acceptance.jsonl。无参数不动作。
    @MainActor
    private func runAcceptanceEngineParity() async {
        func speedInfo() -> (mbps: Double, label: String, buffered: Double) {
            switch kind {
            case .avPlayer:
                return (avEngine.downloadSpeed / 1_000_000,
                        avEngine.timeline.downloadSpeedLabel,
                        avEngine.bufferedTime)
            case .mpv:
                return (mpvEngine.downloadSpeed / 1_000_000,
                        mpvEngine.timeline.downloadSpeedLabel,
                        mpvEngine.bufferedTime)
            }
        }
        func state() -> [String: String] {
            let sp = speedInfo()
            return ["kind": kind.rawValue,
                    "playing": "\(isPlaying)",
                    "firstFrame": "\(hasFirstFrameCurrent)",
                    "buffering": "\(isBuffering)",
                    "pos": String(format: "%.2f", currentTime),
                    "duration": String(format: "%.1f", duration),
                    "videoSize": "\(Int(videoSize.width))x\(Int(videoSize.height))",
                    "speedMBps": String(format: "%.2f", sp.mbps),
                    "speedLabel": sp.label,
                    "bufferedSec": String(format: "%.1f", sp.buffered),
                    "error": errorMessage ?? ""]
        }
        func waitFirstFrame(timeout: Double) async -> Bool {
            // 只等首帧：isPlaying 是 UI 播放意图派生态，切引擎后
            // 偶发 false 但进度持续推进（2026-12-23 实测），以
            // 首帧+后续 observe 进度推进为准。
            await AcceptanceMode.waitUntil(timeout: timeout) {
                hasFirstFrameCurrent
            }
        }
        func observe(seconds: Double) async {
            var dict = state()
            dict["observeSec"] = "\(Int(seconds))"
            AcceptanceMode.report("parityObserveStart", dict)
            let startPos = currentTime
            var stalls = 0
            var stallSec = 0.0
            var wasBuffering = false
            var speedSum = 0.0
            var speedMax = 0.0
            var speedSamples = 0
            var elapsed = 0.0
            while elapsed < seconds {
                await AcceptanceMode.sleep(0.5)
                elapsed += 0.5
                if isBuffering, hasFirstFrameCurrent {
                    stallSec += 0.5
                    if !wasBuffering { stalls += 1 }
                }
                wasBuffering = isBuffering
                let mbps = speedInfo().mbps
                if mbps > 0 {
                    speedSum += mbps
                    speedMax = max(speedMax, mbps)
                    speedSamples += 1
                }
            }
            var end = state()
            end["observeSec"] = "\(Int(seconds))"
            end["posAdvance"] = String(format: "%.2f", currentTime - startPos)
            end["stalls"] = "\(stalls)"
            end["stallSec"] = String(format: "%.1f", stallSec)
            end["speedAvgMBps"] = speedSamples > 0
                ? String(format: "%.2f", speedSum / Double(speedSamples)) : "0"
            end["speedMaxMBps"] = String(format: "%.2f", speedMax)
            AcceptanceMode.report("parityObserveEnd", end)
        }
        func switchAndMeasure(to target: PlayerEngineKind,
                              autoFallback: Bool = false) async {
            let from = kind
            let at = Date()
            var start = state()
            start["from"] = from.rawValue
            start["to"] = target.rawValue
            start["autoFallback"] = "\(autoFallback)"
            AcceptanceMode.report("paritySwitchStart", start)
            switchEngine(to: target, isAutoFallback: autoFallback)
            let ok = await waitFirstFrame(timeout: 55)
            var end = state()
            end["from"] = from.rawValue
            end["to"] = target.rawValue
            end["autoFallback"] = "\(autoFallback)"
            end["landedKind"] = kind.rawValue
            end["switchToFirstFrameMs"] = "\(Int(Date().timeIntervalSince(at) * 1000))"
            end["settled"] = "\(ok && kind == target)"
            AcceptanceMode.report("paritySwitchEnd", end)
        }

        await AcceptanceMode.sleep(2.5)
        AcceptanceMode.report("parityStart", state())
        let stepsRaw = AcceptanceMode.arg("-MMAcceptanceEngineSteps") ?? ""
        for token in stepsRaw.split(separator: ",").map(String.init) {
            if token.hasPrefix("observe:"),
               let sec = Double(token.dropFirst("observe:".count)) {
                await observe(seconds: sec)
            } else if token.hasPrefix("avPrompt") {
                let hold = token.split(separator: ":").last
                    .flatMap { Double($0) } ?? 3
                let from = kind
                switchEngine(to: .avPlayer)
                await AcceptanceMode.sleep(1.5)
                var dict = state()
                dict["from"] = from.rawValue
                dict["promptShown"] = "\(avSwitchPrompt != nil)"
                dict["suggested"] = avSwitchPrompt?.suggested.rawValue ?? "none"
                dict["allowsOverride"] = "\(avSwitchPrompt?.allowsOverride ?? false)"
                dict["reason"] = avSwitchPrompt?.reason ?? ""
                AcceptanceMode.report("parityAVPrompt", dict)
                // 停留供外部脚本截图弹窗。
                await AcceptanceMode.sleep(max(hold, 0))
            } else if token == "avSuggested" {
                // 与弹窗「切换到建议引擎」按钮同一动作。
                guard let prompt = avSwitchPrompt else {
                    AcceptanceMode.report("parityAVSuggested",
                                          ["promptShown": "false"])
                    continue
                }
                let suggested = prompt.suggested
                avSwitchPrompt = nil
                if suggested == kind {
                    var dict = state()
                    dict["suggested"] = suggested.rawValue
                    dict["alreadyOnSuggested"] = "true"
                    AcceptanceMode.report("parityAVSuggested", dict)
                } else {
                    await switchAndMeasure(to: suggested)
                }
            } else if token == "autoFallback" {
                // 与看门狗/报错自动兜底同一入口：otherKind 判定
                // 不支持 AV 时兜底返回 mpv 自身，不得落 AV 黑屏。
                let target = otherKind
                var dict = state()
                dict["fallbackTarget"] = target.rawValue
                AcceptanceMode.report("parityAutoFallbackTarget", dict)
                await switchAndMeasure(to: target, autoFallback: true)
            } else if let target = PlayerEngineKind(rawValue: token) {
                await switchAndMeasure(to: target)
            } else {
                AcceptanceMode.report("parityUnknownStep", ["step": token])
            }
        }
        AcceptanceMode.report("parityDone", state())
        closePlayer()
    }

    @MainActor
    private func runAcceptanceFullscreen() async {
        func state() -> [String: String] {
            let first: Bool
            switch kind {
            case .avPlayer: first = avEngine.hasFirstFrame
            case .mpv: first = mpvEngine.hasFirstFrame || mpvEngine.hasPlaybackRestarted
            }
            var dict: [String: String] = ["kind": kind.rawValue,
                    "sessionKind": ownedSession.activeKind?.rawValue ?? "none",
                    "playing": "\(isPlaying)", "firstFrame": "\(first)",
                    "pos": String(format: "%.2f", currentTime),
                    "duration": String(format: "%.1f", duration),
                    "videoSize": "\(Int(videoSize.width))x\(Int(videoSize.height))",
                    "title": title, "ep": currentEpisodeTitle,
                    "orientation": AcceptanceMode.orientationName,
                    "landscapeLayout": "\(isLandscapeLayout)"]
            #if MM_MPV_ENGINE
            dict["metalBounds"] = "\(Int(mpvEngine.metalView.bounds.width))x\(Int(mpvEngine.metalView.bounds.height))"
            dict["drawable"] = "\(Int(mpvEngine.metalView.metalLayer.drawableSize.width))x\(Int(mpvEngine.metalView.metalLayer.drawableSize.height))"
            dict["contentsScale"] = "\(mpvEngine.metalView.metalLayer.contentsScale)"
            dict["gravity"] = mpvEngine.metalView.metalLayer.contentsGravity.rawValue
            let mv = mpvEngine.metalView
            dict["metalFrame"] = "\(Int(mv.frame.origin.x)),\(Int(mv.frame.origin.y)) \(Int(mv.frame.width))x\(Int(mv.frame.height))"
            dict["superBounds"] = mv.superview.map { "\(Int($0.bounds.width))x\(Int($0.bounds.height))" } ?? "none"
            dict["windowBounds"] = mv.window.map { "\(Int($0.bounds.width))x\(Int($0.bounds.height))" } ?? "none"
            dict["transform"] = "\(mv.transform.a),\(mv.transform.d)"
            #endif
            return dict
        }
        await AcceptanceMode.sleep(2.5)
        let snap1 = state()
        AcceptanceMode.report("fullscreenState", snap1)
        await AcceptanceMode.sleep(3)
        var snap2 = state()
        snap2["posAdvance"] = String(format: "%.2f",
            (Double(snap2["pos"] ?? "0") ?? 0) - (Double(snap1["pos"] ?? "0") ?? 0))
        AcceptanceMode.report("fullscreenPlaying", snap2)
        await AcceptanceMode.sleep(5)
        AcceptanceMode.report("fullscreenSettled", state())
        // 切引擎（与控制层「播放引擎」同一 switchEngine 路径）。
        // -MMAcceptanceEngine <kind> 指定目标引擎（如 mpv），
        // 缺省走兜底轮换。
        let from = kind
        let target = AcceptanceMode.arg("-MMAcceptanceEngine")
            .flatMap(PlayerEngineKind.init(rawValue:)) ?? otherKind
        let switchAt = Date()
        switchEngine(to: target)
        // settled：切到目标引擎出画，或看门狗兜底切回原引擎出画
        // （手动切慢引擎 20s 无首帧自动切回，属预期兜底）。
        let ok = await AcceptanceMode.waitUntil(timeout: 55) {
            isPlaying && state()["firstFrame"] == "true"
                && (kind != from
                    || Date().timeIntervalSince(switchAt) > 22)
        }
        var sw = state()
        sw["from"] = from.rawValue
        sw["switchMs"] = "\(Int(Date().timeIntervalSince(switchAt) * 1000))"
        sw["settled"] = "\(ok)"
        AcceptanceMode.report("engineSwitched", sw)
        await AcceptanceMode.sleep(3)
        var sw2 = state()
        sw2["posAdvance"] = String(format: "%.2f",
            (Double(sw2["pos"] ?? "0") ?? 0) - (Double(sw["pos"] ?? "0") ?? 0))
        AcceptanceMode.report("engineSwitchedPlaying", sw2)
        AcceptanceMode.report("fullscreenClose")
        closePlayer()
    }

    /// 退出播放页：横屏先请求回竖屏，监听到竖屏落地即刻关闭（兜底上限 450ms），避免硬等 550ms 拖沓。
    private func closePlayer() {
        guard isLandscapeLayout else {
            OrientationManager.restorePortrait()
            dismiss()
            return
        }
        pendingCloseAfterPortrait = true
        OrientationManager.restorePortrait()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            guard pendingCloseAfterPortrait else { return }
            pendingCloseAfterPortrait = false
            dismissWithoutAnimation()
        }
    }

    private func dismissWithoutAnimation() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { dismiss() }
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
    /// 横屏 280~360（iPad 不再过窄），竖屏取屏宽 72% 并封顶 340，
    /// 至少留 64pt 遮罩可点区；字号上限 AX2。
    private var episodeDrawerOverlay: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            let preferredWidth = isLandscape
                ? min(max(geo.size.width * 0.34, 280), 360)
                : min(max(geo.size.width * 0.72, 280), 340)
            let drawerWidth = min(preferredWidth, max(geo.size.width - 64, 220))
            ZStack(alignment: .trailing) {
                Color.black.opacity(showEpisodes ? 0.45 : 0)
                    .ignoresSafeArea()
                    .onTapGesture { closeEpisodes() }
                    .allowsHitTesting(showEpisodes)
                    .mmAnimation(MMDesign.Motion.drawer, value: showEpisodes)
                episodeDrawerPanel(width: drawerWidth)
                    // 关闭态整块移出屏幕右边缘外（须含横屏安全区内缩，
                    // 否则只移出安全区、屏幕边缘仍露一截），打开时滑入。
                    .offset(x: showEpisodes ? drawerDragOffset
                               : geo.size.width + geo.safeAreaInsets.trailing + 80)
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
                        .font(.system(.callout, weight: .semibold))
                        .foregroundColor(.white)
                        .accessibilityAddTraits(.isHeader)
                    Text(currentEpisodeTitle.isEmpty
                         ? mediaTitle : "\(mediaTitle) · 正在播放 \(currentEpisodeTitle)")
                        .font(.system(.caption))
                        .foregroundColor(.white.opacity(0.72))
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
                Button {
                    closeEpisodes()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(.caption, weight: .bold))
                        .foregroundColor(.white.opacity(0.85))
                        .frame(width: 44, height: 44)
                        .background(Color.white.opacity(0.14))
                        .clipShape(Circle())
                        .contentShape(Circle())
                }
                .accessibilityLabel("关闭选集")
                .accessibilityHint("关闭右侧选集抽屉")
            }
            .padding(.horizontal, 14)
            .padding(.top, 13)
            .padding(.bottom, 10)

            // 线路 pill（横滑，打开与切线时自动滚到当前选中线路）
            ScrollViewReader { lineProxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                            Button {
                                withMMAnimation(MMDesign.Motion.snappy) {
                                    drawerLineIndex = index
                                }
                            } label: {
                                Text(line.name)
                                    .font(.system(.caption, weight: .semibold))
                                    .foregroundColor(index == drawerLineIndex
                                                     ? .black : .white.opacity(0.85))
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 44)
                                    .contentShape(Capsule())
                                    .background(index == drawerLineIndex
                                                ? Color.white : Color.white.opacity(0.14))
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("线路 \(line.name)")
                            .accessibilityHint(index == drawerLineIndex
                                               ? "当前浏览线路" : "查看这条线路的剧集")
                            .accessibilityAddTraits(index == drawerLineIndex
                                                    ? [.isButton, .isSelected] : [.isButton])
                            .id(index)
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .onAppear {
                    guard lines.indices.contains(drawerLineIndex) else { return }
                    DispatchQueue.main.async { lineProxy.scrollTo(drawerLineIndex, anchor: .center) }
                }
                .onChange(of: showEpisodes) { open in
                    guard open, lines.indices.contains(drawerLineIndex) else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        lineProxy.scrollTo(drawerLineIndex, anchor: .center)
                    }
                }
                .onChange(of: drawerLineIndex) { idx in
                    guard lines.indices.contains(idx) else { return }
                    withMMAnimation(MMDesign.Motion.snappy) {
                        lineProxy.scrollTo(idx, anchor: .center)
                    }
                }
            }
            .padding(.bottom, 10)

            if let resolvingEpisodeTitle {
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.8)
                    Text("正在解析「\(resolvingEpisodeTitle)」…")
                        .font(.system(.footnote, weight: .medium))
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("正在解析 \(resolvingEpisodeTitle)")
            }

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 0.5)
                .padding(.horizontal, 14)

            if let line = drawerLine {
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8),
                                                 count: width >= 340 ? 4 : 3),
                                  spacing: 8) {
                            ForEach(line.episodes) { episode in
                                episodeCell(line: line, episode: episode)
                            }
                        }
                        .padding(12)
                    }
                    .onAppear {
                        scrollDrawerToCurrent(proxy: proxy, line: line)
                    }
                    .onChange(of: showEpisodes) { open in
                        guard open else { return }
                        scrollDrawerToCurrent(proxy: proxy, line: line)
                    }
                    .onChange(of: drawerLineIndex) { _ in
                        scrollDrawerToCurrent(proxy: proxy, line: line)
                    }
                }
            } else {
                Spacer()
            }
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .mmPlayerGlass(radius: 22)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        // 手势隔离：面板内点按/滑动不穿透到下层控制层手势
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onTapGesture {}
        .simultaneousGesture(drawerDragGesture)
    }

    private func scrollDrawerToCurrent(proxy: ScrollViewProxy, line: PlayLine) {
        guard drawerLineIndex == currentLineIndex,
              let current = line.episodes.first(where: { $0.title == currentEpisodeTitle })
        else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            proxy.scrollTo(current.id, anchor: .center)
        }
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
                        .font(.system(.caption2, weight: .bold))
                }
                Text(episode.title)
                    .font(.system(.caption, weight: isPlayingEpisode ? .semibold : .medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .foregroundColor(isPlayingEpisode ? .black : .white)
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 48)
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
        .accessibilityLabel(isPlayingEpisode
                            ? "\(episode.title)，正在播放"
                            : (isResolving
                               ? "\(episode.title)，正在解析"
                               : (isSameEpisodeOtherLine
                                  ? "\(episode.title)，同集其他线路"
                                  : episode.title)))
        .accessibilityHint(isPlayingEpisode ? "关闭选集抽屉" : "播放这一集")
        .accessibilityAddTraits(isPlayingEpisode ? [.isButton, .isSelected] : [.isButton])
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
            queuedImportKind = .danmaku
            showDanmakuSearch = false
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
            queuedImportKind = .subtitle
            showSubtitleSearch = false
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
                    .accessibilityLabel(caster.scanning ? "正在扫描投屏设备" : "扫描投屏设备")
                    .accessibilityHint("查找同一 Wi-Fi 下的电视或盒子")
                    if !caster.statusText.isEmpty {
                        MMFormDivider()
                        Text(caster.statusText)
                            .font(.system(.footnote))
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
                                    let ok = await caster.cast(to: renderer, url: result.url,
                                                               title: title, startAt: currentTime)
                                    if ok {
                                        pauseCurrent()
                                    }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "tv")
                                        .font(.system(.headline))
                                        .frame(width: 28)
                                    Text(renderer.name)
                                    Spacer()
                                    if caster.activeRenderer?.id == renderer.id {
                                        Image(systemName: "checkmark")
                                            .font(.system(.subheadline, weight: .semibold))
                                    }
                                }
                                .mmFormRow()
                            }
                            .buttonStyle(MMPressStyle(scale: 0.99))
                            .accessibilityLabel("投屏设备 \(renderer.name)")
                            .accessibilityHint(caster.activeRenderer?.id == renderer.id
                                               ? "当前投屏设备" : "投屏到这台设备")
                            .accessibilityAddTraits(caster.activeRenderer?.id == renderer.id
                                                    ? [.isButton, .isSelected] : [.isButton])
                        }
                    }
                }
                if caster.activeRenderer != nil {
                    MMFormSection(title: "投屏控制") {
                        HStack {
                            Button {
                                Task { await caster.togglePlay() }
                            } label: {
                                Text(caster.isPlaying ? "暂停" : "播放")
                                    .frame(minWidth: 64, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(caster.isPlaying ? "暂停投屏" : "继续投屏播放")
                            Spacer()
                            Text("\(Self.formatTime(caster.position)) / \(Self.formatTime(caster.duration))")
                                .monospacedDigit()
                                .foregroundColor(MMDesign.textSecondary)
                                .accessibilityLabel("投屏进度 \(Self.formatTime(caster.position))，共 \(Self.formatTime(caster.duration))")
                        }
                        .mmFormRow()
                        MMFormDivider()
                        HStack {
                            Button { Task { try? await caster.seek(to: max(caster.position - 30, 0)) } } label: {
                                Text("-30s").frame(minWidth: 64, minHeight: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("投屏后退 30 秒")
                            Spacer()
                            Button { Task { try? await caster.seek(to: caster.position + 30) } } label: {
                                Text("+30s").frame(minWidth: 64, minHeight: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("投屏快进 30 秒")
                            Spacer()
                            Button(role: .destructive) {
                                Task { await caster.stop() }
                            } label: {
                                Text("停止投屏").frame(minWidth: 76, minHeight: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("停止投屏")
                            .accessibilityHint("结束当前投屏")
                        }
                        .mmFormRow()
                    }
                }
            }
            .navigationTitle("DLNA 投屏")
            .mmNavigationBar()
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .presentationDetents([.medium, .large])
        .onAppear { if caster.renderers.isEmpty { caster.scan() } }
    }

    private static func rateLabel(_ rate: Float) -> String {
        rate == 1.0 ? "1.0x" : String(format: "%gx", rate)
    }
}

/// 原生 `AVPlayerLayer` 容器视图：直接绑定真实 `AVPlayerLayer` 供
/// `AVPictureInPictureController` 使用（此前用 `AVPlayerViewController`
/// 查表层 `sublayers` 恒为 nil 导致画中画按钮彻底失灵）。
private struct AVPlayerSurfaceRepresentable: UIViewRepresentable {
    let player: AVPlayer
    var aspect: PlayerAspectMode = .fit
    var onPiPController: ((AVPictureInPictureController?) -> Void)? = nil
    var onPictureInPictureChange: (Bool) -> Void

    final class SurfaceView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPictureInPictureChange: onPictureInPictureChange)
    }

    func makeUIView(context: Context) -> SurfaceView {
        let view = SurfaceView()
        view.backgroundColor = .black
        view.playerLayer.player = player
        applyAspect(view.playerLayer)
        if AVPictureInPictureController.isPictureInPictureSupported(),
           let pip = AVPictureInPictureController(playerLayer: view.playerLayer) {
            pip.delegate = context.coordinator
            pip.canStartPictureInPictureAutomaticallyFromInline = true
            context.coordinator.pipController = pip
            DispatchQueue.main.async {
                onPiPController?(pip)
            }
        } else {
            DispatchQueue.main.async {
                onPiPController?(nil)
            }
        }
        return view
    }

    func updateUIView(_ view: SurfaceView, context: Context) {
        context.coordinator.onPictureInPictureChange = onPictureInPictureChange
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
        applyAspect(view.playerLayer)
    }

    static func dismantleUIView(_ uiView: SurfaceView, coordinator: Coordinator) {
        if coordinator.pipController?.isPictureInPictureActive != true {
            coordinator.pipController?.delegate = nil
            coordinator.pipController = nil
        }
    }

    private func applyAspect(_ layer: AVPlayerLayer) {
        switch aspect {
        case .fit, .ratio16x9, .ratio4x3:
            layer.videoGravity = .resizeAspect
        case .fill:
            layer.videoGravity = .resizeAspectFill
        case .stretch:
            layer.videoGravity = .resize
        }
    }

    final class Coordinator: NSObject, AVPictureInPictureControllerDelegate {
        var onPictureInPictureChange: (Bool) -> Void
        var pipController: AVPictureInPictureController?

        init(onPictureInPictureChange: @escaping (Bool) -> Void) {
            self.onPictureInPictureChange = onPictureInPictureChange
        }

        func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
            onPictureInPictureChange(true)
        }

        func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
            onPictureInPictureChange(false)
        }

        func pictureInPictureController(_ controller: AVPictureInPictureController,
                                        failedToStartPictureInPictureWithError error: Error) {
            onPictureInPictureChange(false)
            AppLogger.shared.log("PLAYER", "画中画启动失败: \(error.localizedDescription)")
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

/// 待切换 AV 表面：只挂 AVPlayerLayer 在旧表面之下等首帧，
/// 不用 AVPlayerViewController（免 PiP 自动启动/控件副作用）。
private struct PendingAVSurface: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PendingAVSurfaceView {
        let view = PendingAVSurfaceView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        view.backgroundColor = .black
        return view
    }
    func updateUIView(_ view: PendingAVSurfaceView, context: Context) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
    }
    final class PendingAVSurfaceView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
