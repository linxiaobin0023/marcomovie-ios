import AVKit
import MediaPlayer
import SwiftUI
import UIKit

/// 自定义播放器控制层（还原安卓版 MobilePlayerOverlay / PlayerChrome /
/// PlayerGestureStateMachine 的交互），AVPlayer 与 mpv 共用同一层，
/// 不再露出 iOS 系统播放控件。
///
/// 手势：
/// - 单击：显示/隐藏控制层
/// - 双击左/右：快退/快进 10 秒；双击中间：暂停/播放
/// - 横滑：拖动进度（HUD 显示目标时间）
/// - 左半屏竖滑：亮度；右半屏竖滑：音量
/// - 长按：2 倍速（松开恢复）
/// 控制层：顶栏（返回/标题/引擎/倍速）、底栏（播放/进度/时间/全屏），
/// 3 秒无操作自动隐藏；横屏锁定钮在左侧边中部（参考安卓，
/// 内缩避开系统边缘手势区），锁定后只留侧边解锁按钮。
struct PlayerControlsOverlay: View {
    let title: String
    let isPlaying: Bool
    /// 播放意图：缓冲中 isPlaying=false 但 wantsToPlay=true，
    /// 播放/暂停图标与点按语义按意图（缓冲时点按=暂停）。
    var wantsToPlay: Bool = false
    /// 高频时间轴独立对象（由叶节点进度行订阅，控制层隐藏时整棵控制层 0Hz 重绘）。
    let timeline: PlaybackTimeline
    let rate: Float
    let engineName: String
    var availableEngines: [PlayerEngineKind] = PlayerEngineSelection.availableKinds
    var currentEngine: PlayerEngineKind = .avPlayer
    var pendingEngine: PlayerEngineKind? = nil
    let onTogglePlay: () -> Void
    let onSeek: (Double) -> Void
    let onSetRate: (Float) -> Void
    let onSwitchEngine: () -> Void
    var onSelectEngine: ((PlayerEngineKind) -> Void)? = nil
    let onClose: () -> Void
    // 安卓还原扩展（默认空，旧调用点兼容）
    var hasNext: Bool = false
    var onNext: (() -> Void)? = nil
    var aspectLabel: String = "原始比例"
    var onCycleAspect: (() -> Void)? = nil
    var onScreenshot: (() -> Void)? = nil
    var onToggleDanmaku: (() -> Void)? = nil
    var danmakuOn: Bool = false
    var onOpenSubtitle: (() -> Void)? = nil
    var onOpenTracks: (() -> Void)? = nil
    var onSleepTimer: ((Int) -> Void)? = nil   // 分钟，0=关闭
    var sleepTimerMinutes: Int = 0
    var onMarkIntro: (() -> Void)? = nil
    var onMarkOutro: (() -> Void)? = nil
    var onPictureInPicture: (() -> Void)? = nil
    var onOpenEpisodes: (() -> Void)? = nil   // 选集/线路抽屉
    var onCast: (() -> Void)? = nil           // DLNA 投屏
    var onSearchDanmaku: (() -> Void)? = nil  // 在线弹幕搜索
    var onSearchSubtitle: (() -> Void)? = nil // 在线字幕搜索
    /// 静音（会话级状态，小窗/竖屏/横屏同步；图标口径与短剧一致）。
    var isMuted: Bool = false
    var onToggleMute: (() -> Void)? = nil
    var onSetMuted: ((Bool) -> Void)? = nil
    var hasError: Bool = false
    /// 外部选集抽屉打开时临时隐藏主控制层，避免顶/底栏露出在抽屉背后打架。
    var suppressChrome: Bool = false
    /// 当前解码状态文案（AVPlayer 无实测信号显示系统解码；
    /// mpv 以引擎真实回报为准，未回报显示检测中）。
    var decodeModeLabel: String = ""
    /// 真实解码流规格（分辨率/HDR/杜比视界/帧率/编码），全屏顶栏与更多面板共用。
    var streamInfo: VideoStreamInfo = VideoStreamInfo()
    /// 当前线路名（仅用于已实测为 HDR/10bit 时识别「臻彩」细分标识）。
    var lineName: String = ""
    var onToggleMPVHardwareDecode: (() -> Void)? = nil
    /// 更多面板开关同步给外层，避免错误卡/toast 盖住面板选项。
    var onMorePanelChange: ((Bool) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var controlsVisible = true
    @State private var locked = false
    @State private var hudText: String?
    @State private var hudIcon: String?
    /// 拖动中的预览目标（进度条拖动 / 横滑共用，nil = 未拖动）。
    @State private var scrubTarget: Double?
    /// 松手后待引擎落点确认的目标：currentTime 接近目标前保持显示，
    /// 防 seek 落点前旧时间报回导致进度条/时间回退闪烁。
    @State private var pendingSeekTarget: Double?
    /// 本次 seek 的出发位置（判断落点方向用，commit 时在 onSeek 前捕获，
    /// 因 mpv 会乐观地先把 currentTime 置为目标）。
    @State private var pendingSeekFrom: Double = 0
    @State private var pendingSeekReleaseTask: DispatchWorkItem?

    /// 进度条与时间标签统一显示值：拖动预览 > 待落点目标 > 引擎时间。
    private var displayTime: Double { scrubTarget ?? pendingSeekTarget ?? timeline.currentTime }
    private var duration: Double { timeline.duration }
    @State private var hideTask: DispatchWorkItem?
    /// 最新在播状态镜像：scheduleHide 的 DispatchWorkItem 闭包
    /// 捕获的是调度时刻的 struct 快照，let isPlaying 不会更新；
    /// @State 存储是引用语义，闭包读它拿到的是最新值。
    @State private var latestIsPlaying = false
    @State private var longPressBoosting = false
    @GestureState private var isLongPressHolding = false
    @State private var rateBeforeBoost: Float = 1.0
    @State private var showMorePanel = false
    @State private var dragStart: (location: CGPoint, time: Double, brightness: CGFloat, volume: Float)?

    private static let rateOptions: [Float] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0]

