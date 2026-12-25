import AVFoundation
import SwiftUI
import UIKit

// MARK: - 短剧全屏观看（定版线 C，2026-12-23 画幅定向）
//
// 与线 A「沉浸隐藏顶底栏」是两个独立全屏形态，用户确认两个都要：
// 线 A 在 Feed 内隐藏顶底栏沉浸刷；本线点「全屏」按视频画幅
// 定向——竖屏视频保持竖屏铺满，横屏视频才横屏全屏。
// 停留锁定保留：全屏内继续喂同一 ShortDramaFeedModel，停留计时、
// 剧集模式、播完自动下一集、失败跳过全部沿用 Feed 语义，不另造状态机。
//
// 不复用 PlayerView 的原因（刻意取舍）：
// ① PlayerView 以 PlayResult 自管 load/选线（见②），且其
//    画幅定向与选集抽屉口径与短剧全屏不同；
// ② PlayerView 以 PlayResult 为入参自管 load/选线，Feed 的
//    PlayResult（含 ticket/直链）只存在 ShortDramaPlayerController
//    私有内存里，透传出来既扩大凭据面又有重解析/重缓冲风险。
// 本线共享同一 ShortDramaPlayerController（同一 PlayerSession 三引擎）：
// 进/退全屏不 load、不 seek、不 pause，进度与缓冲原样延续，强制硬解
// 与详情竞速均不触碰。方向走现有 OrientationManager（mask 收窄 +
// requestGeometryUpdate 系统旋转动画 + host 吞请求重试），不新造旋转栈。
//
// 表面移交（与详情小窗↔全屏同一纪律）：mpv/FS 渲染视图是引擎单例
// UIView，同一时刻只能挂一处。Feed 侧在全屏呈现期间必须摘下自己的
// 播放表面（黑底/海报底衬占位），全屏挂载单例，退出 dismiss 后
// Feed 表面重挂。接线点见文件末尾注释与线 C 报告。

// MARK: 纯逻辑（单测覆盖：装框 / 抽屉宽 / 控制栏自动隐藏 / 进退方向）

enum ShortDramaFullscreenLogic {

    /// 全屏表面尺寸：永远完整装框（fit），绝不 fill 裁切。
    /// 竖屏片进横屏容器是左右留白（海报模糊底衬填充），关键画面
    /// 一像素不裁；横屏片按宽装框上下留白。Feed 内的
    /// ShortDramaFeedLogic.surfaceSize 对竖屏片允许 ≤25% 裁切铺满，
    /// 全屏观看不沿用该取舍——用户点全屏就是要看完整画面。
    /// 分辨率未知（首帧前）返回容器尺寸占位，表面常显不透明
    /// （opacity=0 时 AVPlayerLayer 不出首帧，见 lessons 2026-12-23）。
    static func surfaceSize(videoWidth: Double,
                            videoHeight: Double,
                            containerWidth: Double,
                            containerHeight: Double) -> (width: Double, height: Double) {
        surfaceSize(videoWidth: videoWidth, videoHeight: videoHeight,
                    containerWidth: containerWidth,
                    containerHeight: containerHeight, fill: false)
    }

    /// 表面尺寸：fill=true 时铺满容器（竖屏片竖屏全屏，
    /// 等比放大裁边）；fill=false 完整装框不裁切（横屏片）。
    static func surfaceSize(videoWidth: Double,
                            videoHeight: Double,
                            containerWidth: Double,
                            containerHeight: Double,
                            fill: Bool) -> (width: Double, height: Double) {
        guard videoWidth > 0, videoHeight > 0,
              containerWidth > 0, containerHeight > 0,
              videoWidth.isFinite, videoHeight.isFinite else {
            return (max(containerWidth, 0), max(containerHeight, 0))
        }
        let scale = fill
            ? max(containerWidth / videoWidth,
                  containerHeight / videoHeight)
            : min(containerWidth / videoWidth,
                  containerHeight / videoHeight)
        return (videoWidth * scale, videoHeight * scale)
    }

    /// 全屏定向（2026-12-23 真机反馈）：横屏视频才横屏，
    /// 竖屏/方版保持竖屏铺满；画幅未知（首帧前）先竖屏，
    /// 尺寸到达后由视图补转。iPad 不强制方向。
    enum Orientation: Equatable {
        case portrait
        case landscape
    }

    static func orientation(videoWidth: Double,
                            videoHeight: Double,
                            isPad: Bool) -> Orientation {
        guard !isPad, videoWidth > 0, videoHeight > 0,
              videoWidth.isFinite, videoHeight.isFinite,
              videoWidth > videoHeight else { return .portrait }
        return .landscape
    }

    /// 选集右抽屉宽：横屏 26%（UI规格播放器抽屉口径），
    /// 下限 248 保 3 列集数格可点，上限 360 防 iPad 过宽；
    /// 旋转动画中容器仍是竖屏窄宽时不超过容器 80%。
    static func drawerWidth(containerWidth: Double) -> Double {
        guard containerWidth > 0 else { return 248 }
        let preferred = min(max(containerWidth * 0.26, 248), 360)
        return min(preferred, containerWidth * 0.8)
    }

    /// 控制栏自动隐藏延迟（秒）：与主流横屏播放器同量级，
    /// 够看清标题/进度，又不长时间遮画面。
    static let chromeAutoHideDelay: Double = 3.5

