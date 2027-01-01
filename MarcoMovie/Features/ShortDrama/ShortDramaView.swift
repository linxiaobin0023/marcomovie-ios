import AVFoundation
import SwiftUI
import UIKit

// MARK: - 右栏去重 / 沉浸模式纯逻辑（单测覆盖，视图只消费）

/// 右栏动作全集。选集与分享已按用户确认移除：选集只留底部
/// 通栏入口，枚举里不存在这两项，视图按此清单渲染防回潮。
enum ShortDramaRailAction: CaseIterable, Equatable, Hashable {
    case favorite
    case detail
    case mute
    case fullscreen
    case immersive
}

/// 沉浸模式下单击画面的语义：操作层隐藏时单击只唤回、不误停
/// 播放；其余情况保持既有单击暂停/继续。
enum ShortDramaTapAction: Equatable {
    case revealChrome
    case togglePlayback
}

/// 全屏观看入口的去向：已接线交回调做横屏；未接线时退化为
/// 进入沉浸模式，入口不做死按钮（主线接线前不得宣称横屏已通）。
enum ShortDramaFullscreenEntryAction: Equatable {
    case requestLandscape
    case enterImmersiveFallback
}

enum ShortDramaFullscreenEntryPolicy {
    static func action(hasHandler: Bool) -> ShortDramaFullscreenEntryAction {
        hasHandler ? .requestLandscape : .enterImmersiveFallback
    }
}

/// 全屏观看请求（交主线/线 C 横屏播放）。只带 Feed 条目、当前
/// 位置与剧集模式标记，不含直链/ticket；接线方负责复用播放
/// 会话或暂停 Feed 并在返回时恢复（cover 形态下 Feed 重新
/// onAppear 会自动 show 续播），本视图调用回调前不暂停。
struct ShortDramaFullscreenRequest: Equatable {
    let item: ShortDramaFeedItem
    let positionSeconds: Double
    let isSeriesMode: Bool

    init(item: ShortDramaFeedItem, positionSeconds: Double,
         isSeriesMode: Bool) {
        self.item = item
        self.positionSeconds = positionSeconds.isFinite
            ? max(positionSeconds, 0) : 0
        self.isSeriesMode = isSeriesMode
    }
}

/// 沉浸模式操作层显隐状态机。进入沉浸立即隐藏；点按唤回后
/// 仍处沉浸（底部导航随操作层一起回来，可切 Tab），无操作
/// 自动再隐藏；退出沉浸恢复常显。停留锁定等播放语义不在此层。
struct ShortDramaChromeState: Equatable {
    private(set) var isImmersive = false
    private(set) var isChromeVisible = true

    /// 底部导航只在沉浸且操作层隐藏时隐藏；唤回即恢复。
    var isTabBarHidden: Bool { isImmersive && !isChromeVisible }

    mutating func enterImmersive() {
        isImmersive = true
        isChromeVisible = false
    }

    mutating func exitImmersive() {
        isImmersive = false
        isChromeVisible = true
    }

    mutating func revealChrome() {
        isChromeVisible = true
    }

    func tapAction() -> ShortDramaTapAction {
        isImmersive && !isChromeVisible ? .revealChrome : .togglePlayback
    }

    /// 自动隐藏只发生在沉浸+操作层可见+想播放+无拖拽/浮层时；
    /// 暂停、拖进度、上下滑、选集/信息/简介展开/错误浮层期间
    /// 操作层保持可见，不在用户操作中途抽走控件。
    @discardableResult
    mutating func autoHideChromeIfAllowed(wantsToPlay: Bool,
                                          isScrubbing: Bool,
                                          isDraggingPage: Bool,
                                          hasOverlay: Bool) -> Bool {
        guard ShortDramaImmersivePolicy.shouldAutoHide(
            state: self, wantsToPlay: wantsToPlay,
            isScrubbing: isScrubbing, isDraggingPage: isDraggingPage,
            hasOverlay: hasOverlay) else { return false }
        isChromeVisible = false
        return true
    }
}

enum ShortDramaImmersivePolicy {
    /// 右栏渲染顺序（收藏/详情/静音/全屏/沉浸），收紧间距后
    /// 五项与原五项同占位高度量级，不遮底部标题区。
    static let railActions: [ShortDramaRailAction] = [
        .favorite, .detail, .mute, .fullscreen, .immersive,
    ]
    /// 唤回后无操作自动再隐藏的等待秒数（播放器通行量级）。
    static let autoHideDelaySeconds: Double = 4

    static func shouldAutoHide(state: ShortDramaChromeState,
                               wantsToPlay: Bool,
                               isScrubbing: Bool,
                               isDraggingPage: Bool,
                               hasOverlay: Bool) -> Bool {
        state.isImmersive && state.isChromeVisible && wantsToPlay
            && !isScrubbing && !isDraggingPage && !hasOverlay
    }
}

/// 短剧 Feed 入口视图。
///
/// 全屏竖屏沉浸流（交互对标竖屏短剧主流做法，只借鉴信息架构）：
/// 推荐模式上下滑刷不同短剧；停留达阈值自动锁定当前剧集进入
/// 剧集模式，上下滑改为同剧上一集/下一集，播完自动下一集，
/// 底部徽标可退出回推荐。顶栏网格按钮进海报选片，点选某剧
/// 直接进其剧集模式。底部标题区明示第X集/共Y集，点按打开
/// 底部选集面板（分组区间/当前集高亮定位/已看标记）。
/// 单击暂停/继续、双击收藏（只加不减）、剧集信息浮层、静音、
/// 可拖进度、下一条/下一集预解析、切 Tab 暂停返回续播、
/// 横屏片完整装框不裁切（海报模糊底衬）。不跳影视海报详情页。
///
/// 右栏与底部通栏去重（2026-12-23 用户确认）：右栏不再放选集
/// 与分享，选集只保留底部通栏「观看完整短剧」入口；右栏保留
/// 收藏/详情/静音，并放全屏观看与沉浸模式两个入口。全屏观看
/// 经 onRequestFullscreen 回调交主线/线 C 做横屏播放，本视图
/// 不暂停 Feed（接线方负责复用会话或暂停/恢复，见回调注释）；
/// 沉浸模式隐藏顶栏+底部导航+Feed 操作层，点按画面唤回，
/// 播放中无操作自动再隐藏，暂停时不自动隐藏。
///
/// 供给由注入的 ShortDramaFeedProviding 决定；海报选片走线 A
/// 剧场页 ShortDramaPosterBrowseView（传 Feed 已召回条目零额外
/// 召回），信息入口走 ShortDramaInfoSheet，均不跳影视详情页。
struct ShortDramaView: View {
    @StateObject private var model: ShortDramaFeedModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var dragOffset: CGFloat = 0
    /// 整屏翻页动画进行中：防动画未完又起手势连跳两格。
    @State private var isPageTurning = false
    @State private var showEpisodePanel = false
    @State private var episodeGroupSelection: Int?
    @State private var showInfo = false
    @State private var showPosterPicker = false
    @State private var posterPickHandled = false
    @State private var heartBurst = false
    @State private var descriptionExpanded = false
    @State private var showImport = false
    @State private var showSourcePicker = false
    @State private var chrome = ShortDramaChromeState()
    @State private var isScrubbingProgress = false
    @State private var showImmersiveHint = false
    @State private var showFullscreen = false
    @State private var autoHideTask: Task<Void, Never>?
    @State private var immersiveHintTask: Task<Void, Never>?
    /// 预拉首帧对比验收（-MMShortPrefetchBench）状态文案；
    /// 正常启动恒 nil，不影响 Feed。
    @State private var benchStatus: String?