    /// AirPlay 与画中画仅系统 AVPlayer 支持（mpv 暂不支持）。
    private var supportsAirPlay: Bool {
        engineName.lowercased() == "avplayer"
    }
    private var supportsPiP: Bool {
        engineName.lowercased() != "mpv"
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // 手势层
                Color.clear
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .gesture(tapGestures(size: geo.size))
                    .gesture(dragGesture(size: geo.size))
                    .gesture(longPressGesture)

                if let hudText {
                    VStack(spacing: 8) {
                        if let hudIcon {
                            Image(systemName: hudIcon)
                                .font(.system(.title, weight: .light))
                        }
                        Text(hudText)
                            .font(.system(.subheadline, weight: .semibold).monospacedDigit())
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                    .mmPlayerGlass(radius: 20)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(hudText)
                }

                if suppressChrome {
                    EmptyView()
                } else if locked {
                    // 锁定后只留左侧边中部解锁钮（与锁定前同位，
                    // 不跳位）；其余控制/手势全关。
                    sideLockButton(isLandscape: geo.size.width > geo.size.height)
                        .transition(.opacity)
                } else if controlsVisible {
                    controls(isLandscape: geo.size.width > geo.size.height)
                        .transition(.opacity)
                    // 横屏锁定钮：左侧边中部，不占底栏。
                    if geo.size.width > geo.size.height {
                        sideLockButton(isLandscape: true)
                            .transition(.opacity)
                    }
                    // 仅打开时挂载播放设置面板，避免关闭态常驻屏外参与每次 diff 与玻璃渲染。
                    if showMorePanel {
                        morePanel(isLandscape: geo.size.width > geo.size.height,
                                  availableWidth: geo.size.width)
                            .transition(reduceMotion ? .opacity : .mmDrawer)
                    }
                }
            }
        }
        // 控制层字号上限 AX1，避免遮挡画面；44pt 热区与 VoiceOver
        // 标签/提示完整保留，抽屉与设置 sheet 可使用更大字号。
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .mmAnimation(MMDesign.Motion.drawer, value: showMorePanel)
        .mmAnimation(MMDesign.Motion.spring, value: controlsVisible)
        .mmAnimation(MMDesign.Motion.spring, value: locked)
        .onAppear {
            latestIsPlaying = isPlaying; scheduleHide()
            // 截图验证钩子：直达打开播放设置面板（无参数时不动作）。
            if ProcessInfo.processInfo.arguments.contains("-MMOpenMorePanel") {
                showMorePanel = true
                hideTask?.cancel()
            }
        }
        // 切集/出错时旧目标作废，避免新集进度被钉在旧目标上
        .onChange(of: showMorePanel) { onMorePanelChange?($0) }
        .onChange(of: title) { _ in clearPendingSeek() }
        .onChange(of: hasError) { _ in clearPendingSeek() }
        .onChange(of: isLongPressHolding) { holding in
            if holding {
                beginLongPressBoost()
            } else {
                endLongPressBoost()
            }
        }
        .onDisappear {
            endLongPressBoost()
        }
        // scheduleHide 闭包捕获调度时刻的 isPlaying：起播后须重新调度，
        // 否则直达全屏控制层永不自动隐藏。
        .onChange(of: isPlaying) { playing in
            latestIsPlaying = playing
            if playing && controlsVisible { scheduleHide() }
            // 暂停后取消待隐藏：控制层在暂停态常显。
            if !playing { hideTask?.cancel(); hideTask = nil }
        }
    }

    // MARK: - 控制层

    private func controls(isLandscape: Bool) -> some View {
        VStack(spacing: 0) {
            // 顶栏
            HStack(spacing: 12) {
                Button(action: onClose) {
                    Image(systemName: "chevron.left")
                        .font(.system(.headline, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 44)
                        .mmPlayerGlass(radius: 22)
                        .contentShape(Circle())
                }
                .accessibilityLabel("返回")
                .accessibilityHint("退出全屏播放")

                Text(title)
                    .font(.system(.callout, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                    .shadow(color: .black.opacity(0.6), radius: 4, y: 1)

                Spacer()

                if let resLabel = streamInfo.resolutionLabel {
                    HStack(spacing: 5) {
                        Text(resLabel)
                            .font(.system(.caption2, weight: .heavy))
                            .foregroundColor(.black)
                            .padding(.horizontal, 7).frame(minHeight: 24)
                            .background(streamInfo.resolutionTier >= 2
                                        ? Color.white : Color.white.opacity(0.82),
                                        in: Capsule())
                        if let drBadge = streamInfo.dynamicRangeBadge(lineHint: lineName) {
                            Text(drBadge)
                                .font(.system(.caption2, weight: .heavy))
                                .foregroundColor(.white)
                                .padding(.horizontal, 7).frame(minHeight: 24)
                                .background(Color.white.opacity(0.22), in: Capsule())
                        }
                        if isLandscape, streamInfo.isHighFrameRate, let fpsLabel = streamInfo.fpsLabel {
                            Text(fpsLabel)
                                .font(.system(.caption2, weight: .bold))
                                .foregroundColor(.white.opacity(0.92))
                                .padding(.horizontal, 7).frame(minHeight: 24)
                                .mmPlayerGlass(radius: 12)
                        }
                    }
                }
                if isLandscape {
                    Text(decodeModeLabel.isEmpty ? engineName : "\(engineName) · \(decodeModeLabel)")
                        .font(.system(.caption2, weight: .bold)).foregroundColor(.white.opacity(0.9))
                        .padding(.horizontal, 8).frame(minHeight: 26)
                        .mmPlayerGlass(radius: 13)
                }
                if supportsAirPlay {
                    PlayerAirPlayPicker()
                        .frame(width: 44, height: 44)
                        .mmPlayerGlass(radius: 22)
                        .accessibilityLabel("AirPlay")
                        .accessibilityHint("选择投放设备")
                } else {
                    Image(systemName: "airplayvideo")
                        .font(.system(.callout, weight: .semibold))
                        .foregroundColor(.white.opacity(0.52))
                        .frame(width: 44, height: 44)
                        .mmPlayerGlass(radius: 22)
                        .allowsHitTesting(false)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("AirPlay 不可用")
                        .accessibilityHint("\(engineName) 不支持，切换 AVPlayer 后可用")
                }

                moreMenu

            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 24)
            .background(
                LinearGradient(colors: [.black.opacity(0.55), .clear],
                               startPoint: .top, endPoint: .bottom)
            )

            Spacer()

            // 中央播放/暂停（暂停时常显）
            if !wantsToPlay && !hasError {
                Button(action: { onTogglePlay(); poke() }) {
                    Image(systemName: "play.fill")
                        .font(.system(.title2))
                        .foregroundColor(.white)
                        .frame(width: 64, height: 64)
                        .mmPlayerGlass(radius: 32)
                }
                .accessibilityLabel("播放")
                Spacer()
            }

            // 底栏：两行面板（进度行 + 控制行），避免单行挤爆/错位
            VStack(spacing: 6) {
                PlayerProgressRow(
                    timeline: timeline,
                    scrubTarget: $scrubTarget,
                    pendingSeekTarget: pendingSeekTarget,
                    onScrubBegin: {
                        clearPendingSeek()
                        cancelHideTimer()
                    },
                    onScrubCommit: { target in
                        commitSeek(to: target)
                    },
                    onScrubEnd: {
                        scheduleHide()
                    },
                    onTimelineTick: {
                        releasePendingSeekIfLanded()
                    }
                )
                HStack(spacing: isLandscape ? 6 : 2) {
                    Button(action: { onTogglePlay(); poke() }) {
                        Image(systemName: wantsToPlay ? "pause.fill" : "play.fill")
                            .font(.system(.headline)).foregroundColor(.black)
                            .frame(width: 44, height: 44)
                            .background(.white).clipShape(Circle())
                    }
                    .accessibilityLabel(wantsToPlay ? "暂停" : "播放")
                    .accessibilityHint(wantsToPlay ? "暂停播放" : "继续播放")
                    if hasNext { panelButton("forward.end.fill", "下一集", hint: "播放下一集") { onNext?(); poke() } }
                    // 静音横竖屏同位常显（此前主播放器无静音钮，
                    // 只有右半屏竖滑调音量，横屏用户找不到）。
                    if onToggleMute != nil {
                        panelButton(isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                    isMuted ? "已静音" : "静音",
                                    dimmed: isMuted,
                                    hint: isMuted ? "恢复声音" : "静音播放",
                                    isSelected: isMuted) {
                            onToggleMute?()
                            showHUD(icon: isMuted ? "speaker.wave.2.fill" : "speaker.slash.fill",
                                    text: isMuted ? "已恢复声音" : "已静音")
                            poke()
                        }
                    }
                    if isLandscape {
                        if onToggleDanmaku != nil {
                            panelButton(danmakuOn ? "text.bubble.fill" : "text.bubble", "弹幕",
                                        dimmed: !danmakuOn,
                                        hint: danmakuOn ? "关闭弹幕" : "开启弹幕",
                                        isSelected: danmakuOn) { onToggleDanmaku?(); poke() }
                        }
                        if onOpenTracks != nil {
                            panelButton("captions.bubble", "字幕", hint: "打开音轨与字幕轨") { onOpenTracks?(); poke() }
                        }
                    }
                    // 锁定钮不在底栏：横屏左侧边中部（sideLockButton）。
                    Spacer(minLength: isLandscape ? 12 : 4)
                    // 右侧极简簇：选集 / 倍速 / 设置（视频同款）
                    if onOpenEpisodes != nil { panelButton("list.bullet", "选集", hint: "打开右侧选集与线路抽屉") { onOpenEpisodes?(); poke() } }
                    Button { cycleRate(); poke() } label: {
                        VStack(spacing: 3) {
                            Text(rateLabel(rate)).font(.system(.subheadline, weight: .bold).monospacedDigit())
                            Text("倍速").font(.system(.caption2, weight: .medium))
                        }
                        .foregroundColor(.white)
                        .frame(minWidth: 47, maxWidth: 56, minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("倍速")
                    .accessibilityValue(rateLabel(rate))
                    .accessibilityHint("点按切换播放倍速")
                    if isLandscape {
                        panelButton("gearshape", "设置", hint: "打开播放设置") {
                            withMMAnimation(MMDesign.Motion.drawer) { showMorePanel = true }
                            hideTask?.cancel()
                        }
                    }
                    panelButton(isLandscape ? "arrow.down.right.and.arrow.up.left"
                                            : "arrow.up.left.and.arrow.down.right",
                                isLandscape ? "竖屏" : "全屏",
                                hint: isLandscape ? "切换为竖屏" : "切换为横屏全屏") { toggleFullscreen() }
                }
                .frame(height: 44)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(maxWidth: isLandscape ? 680 : .infinity)
            .mmPlayerGlass(radius: 28)
            .padding(.horizontal, isLandscape ? 20 : 14).padding(.bottom, 12)
        }
    }

    /// 底栏等高控制钮：图标 + 10.5 标签，44pt 触控区。
    private func panelButton(_ icon: String, _ label: String, dimmed: Bool = false,
                             hint: String? = nil, isSelected: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(.callout, weight: .semibold))
                Text(label).font(.system(.caption2, weight: .medium))
            }
            .foregroundColor(.white.opacity(dimmed ? 0.62 : 1))
            .frame(minWidth: 47, maxWidth: 56, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .accessibilityHint(hint ?? "")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }

    /// 更多按钮：打开自绘玻璃面板（不用系统 Menu——自动隐藏会移除锚点
    /// 导致面板滑动时闪掉；自绘面板打开期间暂停自动隐藏，手势隔离）。
    private var moreMenu: some View {
        Button {
            withMMAnimation(MMDesign.Motion.drawer) { showMorePanel.toggle() }
            if showMorePanel { hideTask?.cancel() } else { scheduleHide() }
        } label: {
            Image(systemName: showMorePanel ? "xmark" : "ellipsis")
                .font(.system(.callout, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 44, height: 44)
                .mmPlayerGlass(radius: 22)
                .contentShape(Circle())
        }
        .accessibilityLabel(showMorePanel ? "关闭播放设置" : "更多播放设置")
        .accessibilityHint(showMorePanel ? "关闭右侧播放设置面板" : "打开倍速、引擎、字幕等设置")
        .accessibilityAddTraits(showMorePanel ? [.isButton, .isSelected] : [.isButton])
    }

    private func morePanel(isLandscape: Bool, availableWidth: CGFloat) -> some View {
        HStack {
            Spacer()
            VStack(spacing: 0) {
                HStack {
                    Text("播放设置").font(.system(.subheadline, weight: .semibold)).foregroundColor(.white)
                    Spacer()
                    // 关闭只保留右上角外层 X（moreMenu），面板内不再
                    // 重复放关闭按钮；点面板外同样关闭。
                }
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        panelSection("倍速") {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(Self.rateOptions, id: \.self) { option in
                                        Button {
                                            onSetRate(option)
                                            UserDefaults.standard.set(option, forKey: "mm.playbackRate")
                                        } label: {
                                            Text(rateLabel(option))
                                                .font(.system(.footnote, weight: .semibold).monospacedDigit())
                                                .foregroundColor(rate == option ? .black : .white)
                                                .padding(.horizontal, 13).frame(minHeight: 44)
                                                .contentShape(Capsule())
                                                .background(rate == option ? Color.white : Color.white.opacity(0.14))
                                                .clipShape(Capsule())
                                        }
                                        .accessibilityLabel("倍速 \(rateLabel(option))")
                                        .accessibilityAddTraits(rate == option
                                                                ? [.isButton, .isSelected] : [.isButton])
                                    }
                                }
                            }
                        }
                        panelSection("播放引擎") {
                            HStack(spacing: 8) {
                                ForEach(availableEngines, id: \.self) { option in
                                    let isSelected = (option == currentEngine)
                                    let isPending = (option == pendingEngine)
                                    Button {
                                        if let onSelectEngine {
                                            onSelectEngine(option)
                                        } else if !isSelected {
                                            onSwitchEngine()
                                        }
                                        if !isSelected {
                                            withMMAnimation(MMDesign.Motion.drawer) { showMorePanel = false }
                                            scheduleHide()
                                        }
                                    } label: {
                                        HStack(spacing: 5) {
                                            if isPending {
                                                ProgressView()
                                                    .tint(.white)
                                                    .scaleEffect(0.65)
                                            }
                                            Text(option.displayName)
                                                .font(.system(.footnote, weight: .semibold))
                                        }
                                        .foregroundColor(isSelected ? .black : .white)
                                        .frame(maxWidth: .infinity)
                                        .frame(minHeight: 44)
                                        .background(
                                            isSelected
                                                ? Color.white
                                                : (isPending ? Color.white.opacity(0.28) : Color.white.opacity(0.14))
                                        )
                                        .clipShape(Capsule())
                                    }
                                    .accessibilityLabel("播放引擎 \(option.displayName)")
                                    .accessibilityValue(isPending ? "正在切换" : (isSelected ? "当前引擎" : "未选中"))
                                    .accessibilityHint(isSelected ? "当前正在使用" : "切换到这个引擎")
                                    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
                                }
                            }
                        }
                        panelSection("画面与播放") {
                            if let summary = streamInfo.detailSummary(lineHint: lineName) {
                                HStack(spacing: 10) {
                                    Image(systemName: "sparkles.tv")
                                        .font(.system(.subheadline, weight: .medium))
                                        .foregroundColor(.white.opacity(0.75))
                                        .frame(width: 24)
                                    Text("视频规格")
                                        .font(.system(.subheadline))
                                        .foregroundColor(.white.opacity(0.82))
                                    Spacer(minLength: 6)
                                    Text(summary)
                                        .font(.system(.caption, weight: .semibold).monospacedDigit())
                                        .foregroundColor(.white.opacity(0.95))
                                        .lineLimit(2)
                                        .multilineTextAlignment(.trailing)
                                        .truncationMode(.tail)
                                }
                                .frame(minHeight: 44)
                            }
                            if engineName.lowercased() == "mpv",
                               let onToggleMPVHardwareDecode {
                                // 空标签=引擎尚未回报真实解码器，
                                // 不按硬解偏好推测显示。
                                let label = decodeModeLabel.isEmpty
                                    ? "解码检测中"
                                    : decodeModeLabel
                                panelRow("cpu", "\(engineName) 解码", value: label) { onToggleMPVHardwareDecode() }
                            } else {
                                panelRow("cpu", "视频解码",
                                         value: decodeModeLabel.isEmpty
                                            ? "系统解码" : decodeModeLabel,
                                         enabled: false) {}
                            }
                            panelRow("aspectratio", "画面比例", value: aspectLabel) { onCycleAspect?() }
                            if supportsPiP {
                                panelRow("pip.enter", "画中画") { onPictureInPicture?() }
                            } else {
                                panelRow("pip.enter", "画中画", value: "mpv 不支持",
                                         enabled: false) {}
                            }
                            panelRow("tv", "DLNA 投屏") { onCast?() }
                            panelRow("camera", "截图") { onScreenshot?() }
                        }
                        panelSection("弹幕与字幕") {
                            panelRow(danmakuOn ? "text.bubble.fill" : "text.bubble",
                                     danmakuOn ? "关闭弹幕" : "开启弹幕") { onToggleDanmaku?() }
                            panelRow("text.bubble", "在线弹幕搜索") { onSearchDanmaku?() }
                            panelRow("captions.bubble", "在线字幕搜索") { onSearchSubtitle?() }
                            panelRow("doc.badge.plus", "导入字幕文件") { onOpenSubtitle?() }
                            panelRow("waveform", "音轨 / 字幕轨") { onOpenTracks?() }
                        }
                        panelSection("定时关闭") {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach([0, 15, 30, 45, 60, 90], id: \.self) { minutes in
                                        let selected = sleepTimerMinutes == minutes
                                        Button(minutes == 0 ? "关" : "\(minutes)分") {
                                            onSleepTimer?(minutes)
                                        }
                                        .font(.system(.footnote, weight: selected ? .semibold : .medium))
                                        .foregroundColor(selected ? .black : .white)
                                        .padding(.horizontal, 12).frame(minHeight: 44)
                                        .contentShape(Capsule())
                                        .background(selected ? Color.white : Color.white.opacity(0.14))
                                        .clipShape(Capsule())
                                        .accessibilityLabel(minutes == 0 ? "关闭定时" : "\(minutes) 分钟后暂停")
                                        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
                                    }
                                }
                            }
                        }
                        panelSection("跳过片头片尾") {
                            panelRow("forward.frame", "设为片头结束") { onMarkIntro?() }
                            panelRow("backward.frame", "设为片尾开始") { onMarkOutro?() }
                        }
                    }
                    .padding(.horizontal, 16).padding(.bottom, 18)
                }
            }
            .frame(width: isLandscape
                   ? min(max(availableWidth * 0.36, 320), 400)
                   : min(340, max(availableWidth - 32, 280)))
            .frame(maxHeight: isLandscape ? .infinity : 520)
            .mmPlayerGlass(radius: 26)
            // 手势隔离：面板内滑动/点按不穿透到下层手势层（防闪退/误触隐藏）。
            // contentShape 必须在 padding 之前：此前在 padding 之后，
            // 顶部 64pt 留白也被算进面板点击区，正好盖住右上角
            // 外层 X，点 X 没反应（用户截图红圈处）。
            .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .onTapGesture {}
            .padding(.trailing, 16)
            .padding(.top, isLandscape ? 64 : 70)
            .padding(.bottom, isLandscape ? 96 : 120)
        }
    }

    private func panelSection<Content: View>(_ title: String,
                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(.caption, weight: .semibold))
                .foregroundColor(.white.opacity(0.72))
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func panelRow(_ icon: String, _ title: String, value: String? = nil,
                          enabled: Bool = true,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(.callout, weight: .medium))
                    .frame(width: 24)
                Text(title)
                    .font(.system(.subheadline))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                if let value {
                    Text(value)
                        .font(.system(.footnote))
                        .foregroundColor(.white.opacity(0.72))
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                }
                Image(systemName: "chevron.right").font(.system(.caption2, weight: .semibold))
                    .foregroundColor(.white.opacity(0.58))
            }
            .foregroundColor(.white.opacity(enabled ? 1 : 0.52))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .accessibilityLabel(value.map { "\(title)，\($0)" } ?? title)
        .accessibilityHint(enabled ? "打开或切换此设置" : "当前不可用")
    }

    private func cycleRate() {
        let common: [Float] = [1.0, 1.25, 1.5, 2.0, 0.5]
        let next = common.firstIndex(of: rate).map { common[($0 + 1) % common.count] } ?? 1.0
        onSetRate(next)
        UserDefaults.standard.set(next, forKey: "mm.playbackRate")
        showHUD(icon: "gauge.with.dots.needle.33percent", text: "\(rateLabel(next)) 倍速")
    }

    private func toggleLock() {
        locked.toggle()
        if !locked { poke() }
        showHUD(icon: locked ? "lock.fill" : "lock.open.fill",
                text: locked ? "已锁定" : "已解锁")
    }

    /// 侧边锁定/解锁钮（参考安卓）：左侧边垂直居中，内缩
    /// 20pt 避开系统边缘返回手势区；锁定前后同位不跳。
    /// 竖屏不挂（小窗/竖屏无锁定入口，与旧口径一致）——
    /// 但已锁定状态下转竖屏仍须留解锁钮，故 locked 时不看方向。
    private func sideLockButton(isLandscape: Bool) -> some View {
        HStack {
            if isLandscape || locked {
                Button(action: toggleLock) {
                    Image(systemName: locked ? "lock.fill" : "lock.open.fill")
                        .font(.system(.subheadline, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 44)
                        .mmPlayerGlass(radius: 22)
                        .contentShape(Circle())
                }
                .accessibilityLabel(locked ? "解锁" : "锁定")
                .accessibilityHint(locked ? "恢复播放器控制"
                                          : "锁定后只保留解锁按钮")
                .accessibilityAddTraits(locked ? [.isButton, .isSelected]
                                               : [.isButton])
                .padding(.leading, 20)
            }
            Spacer()
        }
        .frame(maxHeight: .infinity, alignment: .center)
    }

    private func cancelHideTimer() {
        hideTask?.cancel()
        hideTask = nil
    }

    // MARK: - 手势

    private func tapGestures(size: CGSize) -> some Gesture {
        SpatialTapGesture(count: 2)
            .onEnded { value in
                guard !locked else { return }
                let x = value.location.x
                if x < size.width * 0.35 {
                    seekBy(-10)
                } else if x > size.width * 0.65 {
                    seekBy(10)
                } else {
                    showHUD(icon: wantsToPlay ? "pause.fill" : "play.fill",
                            text: wantsToPlay ? "暂停" : "播放")
                    onTogglePlay()
                }
                poke()
            }
            .exclusively(before:
                SpatialTapGesture(count: 1)
                    .onEnded { _ in
                        guard !locked else { return }
                        if showMorePanel {
                            withMMAnimation(MMDesign.Motion.drawer) { showMorePanel = false }
                            scheduleHide()
                            return
                        }
                        withMMAnimation(MMDesign.Motion.spring) {
                            controlsVisible.toggle()
                        }
                        if controlsVisible { scheduleHide() }
                    }
            )
    }

    private func dragGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 14)
            .onChanged { value in
                guard !locked, !showMorePanel else { return }
                if dragStart == nil {
                    dragStart = (value.startLocation, displayTime,
                                 UIScreen.main.brightness, SystemVolume.value)
                }
                guard let start = dragStart else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                if abs(dx) > abs(dy) {
                    // 横滑进度：全宽 ≈ 120 秒
                    guard duration > 0 else { return }
                    let delta = Double(dx / max(size.width, 1)) * 120
                    let target = min(max(start.time + delta, 0), duration)
                    scrubTarget = target
                    let sign = delta >= 0 ? "+" : "-"
                    showHUD(icon: delta >= 0 ? "forward.fill" : "backward.fill",
                            text: "\(PlayerView.formatTime(target))  (\(sign)\(Int(abs(delta)))s)",
                            sticky: true)
                } else if start.location.x < size.width / 2 {
                    // 左半屏竖滑：亮度
                    let newValue = min(max(start.brightness - dy / max(size.height, 1), 0), 1)
                    UIScreen.main.brightness = newValue
                    showHUD(icon: "sun.max.fill",
                            text: "亮度 \(Int(newValue * 100))%", sticky: true)
                } else {
                    // 右半屏竖滑：音量
                    let newValue = min(max(start.volume - Float(dy / max(size.height, 1)), 0), 1)
                    SystemVolume.set(newValue)
                    // 静音中手动调出音量 = 幂等解除静音（避免 onChanged 高频帧把 toggle 翻回静音）。
                    if isMuted, newValue > 0 {
                        if let onSetMuted {
                            onSetMuted(false)
                        } else {
                            onToggleMute?()
                        }
                    }
                    showHUD(icon: newValue == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                            text: "音量 \(Int(newValue * 100))%", sticky: true)
                }
            }
            .onEnded { _ in
                if let target = scrubTarget {
                    commitSeek(to: target)
                    scrubTarget = nil
                }
                dragStart = nil
                hideHUD()
                poke()
            }
    }

    private var longPressGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.45)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($isLongPressHolding) { value, state, _ in
                if case .second(true, _) = value {
                    state = true
                }
            }
            .onEnded { _ in
                endLongPressBoost()
            }
    }

    private func beginLongPressBoost() {
        guard !locked, !showMorePanel, !suppressChrome, !longPressBoosting else { return }
        longPressBoosting = true
        rateBeforeBoost = rate
        onSetRate(2.0)
        showHUD(icon: "forward.fill", text: "2.0x 倍速中", sticky: true)
    }

    private func endLongPressBoost() {
        guard longPressBoosting else { return }
        longPressBoosting = false
        onSetRate(rateBeforeBoost)
        hideHUD()
    }

    // MARK: - 辅助

    private func seekBy(_ delta: Double) {
        let target = min(max(displayTime + delta, 0), max(duration, 0))
        commitSeek(to: target)
        showHUD(icon: delta > 0 ? "goforward.10" : "gobackward.10",
                text: delta > 0 ? "快进 10 秒" : "快退 10 秒")
    }

    // MARK: - Seek 落点确认（防回退）

    /// 发起 seek 并钉住显示目标，直到引擎 currentTime 接近目标才释放。
    /// AV 精确 seek 回调前 currentTime 仍是旧值、mpv 乐观置位后
    /// time-pos 可能短暂报旧值，两者都会让进度条回退闪烁，此处统一遮蔽。
    private func commitSeek(to target: Double) {
        pendingSeekFrom = timeline.currentTime
        onSeek(target)
        pendingSeekTarget = target
        pendingSeekReleaseTask?.cancel()
        let task = DispatchWorkItem { clearPendingSeek() }
        pendingSeekReleaseTask = task
        // 兜底释放：引擎迟迟未落点（长缓冲/seek 失败/暂停时无时间更新）
        // 不让显示永久卡在目标上。
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: task)
    }

    /// currentTime 已越过/到达目标容差带内视为落点，释放显示。
    /// 按 seek 方向判断：旧值在出发侧不会误触发释放。
    private func releasePendingSeekIfLanded() {
        guard let target = pendingSeekTarget, scrubTarget == nil else { return }
        let now = timeline.currentTime
        let tolerance = max(1.5, timeline.duration * 0.002)
        let landed = pendingSeekFrom <= target
            ? now >= target - tolerance
            : now <= target + tolerance
        if landed { clearPendingSeek() }
    }

    private func clearPendingSeek() {
        pendingSeekReleaseTask?.cancel()
        pendingSeekReleaseTask = nil
        guard pendingSeekTarget != nil else { return }
        pendingSeekTarget = nil
        // 待落点期间自动隐藏被推迟，释放后重新计时
        if controlsVisible && !locked && scrubTarget == nil { scheduleHide() }
    }

    private func toggleFullscreen() {
        poke()
        OrientationManager.toggleFullscreen()
    }

    private func poke() {
        withMMAnimation(MMDesign.Motion.spring) { controlsVisible = true }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        let task = DispatchWorkItem {
            if latestIsPlaying && !locked && !showMorePanel && scrubTarget == nil && pendingSeekTarget == nil {
                withMMAnimation(MMDesign.Motion.fade) { controlsVisible = false }
            }
        }
        hideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: task)
    }

    private func showHUD(icon: String, text: String, sticky: Bool = false) {
        hudIcon = icon
        hudText = text
        if !sticky {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                if hudText == text { hideHUD() }
            }
        }
    }

    private func hideHUD() {
        withMMAnimation(MMDesign.Motion.snappy) {
            hudText = nil
            hudIcon = nil
        }
    }

    private func rateLabel(_ rate: Float) -> String {
        rate == 1.0 ? "1.0x" : String(format: "%gx", rate)
    }
}