    /// 是否允许自动隐藏控制栏：暂停/选集抽屉打开/拖进度/错误卡
    /// 在屏时不隐藏——用户正需要操作入口，藏了等于把人困住。
    static func shouldAutoHideChrome(wantsToPlay: Bool,
                                     drawerOpen: Bool,
                                     isScrubbing: Bool,
                                     hasError: Bool) -> Bool {
        wantsToPlay && !drawerOpen && !isScrubbing && !hasError
    }

    /// 是否可能强制横屏（iPhone 且横屏视频时）；iPad 不强制。
    /// 具体是否转由 orientation(videoWidth:videoHeight:isPad:) 定。
    static func shouldForceLandscape(isPad: Bool) -> Bool { !isPad }

    /// 退出全屏的处置：横屏中先转回竖屏再无动画 dismiss
    /// （与 PlayerView.closePlayer 同纪律：旋转与 cover 消失
    /// 动画叠加会出残影/错位）；已是竖屏或 iPad 直接 dismiss。
    enum ExitAction: Equatable {
        case dismissNow
        case rotateToPortraitThenDismiss
    }

    static func exitAction(isLandscapeLayout: Bool,
                           isPad: Bool) -> ExitAction {
        if isPad || !isLandscapeLayout { return .dismissNow }
        return .rotateToPortraitThenDismiss
    }

    /// 全屏控制栏安全区内边距（2026-12-24 真机截图：顶栏被
    /// 灵动岛压住）。根因：fullScreenCover 外层 ignoresSafeArea
    /// 后 GeometryReader 的 safeAreaInsets 读数为 0，max(inset,10)
    /// 等于贴顶。调用方须合并窗口真实安全区传入，这里再给
    /// 兜底下限：竖屏顶 ≥54（灵动岛/状态栏以下）、底 ≥24
    /// （Home 指示条以上）；横屏左右 ≥16 且尊重传入的岛侧
    /// inset，顶/底小边距。标题与按钮完整露出不截断。
    struct ChromeInsets: Equatable {
        let top: Double
        let bottom: Double
        let leading: Double
        let trailing: Double
    }

    static func chromeInsets(safeTop: Double, safeBottom: Double,
                             safeLeading: Double, safeTrailing: Double,
                             isLandscape: Bool) -> ChromeInsets {
        if isLandscape {
            return ChromeInsets(
                top: max(safeTop, 10) + 2,
                bottom: max(safeBottom, 12),
                leading: max(safeLeading, 16),
                trailing: max(safeTrailing, 16))
        }
        return ChromeInsets(
            top: max(safeTop, 54) + 4,
            bottom: max(safeBottom, 24),
            leading: max(safeLeading, 16),
            trailing: max(safeTrailing, 16))
    }

    /// 上一集可用：不在首集。
    static func canGoPreviousEpisode(episodeIndex: Int) -> Bool {
        episodeIndex > 0
    }

    /// 下一集可用：总集数未知时放行（selectEpisodeIndex 拉集表
    /// 判定，没有下一集会 toast「已是最新集」，不假装禁用）；
    /// 已知总数且在最新集时禁用。
    static func canGoNextEpisode(episodeIndex: Int,
                                 totalEpisodes: Int?) -> Bool {
        guard let totalEpisodes, totalEpisodes > 0 else { return true }
        return episodeIndex + 1 < totalEpisodes
    }
}

// MARK: 入口按钮（供线 A/主线放进 Feed 右侧操作栏或底栏）

/// 「全屏」入口：样式与 Feed 右侧操作栏 railButton 一致
/// （50pt 深色玻璃圆 + 11pt 标签，热区 ≥44pt）。
/// 点按时以无动画 transaction 触发呈现——cover 无动画上屏后
/// 全屏页 onAppear 再发单次系统旋转请求，整窗只转一次；
/// 带滑入动画呈现会与旋转叠加出残影（PlayerView 同款教训）。
/// 绝不能用 UIView.setAnimationsEnabled(false) 全局关动画：
/// 旋转请求在动画关闭期发出会转不过去、内容错位（27ab41b）。
struct ShortDramaFullscreenEntryButton: View {
    let action: () -> Void

    var body: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { action() }
        } label: {
            VStack(spacing: 5) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(MMDesign.Typography.scaled(
                        size: 20, weight: .medium, relativeTo: .body))
                    .foregroundColor(.white)
                    .frame(width: 50, height: 50)
                    .mmGlass(radius: 25, dark: true)
                Text("全屏")
                    .font(MMDesign.Typography.scaled(
                        size: 11, weight: .medium, relativeTo: .caption))
                    .foregroundColor(.white.opacity(0.92))
                    .shadow(color: .black.opacity(0.55),
                            radius: 4, x: 0, y: 1)
            }
            .frame(minWidth: 56, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(MMPressStyle())
        .accessibilityLabel("全屏播放")
        .accessibilityHint("按视频画幅全屏观看这一集，退出回到当前集当前进度")
    }
}

// MARK: Feed 侧接线（主线整合，ShortDramaView 只需三处小改）
//
// ① @State private var showFullscreen = false
// ② page() 里当前页表面加移交守卫（全屏期间 Feed 让出单例表面）：
//      if isCurrent {
//          if !showFullscreen { playerSurface(geo: geo) }
//          ...
//      }
//    并在操作栏放 ShortDramaFullscreenEntryButton { showFullscreen = true }
// ③ body 末尾挂 .shortDramaFullscreenCover(model: model,
//                                          isPresented: $showFullscreen)
// 不需要调 model.hide()/show()：fullScreenCover 呈现不触发下层
// onDisappear，播放不中断；退后台仍由 Feed 的 scenePhase 暂停/续播。

