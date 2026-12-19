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
/// 控制层：顶栏（返回/标题/引擎/倍速）、底栏（播放/进度/时间/锁屏/全屏），
/// 3 秒无操作自动隐藏；锁定后只留解锁按钮。
struct PlayerControlsOverlay: View {
    let title: String
    let isPlaying: Bool
    let currentTime: Double
    let duration: Double
    let rate: Float
    let engineName: String
    let onTogglePlay: () -> Void
    let onSeek: (Double) -> Void
    let onSetRate: (Float) -> Void
    let onSwitchEngine: () -> Void
    let onClose: () -> Void
    // 安卓还原扩展（默认空，旧调用点兼容）
    var bufferedTime: Double = 0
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
    var onMarkIntro: (() -> Void)? = nil
    var onMarkOutro: (() -> Void)? = nil
    var onPictureInPicture: (() -> Void)? = nil
    var onOpenEpisodes: (() -> Void)? = nil   // 选集/线路抽屉
    var onCast: (() -> Void)? = nil           // DLNA 投屏
    var onSearchDanmaku: (() -> Void)? = nil  // 在线弹幕搜索
    var onSearchSubtitle: (() -> Void)? = nil // 在线字幕搜索

    @State private var controlsVisible = true
    @State private var locked = false
    @State private var hudText: String?
    @State private var hudIcon: String?
    @State private var scrubTarget: Double?
    @State private var hideTask: DispatchWorkItem?
    @State private var longPressBoosting = false
    @State private var rateBeforeBoost: Float = 1.0
    @State private var dragStart: (location: CGPoint, time: Double, brightness: CGFloat, volume: Float)?