/// 独立进度条叶节点：唯一订阅 PlaybackTimeline 的控制层子视图。
/// 控制层隐藏时不挂载；显示与拖动时仅刷新这 44pt 区域，且拖动中绝不每帧调用 poke() 动画风暴。
private struct PlayerProgressRow: View {
    @ObservedObject var timeline: PlaybackTimeline
    @Binding var scrubTarget: Double?
    let pendingSeekTarget: Double?
    let onScrubBegin: () -> Void
    let onScrubCommit: (Double) -> Void
    let onScrubEnd: () -> Void
    let onTimelineTick: () -> Void

    private var displayTime: Double {
        scrubTarget ?? pendingSeekTarget ?? timeline.currentTime
    }

    var body: some View {
        let duration = timeline.duration
        let buffered = timeline.bufferedTime
        let shown = displayTime
        HStack(spacing: 12) {
            Text(PlayerView.formatTime(shown))
                .font(.system(.caption).monospacedDigit())
                .foregroundColor(.white).lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            GeometryReader { geo in
                let fraction = duration > 0 ? min(max(shown / duration, 0), 1) : 0
                let bufferFraction = duration > 0 ? min(max(buffered / duration, 0), 1) : 0
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.30))
                        .frame(height: 4)
                    Capsule()
                        .fill(.white.opacity(0.55))
                        .frame(width: geo.size.width * bufferFraction, height: 4)
                    Capsule()
                        .fill(.white)
                        .frame(width: geo.size.width * fraction, height: 4)
                    Circle()
                        .fill(.white)
                        .frame(width: scrubTarget == nil ? 17 : 20,
                               height: scrubTarget == nil ? 17 : 20)
                        .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
                        .offset(x: min(max(geo.size.width * fraction
                                           - (scrubTarget == nil ? 8.5 : 10), 0),
                                       max(geo.size.width
                                           - (scrubTarget == nil ? 17 : 20), 0)))
                    if let target = scrubTarget {
                        VStack(spacing: 1) {
                            Text(PlayerView.formatTime(target))
                                .font(.system(.subheadline, weight: .semibold).monospacedDigit())
                            Text(scrubDeltaText(target: target, current: timeline.currentTime))
                                .font(.system(.caption2, weight: .medium).monospacedDigit())
                                .foregroundColor(.white.opacity(0.7))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .frame(minWidth: 96)
                        .mmPlayerGlass(radius: 12)
                        .fixedSize()
                        .offset(x: min(max(geo.size.width * fraction - 48, 0),
                                       max(geo.size.width - 96, 0)), y: -52)
                        .allowsHitTesting(false)
                    }
                }
                .frame(height: 44)
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("播放进度")
                .accessibilityValue("\(PlayerView.formatTime(shown))，共 \(PlayerView.formatTime(duration))")
                .accessibilityHint("上下滑动每次前进或后退 10 秒")
                .accessibilityAdjustableAction { direction in
                    guard duration > 0 else { return }
                    let delta: Double
                    switch direction {
                    case .increment: delta = 10
                    case .decrement: delta = -10
                    @unknown default: return
                    }
                    onScrubBegin()
                    onScrubCommit(min(max(shown + delta, 0), duration))
                    onScrubEnd()
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard duration > 0 else { return }
                            if scrubTarget == nil { onScrubBegin() }
                            let f = min(max(value.location.x / max(geo.size.width, 1), 0), 1)
                            scrubTarget = f * duration
                        }
                        .onEnded { _ in
                            if let target = scrubTarget { onScrubCommit(target) }
                            scrubTarget = nil
                            onScrubEnd()
                        }
                )
            }
            .frame(height: 44)
            Text("-" + PlayerView.formatTime(max(duration - shown, 0)))
                .font(.system(.caption).monospacedDigit())
                .foregroundColor(.white.opacity(0.75)).lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .frame(minHeight: 44)
        .onChange(of: timeline.currentTime) { _ in
            if pendingSeekTarget != nil {
                onTimelineTick()
            }
        }
    }

    private func scrubDeltaText(target: Double, current: Double) -> String {
        let delta = Int((target - current).rounded())
        guard delta != 0 else { return "当前" }
        let sign = delta > 0 ? "+" : "-"
        return "\(sign)\(PlayerView.formatTime(Double(abs(delta))))"
    }
}