extension View {
    /// 短剧横屏全屏 cover：呈现/方向/退出恢复全部封装在此，
    /// Feed 侧只管 isPresented 与表面移交守卫。
    func shortDramaFullscreenCover(model: ShortDramaFeedModel,
                                   isPresented: Binding<Bool>) -> some View {
        modifier(ShortDramaFullscreenCoverModifier(
            model: model, isPresented: isPresented))
    }
}

private struct ShortDramaFullscreenCoverModifier: ViewModifier {
    @ObservedObject var model: ShortDramaFeedModel
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: $isPresented, onDismiss: {
            // 安全兜底：正常退出已在全屏页内先转回竖屏再 dismiss；
            // 若 onDisappear 因故没跑，这里再恢复一次（重复调用无害，
            // mask 已是竖屏时只是多发一次同向请求）。iPad 从未改
            // 方向，不发请求免得把用户当前方向掰走。
            if ShortDramaFullscreenLogic.shouldForceLandscape(
                isPad: UIDevice.current.userInterfaceIdiom == .pad) {
                OrientationManager.restorePortrait()
            }
        }) {
            ShortDramaFullscreenView(model: model)
        }
    }
}

// MARK: 全屏播放页

/// 横屏全屏观看：共享 Feed 的 ShortDramaFeedModel/播放会话，
/// 进退不重解析、不 seek、不暂停——同集同进度无缝往返。
/// 选集走右抽屉（横屏 26% 口径）、进度可拖、单击显隐控制栏、
/// 双击暂停/继续，播完/锁定/失败语义全部沿用 Feed 模型。
struct ShortDramaFullscreenView: View {
    @ObservedObject var model: ShortDramaFeedModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var chromeVisible = true
    @State private var showEpisodeDrawer = false
    @State private var episodeGroupSelection: Int?
    @State private var isScrubbing = false
    @State private var isLandscapeLayout = false
    @State private var pendingCloseAfterPortrait = false
    /// 本次全屏是否已强制横屏（横屏视频才转，退出才需恢复）。
    @State private var forcedLandscape = false
    @State private var chromeHideTask: Task<Void, Never>?

    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    /// 合并 GeometryReader 与窗口真实安全区：外层 ignoresSafeArea
    /// 时 geo inset 为 0，窗口 inset 仍是灵动岛/Home 条真值。
    private func chromeInsets(geo: GeometryProxy)
        -> ShortDramaFullscreenLogic.ChromeInsets {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.safeAreaInsets ?? .zero
        return ShortDramaFullscreenLogic.chromeInsets(
            safeTop: Double(max(geo.safeAreaInsets.top, window.top)),
            safeBottom: Double(max(geo.safeAreaInsets.bottom, window.bottom)),
            safeLeading: Double(max(geo.safeAreaInsets.leading, window.left)),
            safeTrailing: Double(max(geo.safeAreaInsets.trailing, window.right)),
            isLandscape: geo.size.width > geo.size.height)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                backdrop
                playerSurface(geo: geo)
                tapLayer
                centerOverlay
                if chromeVisible {
                    chrome(geo: geo)
                        .transition(.opacity)
                }
                if let toast = model.toast {
                    toastView(toast, geo: geo)
                }
                if showEpisodeDrawer {
                    episodeDrawer(geo: geo)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear {
                isLandscapeLayout = geo.size.width > geo.size.height
            }
            .onChange(of: geo.size.width > geo.size.height) { landscape in
                isLandscapeLayout = landscape
                // 退出时序：先转回竖屏、几何真变竖了再无动画 dismiss，
                // Feed 表面在竖屏下重挂，不与旋转动画打架。
                if pendingCloseAfterPortrait && !landscape {
                    pendingCloseAfterPortrait = false
                    dismissWithoutAnimation()
                }
            }
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        // 全屏播放器字号上限与 PlayerView 一致取向 AX1，
        // VoiceOver 标签不受影响。
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .statusBarHidden(true)
        .toolbar(.hidden, for: .tabBar)
        .onAppear { enterFullscreen() }
        .onChange(of: model.player.videoSize) { _ in
            // 首帧前画幅未知先竖屏，尺寸到达确认横屏再补转。
            applyOrientationIfNeeded()
        }
        .onDisappear { exitFullscreenCleanup() }
        .onChange(of: model.player.wantsToPlay) { wants in
            // 暂停即亮控制栏且不自动隐藏；恢复播放重新计时隐藏。
            if !wants {
                showChrome()
            } else {
                scheduleChromeHide()
            }
        }
        .onChange(of: model.itemError) { error in
            if error != nil { showChrome() }
        }
    }

    // MARK: 进 / 退

    private func enterFullscreen() {
        // 引擎画面比例钉回原始比例：全屏装框靠表面 frame 等比，
        // mpv/FS 若残留铺满裁切模式会在框内继续裁关键画面。
        // Feed 表面同样按等比框呈现，退出后无需恢复。
        model.player.session.mpvEngine.setAspect(.fit)
        model.player.session.fsEngine.setAspect(.fit)
        AppLogger.shared.log(
            "SHORT",
            "fullscreen enter episode=\((model.currentItem?.episodeIndex ?? 0) + 1) series=\(model.isSeriesMode) kind=\(model.player.kind.rawValue)")
        scheduleChromeHide()
        // 按画幅定向：横屏视频才转横，竖屏保持竖屏铺满。
        DispatchQueue.main.async { applyOrientationIfNeeded() }
    }

    private func applyOrientationIfNeeded() {
        let video = model.player.videoSize
        let target = ShortDramaFullscreenLogic.orientation(
            videoWidth: Double(video.width),
            videoHeight: Double(video.height), isPad: isPad)
        guard target == .landscape, !forcedLandscape else { return }
        forcedLandscape = true
        AppLogger.shared.log(
            "SHORT",
            "fullscreen landscape video=\(Int(video.width))x\(Int(video.height))")
        OrientationManager.forceLandscape()
    }

    private func exitFullscreenCleanup() {
        chromeHideTask?.cancel()
        chromeHideTask = nil
        AppLogger.shared.log(
            "SHORT",
            "fullscreen exit episode=\((model.currentItem?.episodeIndex ?? 0) + 1) series=\(model.isSeriesMode)")
        // 不暂停、不停引擎：播放意图与进度原样交回 Feed 同集续播。
        // 只有本次强制过横屏才恢复方向（竖屏全屏没改过不动）。
        if forcedLandscape {
            OrientationManager.restorePortrait()
        }
    }

    /// 点返回/退出全屏：横屏先转竖、等几何变竖再无动画 dismiss；
    /// 0.6 秒兜底（host 吞旋转时不把用户困在全屏页）。
    private func close() {
        guard !pendingCloseAfterPortrait else { return }
        switch ShortDramaFullscreenLogic.exitAction(
            isLandscapeLayout: isLandscapeLayout, isPad: isPad) {
        case .dismissNow:
            if forcedLandscape {
                OrientationManager.restorePortrait()
            }
            dismissWithoutAnimation()
        case .rotateToPortraitThenDismiss:
            pendingCloseAfterPortrait = true
            OrientationManager.restorePortrait()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard pendingCloseAfterPortrait else { return }
                pendingCloseAfterPortrait = false
                dismissWithoutAnimation()
            }
        }
    }