    /// 全屏观看入口回调（主线接线：线 C 横屏播放）。nil 时点按
    /// 全屏退化为进入沉浸模式。调用前本视图不暂停 Feed，接线方
    /// 负责复用会话或暂停/恢复，避免双路出声。
    private let onRequestFullscreen: ((ShortDramaFullscreenRequest) -> Void)?
    /// 操作层状态变化通知（主线可选接线：每次进入/唤回/自动
    /// 隐藏/退出沉浸都回调完整状态，外层可据 isTabBarHidden
    /// 驱动底栏——若内层 toolbar 显隐未覆盖 RootView 的
    /// mmShowTabBar 时走此路，二选一勿双挂；回调须幂等）。
    private let onImmersiveChromeChanged: ((ShortDramaChromeState) -> Void)?

    init(provider: ShortDramaFeedProviding = ShortDramaLiveProvider(),
         actions: ShortDramaActions = .live,
         onRequestFullscreen: ((ShortDramaFullscreenRequest) -> Void)? = nil,
         onImmersiveChromeChanged: ((ShortDramaChromeState) -> Void)? = nil) {
        _model = StateObject(wrappedValue: ShortDramaFeedModel(
            provider: provider, actions: actions))
        self.onRequestFullscreen = onRequestFullscreen
        self.onImmersiveChromeChanged = onImmersiveChromeChanged
    }

    /// 操作层有效可见性：空态/失败态顶栏与底栏永不被沉浸藏掉，
    /// 导入/重试入口不消失。
    private var isChromeVisible: Bool {
        chrome.isChromeVisible || model.feedState != .ready
    }