/// 实时缓冲速度/前向缓冲包装层：仅在缓冲/加载遮罩可见时订阅 PlaybackTimeline。
struct LivePlayerLoadingOverlay: View {
    let title: String
    @ObservedObject var timeline: PlaybackTimeline
    var showSpeed: Bool = true

    var body: some View {
        PlayerLoadingOverlay(
            title: title,
            speedBytesPerSec: showSpeed ? timeline.downloadSpeed : 0,
            speedLabel: showSpeed ? timeline.downloadSpeedLabel : "",
            bufferedAhead: max(timeline.bufferedTime - timeline.currentTime, 0)
        )
    }
}

/// 系统音量读写（MPVolumeView 滑杆，缓存 UISlider 引用避免
/// 120Hz 滑动反复遍历 subviews）。
/// 根因（2026-12-23 真机静音失效）：MPVolumeView 不在 window
/// 层级时改滑杆 value 不作用于系统音量——图标变了声音还在。
/// 读写前确保挂到 key window（离屏、不可见、不拦截触摸）。
enum SystemVolume {
    private static let volumeView = MPVolumeView(
        frame: CGRect(x: -100, y: -100, width: 1, height: 1))
    private static weak var cachedSlider: UISlider?

    private static func ensureAttached() {
        guard volumeView.window == nil else { return }
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        guard let window else { return }
        volumeView.alpha = 0.01
        volumeView.isUserInteractionEnabled = false
        window.addSubview(volumeView)
    }