    private func dismissWithoutAnimation() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { dismiss() }
    }

    // MARK: 底衬与播放表面

    /// 海报模糊底衬：竖屏片横屏左右留白、横屏片上下留白都由它
    /// 填充，不留纯黑死边；与 Feed backdrop 同口径。
    private var backdrop: some View {
        ZStack {
            Color(hex: 0x111112)
            if let poster = model.currentItem?.item.posterURL,
               !poster.isEmpty {
                PosterView(urlString: poster, fillFrame: true,
                           cornerRadius: 0, maxPixel: 480)
                    .blur(radius: 36)
                    .opacity(0.55)
            }
            Color.black.opacity(0.38)
        }
        .ignoresSafeArea()
    }

    /// 播放表面完整装框居中：表面尺寸即视频等比尺寸，
    /// 三引擎在框内等比呈现（AV resizeAspect / mpv·FS 原始比例），
    /// 不裁关键画面。表面必须常显（opacity=0 不出首帧，见 lessons）。
    private func playerSurface(geo: GeometryProxy) -> some View {
        let video = model.player.videoSize
        // 竖屏/方版视频竖屏铺满（fill 裁边），横屏完整装框。
        let fill = ShortDramaFullscreenLogic.orientation(
            videoWidth: Double(video.width),
            videoHeight: Double(video.height),
            isPad: isPad) == .portrait
            && video.width > 0 && video.height > 0
        let size = ShortDramaFullscreenLogic.surfaceSize(
            videoWidth: Double(video.width),
            videoHeight: Double(video.height),
            containerWidth: Double(geo.size.width),
            containerHeight: Double(geo.size.height),
            fill: fill)
        return Group {
            switch model.player.kind {
            case .avPlayer:
                ShortDramaFullscreenAVSurface(
                    player: model.player.session.avEngine.player)
            case .mpv:
                MPVRenderView(engine: model.player.session.mpvEngine)
            case .fsPlayer:
                FSRenderView(engine: model.player.session.fsEngine)
            }
        }
        .frame(width: CGFloat(size.width), height: CGFloat(size.height))
        .frame(width: geo.size.width, height: geo.size.height)
        .clipped()
    }

    /// 单击显隐控制栏、双击暂停/继续（与 Feed 手势同族：
    /// 双击时单击先触发两次净零，不误藏控制栏）。
    private var tapLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                model.togglePlay()
                showChrome()
            }
            .onTapGesture(count: 1) {
                if chromeVisible {
                    hideChrome()
                } else {
                    showChrome()
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.currentItem?.item.title ?? "短剧全屏播放")
            .accessibilityHint("单击显示或隐藏控制栏，双击暂停或继续")
            .accessibilityAction(named: model.player.wantsToPlay ? "暂停" : "播放") {
                model.togglePlay()
            }
            .accessibilityAction(named: "退出全屏") { close() }
    }

    // MARK: 中央浮层（加载 / 缓冲 / 暂停 / 错误，与 Feed 同语义）

    @ViewBuilder
    private var centerOverlay: some View {
        if let error = model.itemError {
            VStack(spacing: 14) {
                Image(systemName: "play.slash")
                    .font(MMDesign.Typography.scaled(
                        size: 30, weight: .light, relativeTo: .title))
                    .foregroundColor(.white.opacity(0.9))
                Text(error)
                    .font(MMDesign.Typography.scaled(
                        size: 16, weight: .semibold, relativeTo: .body))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button("重试") {
                        model.retryCurrent()
                        noteInteraction()
                    }
                    .font(MMDesign.Typography.scaled(
                        size: 15, weight: .semibold, relativeTo: .body))
                    .foregroundColor(.black)
                    .padding(.horizontal, 26)
                    .frame(minHeight: 48)
                    .background(.white, in: Capsule())
                    .contentShape(Capsule())
                    Button(model.isSeriesMode ? "跳过这一集" : "跳过这一条") {
                        model.skipCurrent()
                        noteInteraction()
                    }
                    .font(MMDesign.Typography.scaled(
                        size: 15, weight: .semibold, relativeTo: .body))
                    .foregroundColor(.white)
                    .padding(.horizontal, 22)
                    .frame(minHeight: 48)
                    .mmGlass(radius: 24, dark: true)
                    .contentShape(Capsule())
                }
            }
            .padding(24)
            .mmGlass(radius: MMDesign.Radius.card, dark: true)
            .padding(.horizontal, 36)
        } else if model.isResolving || !model.player.hasFirstFrame {
            HStack(spacing: 10) {
                ProgressView().tint(.white)
                Text("正在加载这一集…")
                    .font(MMDesign.Typography.scaled(
                        size: 14, weight: .medium, relativeTo: .footnote))
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 18)
            .frame(minHeight: 48)
            .mmGlass(radius: 24, dark: true)
            .allowsHitTesting(false)
            .accessibilityLabel("正在加载这一集")
        } else if model.player.isBuffering {
            ProgressView()
                .tint(.white)
                .scaleEffect(1.2)
                .padding(16)
                .mmGlass(radius: 28, dark: true)
                .allowsHitTesting(false)
                .accessibilityLabel("正在缓冲")
        } else if !model.player.wantsToPlay {
            Image(systemName: "play.fill")
                .font(MMDesign.Typography.scaled(
                    size: 30, weight: .semibold, relativeTo: .title))
                .foregroundColor(.white)
                .frame(width: 76, height: 76)
                .mmGlass(radius: 38, dark: true)
                .allowsHitTesting(false)
                .accessibilityLabel("已暂停，点按继续")
        }
    }

    // MARK: 控制栏（顶栏 + 底栏，高频操作在进度条底栏）

    private func chrome(geo: GeometryProxy) -> some View {
        VStack(spacing: 0) {
            topBar(geo: geo)
            Spacer()
            bottomBar(geo: geo)
        }
        .background(
            // 顶/底渐变压暗保文字可读，中段透明不遮画面；
            // 不拦截点按（tapLayer 在下层接手势）。
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [.black.opacity(0.55), .clear],
                    startPoint: .top, endPoint: .bottom)
                    .frame(height: 96)
                Spacer()
                LinearGradient(
                    colors: [.clear, .black.opacity(0.62)],
                    startPoint: .top, endPoint: .bottom)
                    .frame(height: 132)
            }
            .allowsHitTesting(false))
    }

    private func topBar(geo: GeometryProxy) -> some View {
        HStack(spacing: 12) {
            chromeCircleButton(icon: "chevron.left",
                               label: "退出全屏",
                               hint: "回到竖屏短剧流，同一集同一进度继续播放") {
                close()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(model.currentItem?.item.title ?? "短剧")
                    .font(MMDesign.Typography.scaled(
                        size: 17, weight: .bold, relativeTo: .headline))
                    .foregroundColor(.white)
                    .lineLimit(1)
                if let item = model.currentItem {
                    Text(model.isSeriesMode
                         ? "剧集模式 · \(item.episodeLabel)"
                         : item.episodeLabel)
                        .font(MMDesign.Typography.scaled(
                            size: 12, weight: .medium, relativeTo: .caption))
                        .foregroundColor(.white.opacity(0.78))
                        .lineLimit(1)
                }
            }
            Spacer()
            chromeCircleButton(
                icon: model.player.isMuted
                    ? "speaker.slash.fill" : "speaker.wave.2.fill",
                label: model.player.isMuted ? "已静音" : "静音",
                hint: model.player.isMuted ? "恢复声音" : "静音播放") {
                    model.toggleMute()
                    noteInteraction()
                }
            Button {
                openEpisodeDrawer()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.stack")
                        .font(MMDesign.Typography.scaled(
                            size: 15, weight: .semibold,
                            relativeTo: .subheadline))
                    Text("选集")
                        .font(MMDesign.Typography.scaled(
                            size: 14, weight: .semibold,
                            relativeTo: .subheadline))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .mmGlass(radius: 22, dark: true)
                .contentShape(Capsule())
            }
            .buttonStyle(MMPressStyle())
            .accessibilityLabel("选集")
            .accessibilityHint("打开选集抽屉切换剧集")
        }
        .padding(.leading, chromeInsets(geo: geo).leading)
        .padding(.trailing, chromeInsets(geo: geo).trailing)
        .padding(.top, chromeInsets(geo: geo).top)
    }

    private func bottomBar(geo: GeometryProxy) -> some View {
        let item = model.currentItem
        let episodeIndex = item?.episodeIndex ?? 0
        return VStack(spacing: 2) {
            ShortDramaFullscreenProgressBar(
                timeline: model.player.timeline,
                hasError: model.itemError != nil,
                onSeek: { fraction in
                    model.seek(toFraction: fraction)
                    noteInteraction()
                },
                onScrubbingChanged: { scrubbing in
                    isScrubbing = scrubbing
                    if scrubbing {
                        chromeHideTask?.cancel()
                    } else {
                        scheduleChromeHide()
                    }
                })
            HStack(spacing: 8) {
                // 失败态不给假播放钮：重试/跳过在中央错误卡，
                // 这里如实标播放失败，上下集仍可用。
                if model.itemError != nil {
                    Text("播放失败")
                        .font(MMDesign.Typography.scaled(
                            size: 13, weight: .semibold,
                            relativeTo: .footnote))
                        .foregroundColor(.white.opacity(0.85))
                        .padding(.horizontal, 6)
                        .accessibilityLabel("播放失败")
                } else {
                    chromeCircleButton(
                        icon: model.player.wantsToPlay ? "pause.fill" : "play.fill",
                        label: model.player.wantsToPlay ? "暂停" : "播放",
                        hint: model.player.wantsToPlay ? "暂停这一集" : "继续播放这一集") {
                            model.togglePlay()
                            noteInteraction()
                        }
                }
                chromeCircleButton(
                    icon: "backward.end.fill",
                    label: "上一集",
                    hint: "切换到上一集",
                    enabled: ShortDramaFullscreenLogic.canGoPreviousEpisode(
                        episodeIndex: episodeIndex)) {
                        model.selectEpisodeIndex(episodeIndex - 1)
                        noteInteraction()
                    }
                chromeCircleButton(
                    icon: "forward.end.fill",
                    label: "下一集",
                    hint: "切换到下一集",
                    enabled: ShortDramaFullscreenLogic.canGoNextEpisode(
                        episodeIndex: episodeIndex,
                        totalEpisodes: item?.totalEpisodes)) {
                        model.selectEpisodeIndex(episodeIndex + 1)
                        noteInteraction()
                    }
                Spacer()
                if let item {
                    Text(item.episodeLabel)
                        .font(MMDesign.Typography.scaled(
                            size: 12, weight: .medium, relativeTo: .caption))
                        .foregroundColor(.white.opacity(0.78))
                        .lineLimit(1)
                }
                chromeCircleButton(
                    icon: "arrow.down.right.and.arrow.up.left",
                    label: "退出全屏",
                    hint: "回到竖屏短剧流，同一集同一进度继续播放") {
                        close()
                    }
            }
        }
        .padding(.leading, chromeInsets(geo: geo).leading)
        .padding(.trailing, chromeInsets(geo: geo).trailing)
        .padding(.bottom, chromeInsets(geo: geo).bottom)
    }

    private func chromeCircleButton(icon: String,
                                    label: String,
                                    hint: String,
                                    enabled: Bool = true,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(MMDesign.Typography.scaled(
                    size: 17, weight: .semibold, relativeTo: .body))
                .foregroundColor(.white.opacity(enabled ? 1 : 0.35))
                .frame(width: 44, height: 44)
                .mmGlass(radius: 22, dark: true)
                .contentShape(Circle())
        }
        .buttonStyle(MMPressStyle())
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
    }

    // MARK: 控制栏显隐计时

    private func showChrome() {
        withAnimation(reduceMotion ? .easeOut(duration: 0.15)
                                   : MMDesign.Motion.fade) {
            chromeVisible = true
        }
        scheduleChromeHide()
    }

    private func hideChrome() {
        chromeHideTask?.cancel()
        chromeHideTask = nil
        withAnimation(reduceMotion ? .easeOut(duration: 0.15)
                                   : MMDesign.Motion.fade) {
            chromeVisible = false
        }
    }

    /// 任意控制操作后亮栏并重置自动隐藏计时。
    private func noteInteraction() {
        showChrome()
    }

    private func scheduleChromeHide() {
        chromeHideTask?.cancel()
        chromeHideTask = nil
        guard ShortDramaFullscreenLogic.shouldAutoHideChrome(
            wantsToPlay: model.player.wantsToPlay,
            drawerOpen: showEpisodeDrawer,
            isScrubbing: isScrubbing,
            hasError: model.itemError != nil) else { return }
        chromeHideTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: UInt64(
                    ShortDramaFullscreenLogic.chromeAutoHideDelay
                        * 1_000_000_000))
            guard !Task.isCancelled else { return }
            // 醒来复核条件：期间暂停/开抽屉/拖进度/报错都不藏。
            guard ShortDramaFullscreenLogic.shouldAutoHideChrome(
                wantsToPlay: model.player.wantsToPlay,
                drawerOpen: showEpisodeDrawer,
                isScrubbing: isScrubbing,
                hasError: model.itemError != nil) else { return }
            hideChrome()
        }
    }

    // MARK: 选集右抽屉（与 Feed 底部选集面板同数据/同语义）

    private func openEpisodeDrawer() {
        episodeGroupSelection = nil
        model.loadEpisodePanelRefs()
        withAnimation(reduceMotion ? .easeOut(duration: 0.18)
                                   : MMDesign.Motion.drawer) {
            showEpisodeDrawer = true
        }
        showChrome()
    }

    private func closeEpisodeDrawer() {
        withAnimation(reduceMotion ? .easeOut(duration: 0.18)
                                   : MMDesign.Motion.drawer) {
            showEpisodeDrawer = false
        }
        scheduleChromeHide()
    }

    private func episodeDrawer(geo: GeometryProxy) -> some View {
        let total = model.episodePanelRefs.isEmpty
            ? (model.currentItem?.totalEpisodes ?? 0)
            : model.episodePanelRefs.count
        let groups = ShortDramaFeedLogic.episodeGroups(totalEpisodes: total)
        let currentEpisode = model.currentItem?.episodeIndex ?? 0
        let selectedGroup = min(
            max(episodeGroupSelection
                ?? ShortDramaFeedLogic.episodeGroupIndex(
                    episodeIndex: currentEpisode, totalEpisodes: total),
                0),
            max(groups.count - 1, 0))
        return ZStack(alignment: .trailing) {
            Color.black.opacity(0.38)
                .ignoresSafeArea()
                .onTapGesture { closeEpisodeDrawer() }
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.currentItem?.item.title ?? "选集")
                            .font(MMDesign.Typography.scaled(
                                size: 17, weight: .bold,
                                relativeTo: .headline))
                            .foregroundColor(.white)
                            .lineLimit(2)
                        if let item = model.currentItem {
                            Text(model.isSeriesMode
                                 ? "剧集模式 · \(item.episodeLabel)"
                                 : item.episodeLabel)
                                .font(MMDesign.Typography.caption)
                                .foregroundColor(.white.opacity(0.72))
                        }
                    }
                    Spacer()
                    Button { closeEpisodeDrawer() } label: {
                        Image(systemName: "xmark")
                            .font(MMDesign.Typography.scaled(
                                size: 14, weight: .bold,
                                relativeTo: .footnote))
                            .foregroundColor(.white)
                            .frame(width: 44, height: 44)
                            .mmGlass(radius: 22, dark: true)
                            .contentShape(Circle())
                    }
                    .buttonStyle(MMPressStyle())
                    .accessibilityLabel("关闭选集")
                }
                .padding(.horizontal, 16)
                .padding(.top, chromeInsets(geo: geo).top)
                .padding(.bottom, 10)

                if groups.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(groups.enumerated()),
                                    id: \.offset) { index, group in
                                Button {
                                    episodeGroupSelection = index
                                } label: {
                                    Text(ShortDramaFeedLogic.episodeGroupLabel(
                                        start: group.start, end: group.end))
                                        .font(MMDesign.Typography.scaled(
                                            size: 13, weight: .semibold,
                                            relativeTo: .footnote))
                                        .foregroundColor(
                                            index == selectedGroup
                                                ? .black : .white)
                                        .padding(.horizontal, 14)
                                        .frame(minHeight: 38)
                                        .background(
                                            index == selectedGroup
                                                ? Color.white
                                                : Color.white.opacity(0.12),
                                            in: Capsule())
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(MMPressStyle())
                                .accessibilityLabel(
                                    "第 \(group.start + 1) 到 \(group.end + 1) 集")
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    .padding(.bottom, 12)
                }

                if model.episodePanelLoading && model.episodePanelRefs.isEmpty {
                    LoadingView(message: "加载集表…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error = model.episodePanelError,
                          model.episodePanelRefs.isEmpty {
                    EmptyStateView(title: "集表没加载出来", message: error,
                                   systemImage: "rectangle.stack.badge.xmark",
                                   actionTitle: "重试") {
                        model.loadEpisodePanelRefs()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    episodeGrid(groups: groups,
                                selectedGroup: selectedGroup,
                                currentEpisode: currentEpisode)
                }
            }
            .frame(width: CGFloat(ShortDramaFullscreenLogic.drawerWidth(
                        containerWidth: Double(geo.size.width))),
                   height: geo.size.height)
            .mmGlass(radius: 28, dark: true)
            .padding(.trailing, chromeInsets(geo: geo).trailing - 16 > 0 ? chromeInsets(geo: geo).trailing - 16 : 0)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
    }

    private func episodeGrid(groups: [(start: Int, end: Int)],
                             selectedGroup: Int,
                             currentEpisode: Int) -> some View {
        let range: ClosedRange<Int>? = groups.indices.contains(selectedGroup)
            ? groups[selectedGroup].start...groups[selectedGroup].end
            : nil
        let refs = model.episodePanelRefs.filter { ref in
            range.map { $0.contains(ref.index) } ?? true
        }
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(),
                                                       spacing: 10),
                                   count: 3),
                    spacing: 10) {
                    ForEach(refs) { ref in
                        episodeCell(ref)
                            .id(ref.index)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
            }
            .onAppear {
                if refs.contains(where: { $0.index == currentEpisode }) {
                    proxy.scrollTo(currentEpisode, anchor: .center)
                }
            }
            .onChange(of: selectedGroup) { _ in
                if refs.contains(where: { $0.index == currentEpisode }) {
                    proxy.scrollTo(currentEpisode, anchor: .center)
                } else if let first = refs.first {
                    proxy.scrollTo(first.index, anchor: .top)
                }
            }
        }
    }

    private func episodeCell(_ ref: ShortDramaFeedEpisodeRef) -> some View {
        let isCurrent = ref.index == model.currentItem?.episodeIndex
        let isWatched = model.isWatched(episodeIndex: ref.index)
        // 已播秒数与播放进度同源（当前集实时位置/切走时
        // 保存位置），暂停或切走后不写「未播放」。
        let progress = model.episodeProgress(episodeIndex: ref.index)
        return Button {
            // 手动选集进/保持剧集模式（模型语义），关抽屉留在全屏续播。
            model.selectEpisode(ref)
            closeEpisodeDrawer()
            noteInteraction()
        } label: {
            VStack(spacing: 2) {
                HStack(spacing: 3) {
                    if isCurrent, model.itemError != nil {
                        Image(systemName: "play.slash")
                            .font(.system(size: 9, weight: .bold))
                    } else if isCurrent, model.player.isPlaying,
                              model.player.hasFirstFrame {
                        Image(systemName: "play.fill")
                            .font(.system(size: 9, weight: .bold))
                    } else if isWatched {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .bold))
                    }
                    Text("\(ref.index + 1)")
                        .font(MMDesign.Typography.scaled(
                            size: 15, weight: .semibold,
                            relativeTo: .subheadline))
                }
                Text(ShortDramaFeedLogic.episodeStatusText(
                        isCurrent: isCurrent, isWatched: isWatched,
                        hasError: model.itemError != nil,
                        isPlaying: model.player.isPlaying,
                        hasFirstFrame: model.player.hasFirstFrame,
                        isResolving: model.isResolving,
                        positionSeconds: progress?.positionSeconds ?? 0,
                        durationSeconds: progress?.durationSeconds ?? 0))
                    .font(MMDesign.Typography.scaled(
                        size: 10, weight: .medium, relativeTo: .caption2))
            }
            .foregroundColor(isCurrent ? .black
                             : Color.white.opacity(isWatched ? 0.55 : 1))
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(isCurrent ? Color.white : Color.white.opacity(0.12),
                        in: RoundedRectangle(
                            cornerRadius: MMDesign.Radius.episode,
                            style: .continuous))
            .contentShape(RoundedRectangle(
                cornerRadius: MMDesign.Radius.episode, style: .continuous))
        }
        .buttonStyle(MMPressStyle())
        .accessibilityLabel(
            "第 \(ref.index + 1) 集\(ShortDramaFeedLogic.episodeAccessibilitySuffix(isCurrent: isCurrent, isWatched: isWatched, hasError: model.itemError != nil, isPlaying: model.player.isPlaying, hasFirstFrame: model.player.hasFirstFrame, isResolving: model.isResolving, positionSeconds: progress?.positionSeconds ?? 0, durationSeconds: progress?.durationSeconds ?? 0))")
    }

    // MARK: Toast（锁定/已是最新集等模型提示，全屏内也要可见）

    private func toastView(_ message: String,
                           geo: GeometryProxy) -> some View {
        VStack {
            Text(message)
                .font(MMDesign.Typography.scaled(
                    size: 14, weight: .semibold, relativeTo: .footnote))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .mmGlass(radius: 22, dark: true)
                .padding(.horizontal, 36)
            Spacer()
        }
        .padding(.top, chromeInsets(geo: geo).top + 56)
        .allowsHitTesting(false)
        .accessibilityLabel(message)
    }
}