    private var isTabBarHidden: Bool {
        // 沉浸（操作层隐藏）与全屏观看都隐藏底部导航栏，
        // 退出恢复（2026-12-23 真机反馈）。
        (chrome.isTabBarHidden || showFullscreen)
            && model.feedState == .ready
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                if ShortDramaPrefetchBench.isEnabled {
                    // 验收基准：同一播放表面出画，状态文案叠加；
                    // 不拉真实供给，避免供给播放抢会话污染样本。
                    playerSurface(geo: geo)
                    VStack {
                        Spacer()
                        Text(benchStatus ?? "预拉首帧对比准备中…")
                            .font(.footnote)
                            .foregroundColor(.white)
                            .padding(10)
                            .background(Color.black.opacity(0.55),
                                        in: Capsule())
                            .padding(.bottom, 90)
                    }
                } else {
                    content(geo: geo)
                }
                // 空态/失败态也保留顶栏：海报选片与刷新入口不消失，
                // 外部选片页有供给时可从空态直接进某剧剧集模式。
                if model.feedState != .idle, model.feedState != .loading,
                   isChromeVisible {
                    topBar(geo: geo)
                        .transition(.opacity)
                }
                if let toast = model.toast {
                    toastView(toast, geo: geo)
                } else if showImmersiveHint {
                    toastView("沉浸模式 · 点按画面唤回操作栏", geo: geo)
                }
                if showEpisodePanel {
                    episodePanel(geo: geo)
                }
            }
        }
        .ignoresSafeArea()
        .modifier(ShortDramaImmersiveTabBarModifier(
            tabBarHidden: isTabBarHidden))
        .shortDramaFullscreenCover(model: model,
                                   isPresented: $showFullscreen)
        .preferredColorScheme(.dark)
        // 沉浸页字号上限与播放器一致取向：AX2 保标题/操作栏不挤爆画面，
        // VoiceOver 标签不受影响。
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .onAppear {
            if !ShortDramaPrefetchBench.isEnabled {
                model.startIfNeeded()
            }
            model.show(.tab)
        }
        .task {
            if ShortDramaPrefetchBench.isEnabled {
                _ = await ShortDramaPrefetchBench.run(
                    controller: model.player) { benchStatus = $0 }
                // 基准跑完恢复正常 Feed（最新版留短剧 Tab 打开）。
                model.startIfNeeded()
                return
            }
            // 验收序列（无 GUI 点击）：-MMShortAccept 自动切下一条
            // 并打开选集面板，正常启动无此参数不动作。
            let args = ProcessInfo.processInfo.arguments
            guard args.contains("-MMShortAccept")
                || args.contains("-MMShortAcceptLock")
                || args.contains("-MMShortAcceptSource")
                || args.contains("-MMShortAcceptMute")
                || args.contains("-MMShortAcceptPoster")
                || args.contains("-MMShortAcceptInfo")
                || args.contains("-MMShortAcceptExit")
                || args.contains("-MMShortAcceptFullscreen")
                || args.contains("-MMShortAcceptFullscreenNext") else { return }
            for _ in 0..<60 where model.feedState != .ready {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            if args.contains("-MMShortAcceptLock") {
                // 静默锁定验收：同 enterSeriesMode 入口进剧集
                // 模式，截图应见左上返回钮、无 chips、无 toast。
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                model.enterSeriesMode(trigger: .dwell)
                AppLogger.shared.log("SHORT", "accept locked series=\(model.isSeriesMode) exitBtn=\(model.showsSeriesExitButton) toast=\(model.toast ?? "nil")")
                return
            }
            if args.contains("-MMShortAcceptSource") {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                showSourcePicker = true
                AppLogger.shared.log("SHORT", "accept source picker opened sources=\(model.availableSources.count)")
                return
            }
            if args.contains("-MMShortAcceptMute") {
                // 静音探针：等首帧（最长 15 秒，供给失败自动
                // 跳条时也不无限等）后静音，日志记真实状态。
                for _ in 0..<15 where !model.player.hasFirstFrame {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                model.toggleMute()
                AppLogger.shared.log("SHORT", "accept mute muted=\(model.player.isMuted) kind=\(model.player.kind.rawValue)")
                return
            }
            if args.contains("-MMShortAcceptFullscreenNext") {
                // 竖屏全屏安全区验收：先滑下一条再进全屏。
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                model.handleSwipe(direction: 1)
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { showFullscreen = true }
                AppLogger.shared.log("SHORT", "accept fullscreen-next opened index=\(model.currentIndex)")
                return
            }
            if args.contains("-MMShortAcceptFullscreen") {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { showFullscreen = true }
                AppLogger.shared.log("SHORT", "accept fullscreen opened")
                return
            }
            if args.contains("-MMShortAcceptPoster") {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                openPosterPicker()
                AppLogger.shared.log("SHORT", "accept poster browse opened items=\(model.posterPickerItems.count)")
                return
            }
            if args.contains("-MMShortAcceptInfo") {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                model.loadEpisodePanelRefs()
                model.hide(.infoSheet)
                showInfo = true
                AppLogger.shared.log("SHORT", "accept info sheet opened")
                return
            }
            if args.contains("-MMShortAcceptExit") {
                // 停留锁定后退出剧集回推荐（等锁定最长 40 秒）。
                for _ in 0..<40 where !model.isSeriesMode {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                AppLogger.shared.log("SHORT", "accept series=\(model.isSeriesMode) episode=\((model.currentItem?.episodeIndex ?? 0) + 1)")
                // 锁定后上滑切下一集（与真实手势同入口），等首帧后退出。
                model.handleSwipe(direction: 1)
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                AppLogger.shared.log("SHORT", "accept after series swipe series=\(model.isSeriesMode) episode=\((model.currentItem?.episodeIndex ?? 0) + 1)")
                model.exitSeriesMode()
                AppLogger.shared.log("SHORT", "accept exited series=\(model.isSeriesMode) index=\(model.currentIndex)")
                return
            }
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            // 上滑一格：推荐模式切下一部，停留已锁定则切下一集，
            // 与真实手势语义一致，验收截图能看到集数同步更新。
            model.handleSwipe(direction: 1)
            AppLogger.shared.log("SHORT", "accept swiped index=\(model.currentIndex) episode=\((model.currentItem?.episodeIndex ?? 0) + 1) series=\(model.isSeriesMode)")
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            model.loadEpisodePanelRefs()
            showEpisodePanel = true
            AppLogger.shared.log("SHORT", "accept episode panel opened")
        }
        .onDisappear {
            // 离页（切 Tab 等）复位沉浸：底栏 token 由修饰符
            // onDisappear 清理，回来是常显操作层，不卡在无导航态。
            cancelAutoHide()
            immersiveHintTask?.cancel()
            showImmersiveHint = false
            exitImmersive()
            model.hide(.tab)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                // 只解除后台这一层：短剧 Tab 不在前台（如停在
                // 剧集页）时不续播，防串音。
                model.show(.scene)
                refreshAutoHideTimer()
            } else {
                cancelAutoHide()
                model.hide(.scene)
            }
        }
        .onChange(of: model.player.wantsToPlay) { _ in
            refreshAutoHideTimer()
        }
        .onChange(of: isScrubbingProgress) { _ in
            refreshAutoHideTimer()
        }
        .onChange(of: dragOffset) { _ in
            refreshAutoHideTimer()
        }
        .onChange(of: descriptionExpanded) { _ in
            refreshAutoHideTimer()
        }
        .onChange(of: model.itemError) { _ in
            refreshAutoHideTimer()
        }
        .onChange(of: chrome) { state in
            onImmersiveChromeChanged?(state)
        }
        .onChange(of: model.currentIndex) { _ in
            descriptionExpanded = false
        }
        .onChange(of: model.currentItem?.episodeIndex) { _ in
            descriptionExpanded = false
        }
        .sheet(isPresented: $showPosterPicker, onDismiss: {
            // 海报选片未选直接关闭：恢复打开前的播放；
            // 已选片则 enterSeriesFromPosterPick 已起播。
            if !posterPickHandled { model.show(.posterPicker) }
            posterPickHandled = false
        }) {
            posterPickerSheet
        }
        .sheet(isPresented: $showInfo, onDismiss: { model.show(.infoSheet) }) {
            infoSheet
        }
        .sheet(isPresented: $showSourcePicker) {
            sourcePickerSheet
        }
        .sheet(isPresented: $showImport, onDismiss: { model.refresh() }) {
            NavigationStack { SourceListView() }
                .environmentObject(AppStore.shared)
        }
    }

    // MARK: 状态分发

    @ViewBuilder
    private func content(geo: GeometryProxy) -> some View {
        switch model.feedState {
        case .idle, .loading:
            LoadingView(message: "正在为你挑短剧…")
        case .empty:
            EmptyStateView(
                title: "还没有短剧可刷",
                message: "导入带短剧的源之后，这里就能一集一集刷起来。",
                systemImage: "rectangle.stack.badge.play",
                actionTitle: "去导入源",
                action: {
                    exitImmersive()
                    model.actions.importSource?() ?? { showImport = true }()
                })
        case .failed(let message):
            EmptyStateView(
                title: "短剧加载失败",
                message: message,
                systemImage: "wifi.exclamationmark",
                actionTitle: "重试") {
                    model.refresh()
                }
        case .ready:
            pager(geo: geo)
        }
    }

    // MARK: 竖向分页（自定义手势，iOS 16 可用；一次手势最多切一格）
    //
    // 推荐模式邻页是上一部/下一部短剧海报；剧集模式邻页是同剧
    // 上一集/下一集占位（同海报底衬 + 集号），拖拽方向感与
    // 切集语义一致，不再露出别的剧误导用户。

    private func pager(geo: GeometryProxy) -> some View {
        ZStack {
            if model.isSeriesMode, let item = model.currentItem {
                episodeNeighborPage(item: item, episodeOffset: -1, geo: geo)
                    .offset(y: -geo.size.height + dragOffset)
                page(index: model.currentIndex, geo: geo)
                    .offset(y: dragOffset)
                episodeNeighborPage(item: item, episodeOffset: 1, geo: geo)
                    .offset(y: geo.size.height + dragOffset)
            } else {
                ForEach(visibleIndices, id: \.self) { index in
                    page(index: index, geo: geo)
                        .offset(y: CGFloat(index - model.currentIndex) * geo.size.height
                                + dragOffset)
                }
            }
        }
        .frame(width: geo.size.width, height: geo.size.height)
        .clipped()
        .ignoresSafeArea()
        .gesture(pageDragGesture(geo: geo))
    }

    private var visibleIndices: [Int] {
        [model.currentIndex - 1, model.currentIndex, model.currentIndex + 1]
            .filter { model.items.indices.contains($0) }
    }

    /// 剧集模式邻集占位页：首集上方/末集下方明示到头，
    /// 与松手后的提示文案一致，不假装还有一集。
    private func episodeNeighborPage(item: ShortDramaFeedItem,
                                     episodeOffset: Int,
                                     geo: GeometryProxy) -> some View {
        let target = item.episodeIndex + episodeOffset
        let label: String
        if target < 0 {
            label = "已是第一集"
        } else if let total = item.totalEpisodes, target >= total {
            label = "已是最新集"
        } else {
            label = "第 \(target + 1) 集"
        }
        return ZStack {
            backdrop(item: item)
            VStack(spacing: 8) {
                Spacer()
                Text(item.item.title)
                    .font(MMDesign.Typography.scaled(
                        size: 17, weight: .bold, relativeTo: .title3))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Text(label)
                    .font(MMDesign.Typography.scaled(
                        size: 15, weight: .semibold, relativeTo: .subheadline))
                    .foregroundColor(.white.opacity(0.85))
            }
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.bottom, max(geo.safeAreaInsets.bottom, 34) + 76)
        }
        .frame(width: geo.size.width, height: geo.size.height)
        .clipped()
    }

    private func pageDragGesture(geo: GeometryProxy) -> some Gesture {
        DragGesture(minimumDistance: 14)
            .onChanged { value in
                var offset = value.translation.height
                let atStart: Bool
                let atEnd: Bool
                if model.isSeriesMode, let item = model.currentItem {
                    atStart = item.episodeIndex == 0 && offset > 0
                    let atLatest = item.totalEpisodes.map {
                        item.episodeIndex + 1 >= $0
                    } ?? false
                    atEnd = atLatest && offset < 0
                } else {
                    atStart = model.currentIndex == 0 && offset > 0
                    atEnd = model.currentIndex == model.items.count - 1
                        && offset < 0
                }
                if atStart || atEnd { offset *= 0.35 }
                dragOffset = offset
            }
            .onEnded { value in
                let direction = ShortDramaFeedLogic.swipeDirection(
                    translationY: Double(value.translation.height),
                    predictedTranslationY: Double(
                        value.predictedEndTranslation.height),
                    pageHeight: Double(geo.size.height))
                let item = model.currentItem
                let completes = ShortDramaFeedLogic
                    .shouldCompletePageTurn(
                        direction: direction,
                        isSeriesMode: model.isSeriesMode,
                        currentIndex: model.currentIndex,
                        itemCount: model.items.count,
                        episodeIndex: item?.episodeIndex ?? 0,
                        totalEpisodes: item?.totalEpisodes)
                if completes, !isPageTurning {
                    // 整屏滑动翻页（红果式）：当前页滑走、邻页
                    // 滑入占满后才切条/切集，不在原地刷新；
                    // 剧集模式邻集占位页同口径滑入。
                    UIImpactFeedbackGenerator(style: .light)
                        .impactOccurred()
                    isPageTurning = true
                    let endOffset = CGFloat(ShortDramaFeedLogic
                        .pageTurnEndOffset(
                            direction: direction,
                            pageHeight: Double(geo.size.height)))
                    let duration = reduceMotion ? 0.12 : 0.28
                    withAnimation(.easeOut(duration: duration)) {
                        dragOffset = endOffset
                    }
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + duration) {
                        model.handleSwipe(direction: direction)
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) { dragOffset = 0 }
                        isPageTurning = false
                    }
                } else {
                    withAnimation(reduceMotion
                        ? .easeOut(duration: 0.18)
                        : .spring(response: 0.38,
                                  dampingFraction: 0.86)) {
                        dragOffset = 0
                    }
                    if direction != 0 {
                        UIImpactFeedbackGenerator(style: .light)
                            .impactOccurred()
                        model.handleSwipe(direction: direction)
                    }
                }
                refreshAutoHideTimer()
            }
    }

    // MARK: 单页

    @ViewBuilder
    private func page(index: Int, geo: GeometryProxy) -> some View {
        let item = model.items[index]
        let isCurrent = index == model.currentIndex
        ZStack {
            backdrop(item: item)
            if isCurrent {
                if !showFullscreen { playerSurface(geo: geo) }
                tapLayer
                centerOverlay
                if chrome.isChromeVisible {
                    bottomChrome(item: item, geo: geo)
                        .transition(.opacity)
                }
            } else {
                // 邻页只露海报与标题，拖拽时给方向感，不挂播放表面
                // （单会话双引擎，邻页绝不抢表面/带宽）。
                VStack {
                    Spacer()
                    Text(item.item.title)
                        .font(MMDesign.Typography.scaled(
                            size: 20, weight: .bold, relativeTo: .title3))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .padding(.horizontal, MMDesign.Space.page)
                        .padding(.bottom, max(geo.safeAreaInsets.bottom, 34) + 76)
                }
            }
        }
        .frame(width: geo.size.width, height: geo.size.height)
        .clipped()
    }

    private func backdrop(item: ShortDramaFeedItem) -> some View {
        ZStack {
            Color(hex: 0x111112)
            if let poster = item.item.posterURL, !poster.isEmpty {
                PosterView(urlString: poster, fillFrame: true,
                           cornerRadius: 0, maxPixel: 480)
                    .blur(radius: 36)
                    .opacity(0.72)
            }
            Color.black.opacity(0.22)
        }
        .ignoresSafeArea()
    }

    /// 播放表面按画幅装框：横屏片完整装进宽度（上下底衬），
    /// 竖屏片裁切可接受才铺满。表面尺寸即视频等比尺寸，
    /// 双引擎在框内等比呈现，不裁关键画面。
    private func playerSurface(geo: GeometryProxy) -> some View {
        let video = model.player.videoSize
        // 完整装框片放进顶栏与底部信息之间的可用区并偏上，
        // 不按整屏居中（顶部大片空白、底部遮画面，2026-12-23
        // 用户截图）；竖屏 fill 片仍铺满。
        let layout = ShortDramaFeedLogic.surfaceLayout(
            videoWidth: Double(video.width), videoHeight: Double(video.height),
            containerWidth: Double(geo.size.width),
            containerHeight: Double(geo.size.height),
            safeTop: Double(geo.safeAreaInsets.top),
            safeBottom: Double(geo.safeAreaInsets.bottom),
            chromeVisible: chrome.isChromeVisible)
        return Group {
            switch model.player.kind {
            case .avPlayer:
                ShortDramaAVSurface(player: model.player.session.avEngine.player)
            case .mpv:
                MPVRenderView(engine: model.player.session.mpvEngine)
            }
        }
        .frame(width: CGFloat(layout.width), height: CGFloat(layout.height))
        .position(x: geo.size.width / 2, y: CGFloat(layout.centerY))
        .frame(width: geo.size.width, height: geo.size.height)
        .clipped()
        // 表面必须常显：opacity=0 时 AVPlayerLayer 不置
        // isReadyForDisplay，引擎 hasFirstFrame 永不置位，
        // 画面与加载浮层一起卡死（2026-12-23 实测进度在走无画面）。
    }

    /// 单击暂停/继续 + 双击收藏。两个手势并存时单击会先触发两次
    /// （暂停→继续净零），双击再收藏，因此单击无延迟、双击不误停。
    /// 沉浸且操作层隐藏时单击只唤回操作层（幂等，双击收藏时
    /// 两次单击都只是唤回），不误停播放。
    private var tapLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                if model.doubleTapFavorite() {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    withAnimation(reduceMotion ? .easeOut(duration: 0.15)
                                               : .spring(response: 0.32,
                                                         dampingFraction: 0.6)) {
                        heartBurst = true
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                        withAnimation(.easeOut(duration: 0.25)) {
                            heartBurst = false
                        }
                    }
                }
            }
            .onTapGesture(count: 1) {
                switch chrome.tapAction() {
                case .revealChrome:
                    revealChrome()
                case .togglePlayback:
                    model.togglePlay()
                    refreshAutoHideTimer()
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.currentItem?.item.title ?? "短剧")
            .accessibilityHint(chrome.isImmersive && !chrome.isChromeVisible
                ? "沉浸模式，单击唤回操作栏，上下滑切换，双击收藏"
                : (model.isSeriesMode
                    ? "单击暂停或继续，上下滑切换剧集，双击收藏"
                    : "单击暂停或继续，上下滑切换短剧，双击收藏"))
            .accessibilityAction(named: model.isSeriesMode ? "下一集" : "下一条") {
                model.handleSwipe(direction: 1)
            }
            .accessibilityAction(named: model.isSeriesMode ? "上一集" : "上一条") {
                model.handleSwipe(direction: -1)
            }
            .accessibilityAction(named: chrome.isImmersive
                                 ? "退出沉浸模式" : "进入沉浸模式") {
                if chrome.isImmersive {
                    exitImmersive()
                } else {
                    enterImmersive()
                }
            }
            .accessibilityAction(named: "全屏观看") {
                if let item = model.currentItem {
                    requestFullscreen(item: item)
                }
            }
    }

    @ViewBuilder
    private var centerOverlay: some View {
        if let error = model.itemError {
            VStack(spacing: 14) {
                Image(systemName: "play.slash")
                    .font(MMDesign.Typography.scaled(size: 30, weight: .light,
                                                     relativeTo: .title))
                    .foregroundColor(.white.opacity(0.9))
                Text(error)
                    .font(MMDesign.Typography.scaled(size: 16, weight: .semibold,
                                                     relativeTo: .body))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button("重试") { model.retryCurrent() }
                        .font(MMDesign.Typography.scaled(
                            size: 15, weight: .semibold, relativeTo: .body))
                        .foregroundColor(.black)
                        .padding(.horizontal, 26)
                        .frame(minHeight: 48)
                        .background(.white, in: Capsule())
                        .contentShape(Capsule())
                    Button(model.isSeriesMode ? "跳过这一集" : "跳过这一条") { model.skipCurrent() }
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
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                Text("正在加载这一集…")
                    .font(MMDesign.Typography.scaled(size: 14, weight: .medium,
                                                     relativeTo: .footnote))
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
                .font(MMDesign.Typography.scaled(size: 30, weight: .semibold,
                                                 relativeTo: .title))
                .foregroundColor(.white)
                .frame(width: 76, height: 76)
                .mmGlass(radius: 38, dark: true)
                .allowsHitTesting(false)
                .accessibilityLabel("已暂停，点按继续")
        }
        if heartBurst {
            Image(systemName: "heart.fill")
                .font(.system(size: 88, weight: .semibold))
                .foregroundColor(.white)
                .shadow(color: .black.opacity(0.35), radius: 18, x: 0, y: 8)
                .scaleEffect(reduceMotion ? 1 : 1.08)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    // MARK: 底部信息 + 右侧操作栏 + 进度

    private func bottomChrome(item: ShortDramaFeedItem,
                              geo: GeometryProxy) -> some View {
        VStack(spacing: 6) {
            Spacer()
            HStack(alignment: .bottom, spacing: 10) {
                infoBlock(item: item)
                Spacer(minLength: 0)
                actionRail(item: item)
            }
            watchFullBar(item: item)
            ShortDramaProgressBar(
                timeline: model.player.timeline,
                hasError: model.itemError != nil,
                onSeek: { fraction in
                    model.seek(toFraction: fraction)
                    refreshAutoHideTimer()
                },
                onScrubbingChanged: { scrubbing in
                    isScrubbingProgress = scrubbing
                })
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.bottom, max(geo.safeAreaInsets.bottom, 28) + 60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func infoBlock(item: ShortDramaFeedItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            // 剧名带 ›：点开剧集信息（简介/选集/追剧）。
            // 锁定状态静默：无剧集模式 chips，左上返回钮示意。
            Button {
                openInfo()
            } label: {
                HStack(spacing: 4) {
                    Text(item.item.title)
                        .font(MMDesign.Typography.scaled(
                            size: 20, weight: .bold, relativeTo: .title3))
                        .tracking(-0.4)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .bold))
                    // 评分：只显示数据源真实评分，无数据不显示。
                    if let rating = ShortDramaFeedLogic
                        .ratingText(rating: item.item.rating) {
                        HStack(spacing: 2) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text(rating)
                                .font(MMDesign.Typography.scaled(
                                    size: 13, weight: .bold,
                                    relativeTo: .subheadline))
                                .monospacedDigit()
                        }
                        .foregroundColor(.white.opacity(0.92))
                        .accessibilityLabel("评分 \(rating)")
                    }
                }
                .foregroundColor(.white)
                .shadow(color: .black.opacity(0.55), radius: 6, x: 0, y: 2)
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(MMPressStyle())
            .accessibilityLabel("\(item.item.title)，打开剧集信息")
            // 第X集 | 单集标题（单集标题与集号重复时不重复显示）。
            Text(episodeLine(item: item))
                .font(MMDesign.Typography.scaled(
                    size: 12, weight: .semibold, relativeTo: .footnote))
                .foregroundColor(.white.opacity(0.92))
                .lineLimit(1)
                .shadow(color: .black.opacity(0.5), radius: 4, x: 0, y: 1)
            let meta = [item.source.name, item.item.year,
                        item.item.typeName, item.item.remarks]
                .compactMap { value -> String? in
                    guard let value, !value.isEmpty else { return nil }
                    return value
                }
                .joined(separator: " · ")
            if !meta.isEmpty {
                Text(meta)
                    .font(MMDesign.Typography.caption)
                    .foregroundColor(.white.opacity(0.66))
                    .lineLimit(1)
            }
            if let description = item.item.displayDescription, !description.isEmpty {
                Button {
                    withAnimation(.easeOut(duration: 0.2)) {
                        descriptionExpanded.toggle()
                    }
                } label: {
                    HStack(alignment: .top, spacing: 4) {
                        Text(description)
                            .font(MMDesign.Typography.scaled(
                                size: 12, relativeTo: .footnote))
                            .foregroundColor(.white.opacity(0.78))
                            .lineLimit(descriptionExpanded ? 6 : 1)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(descriptionExpanded ? "收起" : "展开")
                            .font(MMDesign.Typography.scaled(
                                size: 12, weight: .semibold,
                                relativeTo: .caption))
                            .foregroundColor(.white.opacity(0.9))
                    }
                    .frame(minHeight: 44, alignment: .topLeading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(descriptionExpanded ? "收起简介" : "展开简介")
            }
        }
        .frame(maxWidth: 292, alignment: .leading)
    }

    private func episodeLine(item: ShortDramaFeedItem) -> String {
        let base = "第 \(item.episodeIndex + 1) 集"
        guard let title = item.episode?.title
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !title.isEmpty,
            title != base,
            title != "第\(item.episodeIndex + 1)集"
        else { return base }
        return "\(base) | \(title)"
    }

    /// 最下方通栏入口：观看完整短剧 · 全Y集（总数未知不编造）。
    /// 两段点按（2026-12-23 真机反馈）：未锁定时首点只静默
    /// 进入剧集模式（左上返回钮出现），已锁定时再点才开选集。
    private func watchFullBar(item: ShortDramaFeedItem) -> some View {
        Button {
            switch ShortDramaFeedLogic.watchFullBarAction(
                isSeriesMode: model.isSeriesMode) {
            case .enterSeriesMode:
                model.enterSeriesMode(trigger: .manualSelection)
            case .openEpisodePanel:
                openEpisodePanel()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "play.rectangle.on.rectangle")
                    .font(.system(size: 13, weight: .semibold))
                Text(item.totalEpisodes.map {
                    "观看完整短剧 · 全 \($0) 集"
                } ?? "观看完整短剧 · 选集")
                    .font(MMDesign.Typography.scaled(
                        size: 13, weight: .semibold, relativeTo: .subheadline))
                Spacer(minLength: 0)
                Text(model.isSeriesMode ? "选集" : "进入剧集")
                    .font(MMDesign.Typography.scaled(
                        size: 12, weight: .semibold, relativeTo: .caption))
                    .foregroundColor(.white.opacity(0.75))
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white.opacity(0.75))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44)
            .mmGlass(radius: 22, dark: true)
            .contentShape(Capsule())
        }
        .buttonStyle(MMPressStyle())
        .accessibilityLabel(item.totalEpisodes.map {
            model.isSeriesMode
                ? "观看完整短剧，全 \($0) 集，打开选集"
                : "观看完整短剧，全 \($0) 集，进入剧集模式"
        } ?? (model.isSeriesMode
            ? "观看完整短剧，打开选集"
            : "观看完整短剧，进入剧集模式"))
    }

    private func openEpisodePanel() {
        // 选集面板是操作层形态：打开即退出沉浸，底栏/顶栏恢复，
        // 面板底部留白口径与常显态一致。
        exitImmersive()
        episodeGroupSelection = nil
        model.loadEpisodePanelRefs()
        withAnimation(reduceMotion ? .easeOut(duration: 0.18)
                                   : .spring(response: 0.36,
                                             dampingFraction: 0.88)) {
            showEpisodePanel = true
        }
    }

    // MARK: 沉浸模式 / 全屏入口

    private func enterImmersive() {
        cancelAutoHide()
        withAnimation(reduceMotion ? .easeOut(duration: 0.18)
                                   : .easeInOut(duration: 0.25)) {
            chrome.enterImmersive()
        }
        withAnimation(.easeOut(duration: 0.2)) {
            showImmersiveHint = true
        }
        immersiveHintTask?.cancel()
        immersiveHintTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                showImmersiveHint = false
            }
        }
    }

    private func exitImmersive() {
        guard chrome.isImmersive else { return }
        cancelAutoHide()
        withAnimation(reduceMotion ? .easeOut(duration: 0.18)
                                   : .easeInOut(duration: 0.25)) {
            chrome.exitImmersive()
        }
    }

    private func revealChrome() {
        withAnimation(reduceMotion ? .easeOut(duration: 0.18)
                                   : .easeInOut(duration: 0.25)) {
            chrome.revealChrome()
        }
        refreshAutoHideTimer()
    }

    private var hasChromeOverlay: Bool {
        showEpisodePanel || showInfo || showPosterPicker || showImport
            || descriptionExpanded || model.itemError != nil
    }

    /// 按当前条件重排自动隐藏计时：条件不满足即取消（暂停/拖拽/
    /// 浮层期间不隐藏），满足则从现在起算完整等待时长。
    private func refreshAutoHideTimer() {
        cancelAutoHide()
        guard ShortDramaImmersivePolicy.shouldAutoHide(
            state: chrome, wantsToPlay: model.player.wantsToPlay,
            isScrubbing: isScrubbingProgress,
            isDraggingPage: dragOffset != 0,
            hasOverlay: hasChromeOverlay) else { return }
        autoHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(
                ShortDramaImmersivePolicy.autoHideDelaySeconds
                    * 1_000_000_000))
            guard !Task.isCancelled else { return }
            // 到期复核条件：等待期间暂停/打开浮层等变化即使漏了
            // 取消信号，也不在操作中途抽走控件。
            var next = chrome
            next.autoHideChromeIfAllowed(
                wantsToPlay: model.player.wantsToPlay,
                isScrubbing: isScrubbingProgress,
                isDraggingPage: dragOffset != 0,
                hasOverlay: hasChromeOverlay)
            withAnimation(reduceMotion ? .easeOut(duration: 0.18)
                                       : .easeInOut(duration: 0.25)) {
                chrome = next
            }
        }
    }

    private func cancelAutoHide() {
        autoHideTask?.cancel()
        autoHideTask = nil
    }

    private func requestFullscreen(item: ShortDramaFeedItem) {
        switch ShortDramaFullscreenEntryPolicy.action(
            hasHandler: onRequestFullscreen != nil) {
        case .requestLandscape, .enterImmersiveFallback:
            // 横屏全屏与 Feed 共用同一会话（线 C cover），进退不
            // load/不 seek/不暂停；回调仅作外部通知。
            onRequestFullscreen?(ShortDramaFullscreenRequest(
                item: item,
                positionSeconds: model.player.timeline.currentTime,
                isSeriesMode: model.isSeriesMode))
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { showFullscreen = true }
        }
    }

    private func openInfo() {
        exitImmersive()
        model.loadEpisodePanelRefs()
        model.hide(.infoSheet)
        showInfo = true
    }

    /// 右侧竖排操作栏：收藏/详情/静音/全屏/沉浸（选集只留底部
    /// 通栏、分享已移除，与底部入口去重）。按纯逻辑清单渲染，
    /// 无评论/点赞数据，不显示任何伪造数字。
    private func actionRail(item: ShortDramaFeedItem) -> some View {
        VStack(spacing: 5) {
            ForEach(ShortDramaImmersivePolicy.railActions, id: \.self) {
                action in
                railButton(for: action, item: item)
            }
        }
    }

    @ViewBuilder
    private func railButton(for action: ShortDramaRailAction,
                            item: ShortDramaFeedItem) -> some View {
        switch action {
        case .favorite:
            railButton(
                icon: model.isFavoriteCurrent ? "heart.fill" : "heart",
                label: model.isFavoriteCurrent ? "追剧中" : "收藏",
                hint: model.isFavoriteCurrent ? "取消追剧收藏" : "加入追剧收藏") {
                    model.toggleFavorite()
                    refreshAutoHideTimer()
                }
        case .detail:
            railButton(icon: "info.circle", label: "详情",
                       hint: "打开剧集信息") {
                openInfo()
            }
        case .mute:
            railButton(
                icon: model.player.isMuted ? "speaker.slash.fill"
                                           : "speaker.wave.2.fill",
                label: model.player.isMuted ? "已静音" : "静音",
                hint: model.player.isMuted ? "恢复声音" : "静音播放") {
                    model.toggleMute()
                    refreshAutoHideTimer()
                }
        case .fullscreen:
            railButton(icon: "arrow.up.left.and.arrow.down.right",
                       label: "全屏",
                       hint: "横屏全屏观看这一集") {
                requestFullscreen(item: item)
            }
        case .immersive:
            railButton(
                icon: chrome.isImmersive ? "eye.fill" : "eye.slash",
                label: chrome.isImmersive ? "退出沉浸" : "沉浸",
                hint: chrome.isImmersive
                    ? "退出沉浸模式，恢复顶栏与底部导航"
                    : "进入沉浸模式，隐藏顶栏与底部导航") {
                    if chrome.isImmersive {
                        exitImmersive()
                    } else {
                        enterImmersive()
                    }
                }
        }
    }

    private func railButton(icon: String, label: String, hint: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(MMDesign.Typography.scaled(size: 15, weight: .medium,
                                                     relativeTo: .body))
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .mmGlass(radius: 18, dark: true)
                Text(label)
                    .font(MMDesign.Typography.scaled(size: 10, weight: .medium,
                                                     relativeTo: .caption))
                    .foregroundColor(.white.opacity(0.92))
                    .shadow(color: .black.opacity(0.55), radius: 4, x: 0, y: 1)
            }
            .frame(minWidth: 48, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(MMPressStyle())
        .accessibilityLabel(label)
        .accessibilityHint(hint)
    }

    // MARK: 顶栏 / 提示

    /// 顶部频道横排：左上按钮（未锁定切源/剧集模式返回，
    /// 同位置同风格）+ 推荐/追剧/供给真实题材频道（无供给
    /// 不预置冒充）+ 剧场选片 + 刷新。第二行来源名下拉已
    /// 去掉（与左上切源重复），右上角不放返回钮。
    private func topBar(geo: GeometryProxy) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 6) {
                // 左上按钮（2026-12-23 21:50 用户澄清）：
                // 未锁定是切源钮（原放大镜与剧场都弹海报
                // 重叠后改）；剧集模式等同加载新页面，左上
                // 换成返回钮，点它退出回上下滑换剧、当前集
                // 继续播。两者同位置同风格，热区 44pt。
                Button {
                    switch ShortDramaFeedLogic.topBarLeadingAction(
                        isSeriesMode: model.isSeriesMode) {
                    case .sourcePicker:
                        showSourcePicker = true
                    case .exitSeriesMode:
                        model.exitSeriesMode()
                        refreshAutoHideTimer()
                    }
                } label: {
                    Image(systemName: model.showsSeriesExitButton
                          ? "chevron.left"
                          : "antenna.radiowaves.left.and.right")
                        .font(MMDesign.Typography.scaled(
                            size: model.showsSeriesExitButton ? 14 : 15,
                            weight: .semibold, relativeTo: .body))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .mmGlass(radius: 18, dark: true)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(MMPressStyle())
                .accessibilityLabel(model.showsSeriesExitButton
                                    ? "退出剧集模式，回推荐"
                                    : "切换短剧来源")
                .animation(reduceMotion ? .easeOut(duration: 0.15)
                                        : .spring(response: 0.32,
                                                  dampingFraction: 0.85),
                           value: model.showsSeriesExitButton)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 15) {
                        channelButton(
                            title: "推荐",
                            value: ShortDramaPosterBrowseLogic.channelAll)
                        channelButton(
                            title: "追剧",
                            value: ShortDramaPosterBrowseLogic
                                .channelFavorites)
                        ForEach(model.availableChannels, id: \.self) { name in
                            channelButton(title: name, value: name)
                        }
                    }
                    .padding(.horizontal, 2)
                }
                Button {
                    openPosterPicker()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "square.grid.2x2")
                            .font(MMDesign.Typography.scaled(
                                size: 13, weight: .semibold, relativeTo: .body))
                        Text("剧场")
                            .font(MMDesign.Typography.scaled(
                                size: 12, weight: .semibold,
                                relativeTo: .footnote))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 36)
                    .mmGlass(radius: 18, dark: true)
                    .frame(minHeight: 44)
                    .contentShape(Capsule())
                }
                .buttonStyle(MMPressStyle())
                .accessibilityLabel("海报选片剧场")
                Button {
                    model.refresh()
                    refreshAutoHideTimer()
                } label: {
                    if model.isRefreshing {
                        ProgressView().tint(.white)
                            .frame(width: 36, height: 36)
                            .mmGlass(radius: 18, dark: true)
                            .frame(width: 44, height: 44)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(MMDesign.Typography.scaled(
                                size: 14, weight: .semibold, relativeTo: .body))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 36)
                            .mmGlass(radius: 18, dark: true)
                            .frame(width: 44, height: 44)
                    }
                }
                .buttonStyle(MMPressStyle())
                .accessibilityLabel("刷新短剧")
            }
        // 刷新文字说明：右上刷新钮刷新中只剩转圈（复按：剧集
        // 模式刷新无说明），顶栏下补「正在刷新…」玻璃胶囊，
        // 与首页刷新浮层同口径，不拦点按。
        if model.isRefreshing {
            HStack(spacing: 7) {
                ProgressView().tint(.white).scaleEffect(0.8)
                    .accessibilityHidden(true)
                Text("正在刷新…")
                    .font(MMDesign.Typography.scaled(
                        size: 12, weight: .semibold, relativeTo: .footnote))
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 34)
            .mmGlass(radius: 17, dark: true)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 8)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("正在刷新短剧")
            .transition(.opacity)
        }
            Spacer()
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, max(geo.safeAreaInsets.top, 50) + 2)
    }

    /// 切源选择页：全部/只看插件源/逐源，复用来源筛选逻辑，
    /// 当前筛选打勾；选完关页回 Feed。
    private var sourcePickerSheet: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 10) {
                    sourcePickerRow(title: "全部来源",
                                    selected: model.sourceFilter == .all) {
                        model.applySourceFilter(.all)
                    }
                    sourcePickerRow(title: "只看插件源",
                                    selected: model.sourceFilter
                                        == .pluginOnly) {
                        model.applySourceFilter(.pluginOnly)
                    }
                    ForEach(model.availableSources, id: \.id) { source in
                        sourcePickerRow(
                            title: source.name,
                            selected: model.sourceFilter
                                == .source(source.id)) {
                            model.applySourceFilter(.source(source.id))
                        }
                    }
                }
                .padding(.horizontal, MMDesign.Space.page)
                .padding(.vertical, 16)
            }
            .mmPageBackground()
            .navigationTitle("切换来源")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func sourcePickerRow(title: String, selected: Bool,
                                 action: @escaping () -> Void)
        -> some View {
        Button {
            action()
            showSourcePicker = false
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(MMDesign.textSecondary)
                Text(title)
                    .font(.subheadline.weight(selected ? .bold : .medium))
                    .foregroundColor(MMDesign.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(MMDesign.textPrimary)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .mmCard()
            .contentShape(RoundedRectangle(
                cornerRadius: MMDesign.Radius.card, style: .continuous))
        }
        .buttonStyle(MMPressStyle())
        .accessibilityLabel("\(title)\(selected ? "，当前来源" : "")")
    }

    private func channelButton(title: String, value: String) -> some View {
        let selected = model.channel == value
        return Button {
            model.applyChannel(value)
            refreshAutoHideTimer()
        } label: {
            VStack(spacing: 4) {
                Text(title)
                    .font(MMDesign.Typography.scaled(
                        size: selected ? 16 : 14,
                        weight: selected ? .bold : .medium,
                        relativeTo: .headline))
                    .foregroundColor(.white.opacity(selected ? 1 : 0.65))
                    .shadow(color: .black.opacity(0.5),
                            radius: 5, x: 0, y: 1)
                Capsule()
                    .fill(Color.white.opacity(selected ? 1 : 0))
                    .frame(width: 18, height: 2.5)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(MMPressStyle())
        .accessibilityLabel("频道 \(title)\(selected ? "，当前" : "")")
    }

    private func openPosterPicker() {
        exitImmersive()
        posterPickHandled = false
        model.hide(.posterPicker)
        showPosterPicker = true
    }

    /// 海报选片剧场页（线 A）：传 Feed 已召回条目零额外召回；
    /// 点海报进剧集模式，信息页选集直达该集，关闭未选恢复播放
    /// （onDismiss 处理）。
    private var posterPickerSheet: some View {
        ShortDramaPosterBrowseView(
            items: model.posterPickerItems,
            onSelect: { picked in
                posterPickHandled = true
                showPosterPicker = false
                model.enterSeriesFromPosterPick(picked)
            },
            onSelectEpisode: { picked, episodeIndex in
                posterPickHandled = true
                showPosterPicker = false
                model.enterSeriesFromPosterPick(
                    picked, episodeIndex: episodeIndex)
            },
            onClose: { showPosterPicker = false })
    }

    // MARK: 剧集信息（线 A ShortDramaInfoSheet，不跳影视详情页）

    @ViewBuilder
    private var infoSheet: some View {
        if let item = model.currentItem {
            ShortDramaInfoSheet(
                feedItem: item,
                episodes: model.episodePanelRefs.map(\.episode),
                watchedThroughIndex: ShortDramaFormPolicy
                    .watchedEpisodeIndex(
                        episodeTitle: AppStore.shared.historyRecord(
                            itemId: item.item.id,
                            sourceId: item.source.id)?.episodeTitle),
                isFavorite: model.isFavoriteCurrent,
                onPlay: {
                    showInfo = false
                    model.show(.infoSheet)
                },
                onSelectEpisode: { index in
                    showInfo = false
                    model.show(.infoSheet)
                    model.selectEpisodeIndex(index)
                },
                onToggleFavorite: {
                    model.toggleFavorite()
                    return model.isFavoriteCurrent
                })
        }
    }

    private func toastView(_ message: String, geo: GeometryProxy) -> some View {
        VStack {
            Text(message)
                .font(MMDesign.Typography.scaled(size: 14, weight: .medium,
                                                 relativeTo: .footnote))
                .foregroundColor(.white)
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .mmGlass(radius: 22, dark: true)
                .padding(.top, max(geo.safeAreaInsets.top, 54) + 58)
            Spacer()
        }
        .transition(.opacity)
        .accessibilityLabel(message)
    }

    // MARK: 底部选集面板（集数网格 / 分组区间 / 当前集定位 / 已看标记）
    //
    // 播放器本体的右选集抽屉不动；短剧选集按竖屏短剧主流形态
    // 从底部弹出：标题区明示第X集/共Y集，集数多时先选
    // 1-30 / 31-60 分组区间，打开即定位当前集所在组并滚动到
    // 当前集，当前集高亮、本会话已看集打标记。

    private func episodePanel(geo: GeometryProxy) -> some View {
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
        return ZStack(alignment: .bottom) {
            Color.black.opacity(0.38)
                .ignoresSafeArea()
                .onTapGesture { closeEpisodePanel() }
            VStack(alignment: .leading, spacing: 0) {
                Capsule()
                    .fill(Color.white.opacity(0.35))
                    .frame(width: 42, height: 5)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.currentItem?.item.title ?? "选集")
                            .font(MMDesign.Typography.scaled(
                                size: 18, weight: .bold, relativeTo: .headline))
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
                    Button { closeEpisodePanel() } label: {
                        Image(systemName: "xmark")
                            .font(MMDesign.Typography.scaled(
                                size: 14, weight: .bold, relativeTo: .footnote))
                            .foregroundColor(.white)
                            .frame(width: 44, height: 44)
                            .mmGlass(radius: 22, dark: true)
                            .contentShape(Circle())
                    }
                    .buttonStyle(MMPressStyle())
                    .accessibilityLabel("关闭选集")
                }
                .padding(.horizontal, 18)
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
                                        .foregroundColor(index == selectedGroup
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
                        .padding(.horizontal, 18)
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
                    episodeGrid(groups: groups, selectedGroup: selectedGroup,
                                currentEpisode: currentEpisode)
                }
            }
            .frame(height: geo.size.height * 0.64)
            .mmGlass(radius: 28, dark: true)
            .padding(.horizontal, 10)
            .padding(.bottom, max(geo.safeAreaInsets.bottom, 34) + 54)
            .transition(.move(edge: .bottom).combined(with: .opacity))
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
                                   count: 5),
                    spacing: 10) {
                    ForEach(refs) { ref in
                        episodeCell(ref)
                            .id(ref.index)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 20)
            }
            .onAppear {
                // 打开定位当前集（所在组已预选，这里滚动居中）。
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
            model.selectEpisode(ref)
            closeEpisodePanel()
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

    private func closeEpisodePanel() {
        withAnimation(reduceMotion ? .easeOut(duration: 0.18)
                                   : .spring(response: 0.36,
                                             dampingFraction: 0.88)) {
            showEpisodePanel = false
        }
    }
}

// MARK: - 沉浸模式底部导航显隐
//
// 与 DesignSystem 的 mmShowTabBar/mmHideTabBar 同口径：iOS 26
// 官方 TabBar 走 toolbar 显隐偏好（本修饰符在 ShortDramaView
// 内层声明，覆盖 RootView Tab 层的 mmShowTabBar；若主线验收
// 发现内层声明未覆盖，改走 onImmersiveChromeChanged 外层接线，二选
// 一勿双挂）；iOS 16–25 自绘 dock 走 legacyDockState token，
// 隐藏时 hide、恢复/离页时 show，token 幂等防泄漏。非沉浸时
// 声明与 mmShowTabBar 一致（legacy 常隐系统栏防双层底栏）。

private struct ShortDramaImmersiveTabBarModifier: ViewModifier {
    let tabBarHidden: Bool
    @Environment(\.legacyDockState) private var dockState
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content
            .toolbar(tabBarHidden || dockState != nil ? .hidden : .visible,
                     for: .tabBar)
            .onAppear {
                if tabBarHidden { dockState?.hide(token) }
            }
            .onChange(of: tabBarHidden) { hidden in
                if hidden {
                    dockState?.hide(token)
                } else {
                    dockState?.show(token)
                }
            }
            .onDisappear { dockState?.show(token) }
    }
}