    private static let rateOptions: [Float] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0]

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // 手势层
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(tapGestures(size: geo.size))
                    .gesture(dragGesture(size: geo.size))
                    .gesture(longPressGesture)

                if let hudText {
                    VStack(spacing: 8) {
                        if let hudIcon {
                            Image(systemName: hudIcon)
                                .font(.system(size: 30, weight: .light))
                        }
                        Text(hudText)
                            .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                    .mmGlass(radius: 20, dark: true)
                    .allowsHitTesting(false)
                }

                if locked {
                    VStack {
                        Spacer()
                        HStack {
                            lockButton
                            Spacer()
                        }
                        .padding(.leading, 16)
                        .padding(.bottom, 28)
                    }
                } else if controlsVisible {
                    controls
                        .transition(.opacity)
                }
            }
        }
        .onAppear { scheduleHide() }
    }

    // MARK: - 控制层

    private var controls: some View {
        VStack(spacing: 0) {
            // 顶栏
            HStack(spacing: 12) {
                Button(action: onClose) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 42, height: 42)
                        .mmGlass(radius: 21, dark: true)
                }
                .accessibilityLabel("返回")

                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                    .shadow(color: .black.opacity(0.6), radius: 4, y: 1)

                Spacer()

                Button(action: onSwitchEngine) {
                    Text(engineName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(height: 34)
                        .padding(.horizontal, 14)
                        .mmGlass(radius: 17, dark: true)
                }
                .accessibilityLabel("切换播放器引擎")

                moreMenu

                Menu {
                    ForEach(Self.rateOptions, id: \.self) { option in
                        Button {
                            onSetRate(option)
                            UserDefaults.standard.set(option, forKey: "mm.playbackRate")
                            poke()
                        } label: {
                            if rate == option {
                                Label(rateLabel(option), systemImage: "checkmark")
                            } else {
                                Text(rateLabel(option))
                            }
                        }
                    }
                } label: {
                    Text(rateLabel(rate))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(height: 34)
                        .padding(.horizontal, 14)
                        .mmGlass(radius: 17, dark: true)
                }
                .accessibilityLabel("倍速")
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 18)
            .background(
                LinearGradient(colors: [.black.opacity(0.55), .clear],
                               startPoint: .top, endPoint: .bottom)
            )

            Spacer()

            // 中央播放/暂停（暂停时常显）
            if !isPlaying {
                Button(action: { onTogglePlay(); poke() }) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 26))
                        .foregroundColor(.black)
                        .frame(width: 62, height: 62)
                        .background(.white)
                        .clipShape(Circle())
                        .shadow(color: .black.opacity(0.45), radius: 15, y: 7)
                }
                .accessibilityLabel("播放")
                Spacer()
            }

            // 底栏
            VStack(spacing: 4) {
                HStack(spacing: 12) {
                    Button(action: { onTogglePlay(); poke() }) {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 19))
                            .foregroundColor(.white)
                            .frame(width: 34, height: 34)
                    }
                    .accessibilityLabel(isPlaying ? "暂停" : "播放")

                    Text(PlayerView.formatTime(scrubTarget ?? currentTime))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    progressBar
                        .layoutPriority(-1)

                    Text("-" + PlayerView.formatTime(max(duration - (scrubTarget ?? currentTime), 0)))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundColor(.white.opacity(0.75))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    if onOpenEpisodes != nil {
                        Button { onOpenEpisodes?(); poke() } label: {
                            Image(systemName: "list.bullet")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                        }
                        .accessibilityLabel("选集")
                    }

                    if hasNext {
                        Button { onNext?(); poke() } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 16))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                        }
                        .accessibilityLabel("下一集")
                    }

                    lockButton

                    Button(action: toggleFullscreen) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 34, height: 34)
                    }
                    .accessibilityLabel("全屏")
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 16)
            .mmGlass(radius: 30, dark: true)
            .padding(.horizontal, 20)
            .padding(.bottom, 32)
        }
    }

    /// 更多菜单（安卓底栏长按/更多：比例、字幕、弹幕、音轨、截图、定时、片头片尾、PiP）。
    private var moreMenu: some View {
        Menu {
            Button { onCycleAspect?(); poke() } label: {
                Label("画面比例：\(aspectLabel)", systemImage: "aspectratio")
            }
            Button { onSearchSubtitle?() } label: { Label("在线字幕搜索", systemImage: "captions.bubble") }
            Button { onOpenSubtitle?() } label: { Label("导入字幕文件", systemImage: "doc.badge.plus") }
            Button { onSearchDanmaku?() } label: { Label("在线弹幕搜索", systemImage: "text.bubble") }
            Button { onCast?() } label: { Label("DLNA 投屏", systemImage: "tv") }
            Button { onToggleDanmaku?(); poke() } label: {
                Label(danmakuOn ? "关闭弹幕" : "开启弹幕", systemImage: "text.bubble")
            }
            Button { onOpenTracks?() } label: { Label("音轨 / 字幕轨", systemImage: "waveform") }
            Button { onScreenshot?(); poke() } label: { Label("截图", systemImage: "camera") }
            Button { onPictureInPicture?() } label: { Label("画中画", systemImage: "pip.enter") }
            Menu {
                ForEach([0, 15, 30, 45, 60, 90], id: \.self) { minutes in
                    Button(minutes == 0 ? "关闭" : "\(minutes) 分钟后") {
                        onSleepTimer?(minutes); poke()
                    }
                }
            } label: { Label("定时关闭", systemImage: "timer") }
            Button { onMarkIntro?(); poke() } label: { Label("设为片头结束", systemImage: "forward.frame") }
            Button { onMarkOutro?(); poke() } label: { Label("设为片尾开始", systemImage: "backward.frame") }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 42, height: 34)
                .mmGlass(radius: 17, dark: true)
        }
        .accessibilityLabel("更多")
    }

    private var lockButton: some View {
        Button {
            locked.toggle()
            if !locked { poke() }
            showHUD(icon: locked ? "lock.fill" : "lock.open.fill",
                    text: locked ? "已锁定" : "已解锁")
        } label: {
            Image(systemName: locked ? "lock.fill" : "lock.open.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 34, height: 34)
                .background(locked ? Color.black.opacity(0.4) : Color.clear)
                .clipShape(Circle())
        }
        .accessibilityLabel(locked ? "解锁" : "锁定")
    }

    /// 自绘进度条：已播强调色、缓冲轨道白 25%、拖动放大圆点。
    private var progressBar: some View {
        GeometryReader { geo in
            let fraction = duration > 0
                ? min(max((scrubTarget ?? currentTime) / duration, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.30))
                    .frame(height: 4)
                Capsule()
                    .fill(.white.opacity(0.55))
                    .frame(width: geo.size.width * (duration > 0 ? min(max(bufferedTime / duration, 0), 1) : 0), height: 4)
                Capsule()
                    .fill(.white)
                    .frame(width: geo.size.width * fraction, height: 4)
                Circle()
                    .fill(.white)
                    .frame(width: scrubTarget == nil ? 17 : 20,
                           height: scrubTarget == nil ? 17 : 20)
                    .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
                    .offset(x: geo.size.width * fraction - 8.5)
                if let target = scrubTarget {
                    Text(PlayerView.formatTime(target))
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .mmGlass(radius: 12, dark: true)
                        .offset(x: min(max(geo.size.width * fraction - 30, 0), max(geo.size.width - 60, 0)), y: -34)
                }
            }
            .frame(height: 28)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        let f = min(max(value.location.x / geo.size.width, 0), 1)
                        scrubTarget = f * duration
                        poke()
                    }
                    .onEnded { _ in
                        if let target = scrubTarget { onSeek(target) }
                        scrubTarget = nil
                        poke()
                    }
            )
        }
        .frame(height: 28)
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
                    onTogglePlay()
                    showHUD(icon: isPlaying ? "pause.fill" : "play.fill",
                            text: isPlaying ? "暂停" : "播放")
                }
                poke()
            }
            .exclusively(before:
                SpatialTapGesture(count: 1)
                    .onEnded { _ in
                        guard !locked else { return }
                        withAnimation(.easeInOut(duration: 0.2)) {
                            controlsVisible.toggle()
                        }
                        if controlsVisible { scheduleHide() }
                    }
            )
    }

    private func dragGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 14)
            .onChanged { value in
                guard !locked else { return }
                if dragStart == nil {
                    dragStart = (value.startLocation, currentTime,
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
                    showHUD(icon: newValue == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                            text: "音量 \(Int(newValue * 100))%", sticky: true)
                }
            }
            .onEnded { _ in
                if let target = scrubTarget {
                    onSeek(target)
                    scrubTarget = nil
                }
                dragStart = nil
                hideHUD()
                poke()
            }
    }

    private var longPressGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.45)
            .onEnded { _ in
                guard !locked, !longPressBoosting else { return }
                longPressBoosting = true
                rateBeforeBoost = rate
                onSetRate(2.0)
                showHUD(icon: "forward.fill", text: "2.0x 倍速中", sticky: true)
            }
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onEnded { _ in
                guard longPressBoosting else { return }
                longPressBoosting = false
                onSetRate(rateBeforeBoost)
                hideHUD()
            }
    }

    // MARK: - 辅助

    private func seekBy(_ delta: Double) {
        let target = min(max(currentTime + delta, 0), max(duration, 0))
        onSeek(target)
        showHUD(icon: delta > 0 ? "goforward.10" : "gobackward.10",
                text: delta > 0 ? "快进 10 秒" : "快退 10 秒")
    }

    private func toggleFullscreen() {
        poke()
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene
        else { return }
        let isLandscape = scene.interfaceOrientation.isLandscape
        let mask: UIInterfaceOrientationMask = isLandscape ? .portrait : .landscapeRight
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }

    private func poke() {
        withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = true }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        let task = DispatchWorkItem {
            if isPlaying && !locked {
                withAnimation(.easeInOut(duration: 0.25)) { controlsVisible = false }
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
        withAnimation(.easeOut(duration: 0.2)) {
            hudText = nil
            hudIcon = nil
        }
    }

    private func rateLabel(_ rate: Float) -> String {
        rate == 1.0 ? "1.0x" : String(format: "%gx", rate)
    }
}

/// 系统音量读写（MPVolumeView 滑杆，iOS 无公开 API 的通行做法）。
enum SystemVolume {
    private static let volumeView = MPVolumeView(frame: .zero)

    private static var slider: UISlider? {
        volumeView.subviews.compactMap { $0 as? UISlider }.first
    }

    static var value: Float { slider?.value ?? 0.5 }

    static func set(_ value: Float) {
        slider?.value = value
    }
}