// MARK: - 进度条（叶节点订阅时间轴，不触发整页重绘）

private struct ShortDramaFullscreenProgressBar: View {
    @ObservedObject var timeline: PlaybackTimeline
    /// 失败态不展示假进度（S4）；显隐在本叶节点判定。
    let hasError: Bool
    let onSeek: (Double) -> Void
    let onScrubbingChanged: (Bool) -> Void
    @State private var scrubFraction: Double?

    var body: some View {
        let fraction = scrubFraction ?? ShortDramaFeedLogic.progressFraction(
            position: timeline.currentTime, duration: timeline.duration)
        if !ShortDramaFeedLogic.shouldShowPlaybackProgress(
            hasError: hasError, duration: timeline.duration) {
            Color.clear.frame(height: 44)
                .accessibilityHidden(true)
        } else {
        HStack(spacing: 10) {
            Text(ShortDramaFeedLogic.timeLabel(
                scrubFraction.map {
                    ShortDramaFeedLogic.seekSeconds(
                        fraction: $0, duration: timeline.duration)
                } ?? timeline.currentTime))
                .font(MMDesign.Typography.scaled(
                    size: 11, weight: .medium, relativeTo: .caption))
                .monospacedDigit()
                .foregroundColor(.white.opacity(0.85))
            GeometryReader { barGeo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.28))
                        .frame(height: 3)
                    Capsule().fill(Color.white)
                        .frame(width: max(barGeo.size.width
                                          * CGFloat(fraction), 0),
                               height: 3)
                    Circle().fill(Color.white)
                        .frame(width: 12, height: 12)
                        .offset(x: max(barGeo.size.width
                                       * CGFloat(fraction) - 6, 0))
                        .shadow(color: .black.opacity(0.35),
                                radius: 4, x: 0, y: 1)
                }
                .frame(height: 44)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard barGeo.size.width > 0 else { return }
                            if scrubFraction == nil {
                                onScrubbingChanged(true)
                            }
                            scrubFraction = min(max(
                                Double(value.location.x / barGeo.size.width),
                                0), 1)
                        }
                        .onEnded { _ in
                            if let scrubFraction {
                                onSeek(scrubFraction)
                            }
                            scrubFraction = nil
                            onScrubbingChanged(false)
                        })
            }
            .frame(height: 44)
            Text(ShortDramaFeedLogic.timeLabel(timeline.duration))
                .font(MMDesign.Typography.scaled(
                    size: 11, weight: .medium, relativeTo: .caption))
                .monospacedDigit()
                .foregroundColor(.white.opacity(0.85))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue(
            "\(ShortDramaFeedLogic.timeLabel(timeline.currentTime))，共 \(ShortDramaFeedLogic.timeLabel(timeline.duration))")
        .accessibilityAdjustableAction { direction in
            // VoiceOver 上下调：每次 ±10 秒（时长未知时不动作）。
            guard timeline.duration > 0 else { return }
            let delta = (direction == .increment ? 10.0 : -10.0)
                / timeline.duration
            onSeek(min(max(fraction + delta, 0), 1))
        }
        }
    }
}

// MARK: - AV 表面（框内等比，不裁切；与 Feed 表面同口径独立一份，
// 因 Feed 的 ShortDramaAVSurface 是文件私有，且全屏期间 Feed 表面
// 已按移交守卫摘下，同一 AVPlayer 不会被两层同时挂载）

private struct ShortDramaFullscreenAVSurface: UIViewRepresentable {
    let player: AVPlayer

    final class SurfaceView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> SurfaceView {
        let view = SurfaceView()
        view.backgroundColor = .black
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: SurfaceView, context: Context) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
        view.playerLayer.videoGravity = .resizeAspect
    }
}