// MARK: - 进度条（叶节点订阅时间轴，不触发整页重绘）

private struct ShortDramaProgressBar: View {
    @ObservedObject var timeline: PlaybackTimeline
    /// 失败态不展示假进度（S4）；显隐在本叶节点判定，
    /// 随 timeline 时长到达自动出现。
    let hasError: Bool
    let onSeek: (Double) -> Void
    /// 拖进度期间通知父层暂停沉浸自动隐藏，不在拖拽中途抽走控件。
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
                    ShortDramaFeedLogic.seekSeconds(fraction: $0,
                                                    duration: timeline.duration)
                } ?? timeline.currentTime))
                .font(MMDesign.Typography.scaled(size: 11, weight: .medium,
                                                 relativeTo: .caption))
                .monospacedDigit()
                .foregroundColor(.white.opacity(0.85))
            GeometryReader { barGeo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.28))
                        .frame(height: 2.5)
                    Capsule().fill(Color.white)
                        .frame(width: max(barGeo.size.width * CGFloat(fraction), 0),
                               height: 2.5)
                    Circle().fill(Color.white)
                        .frame(width: 8, height: 8)
                        .offset(x: max(barGeo.size.width * CGFloat(fraction) - 4, 0))
                        .shadow(color: .black.opacity(0.35), radius: 4, x: 0, y: 1)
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
                                Double(value.location.x / barGeo.size.width), 0), 1)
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
                .font(MMDesign.Typography.scaled(size: 11, weight: .medium,
                                                 relativeTo: .caption))
                .monospacedDigit()
                .foregroundColor(.white.opacity(0.85))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue(
            "\(ShortDramaFeedLogic.timeLabel(timeline.currentTime))，共 \(ShortDramaFeedLogic.timeLabel(timeline.duration))")
        }
    }
}

// MARK: - AV 表面（框内等比，不裁切）

private struct ShortDramaAVSurface: UIViewRepresentable {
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

#if DEBUG
struct ShortDramaView_Previews: PreviewProvider {
    static var previews: some View {
        ShortDramaView(
            provider: ShortDramaPreviewProvider(),
            actions: ShortDramaActions(
                isFavorite: { _ in false },
                toggleFavorite: { _ in true },
                openPosterPicker: nil,
                importSource: {},
                recordProgress: { _, _, _ in }))
    }
}
#endif