    private static var slider: UISlider? {
        ensureAttached()
        if let cachedSlider { return cachedSlider }
        let found = volumeView.subviews.compactMap { $0 as? UISlider }.first
        cachedSlider = found
        return found
    }

    static var value: Float { slider?.value ?? 0.5 }

    static func set(_ value: Float) {
        guard let slider else { return }
        slider.value = value
        slider.sendActions(for: .valueChanged)
    }
}

/// AirPlay 入口（顶栏等高玻璃圆钮内嵌，与其他控件同一基线）。
struct PlayerAirPlayPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = .white
        view.backgroundColor = .clear
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - 播放器深色 Liquid Glass（压视频专用，非泛白）

/// iOS 26+ 系统 glassEffect 深色染色透镜玻璃；旧系统深色 material 回退。
/// 强制深色外观，避免浅色模式下 .regular 玻璃泛白。
struct MMPlayerGlassModifier: ViewModifier {
    var radius: CGFloat
    func body(content: Content) -> some View {
        Group {
            if #available(iOS 26.0, *) {
                content.glassEffect(
                    .regular.tint(.black.opacity(0.42)).interactive(),
                    in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            } else {
                content
                    .background(.ultraThinMaterial)
                    .background(LinearGradient(
                        colors: [.black.opacity(0.42), .black.opacity(0.30)],
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .stroke(Color.white.opacity(0.20), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.40), radius: 18, y: 8)
            }
        }
        .environment(\.colorScheme, .dark)
    }
}

extension View {
    func mmPlayerGlass(radius: CGFloat) -> some View {
        modifier(MMPlayerGlassModifier(radius: radius))
    }
}
