import SwiftUI
import UIKit

/// 根视图：五 Tab（首页/短剧/搜索/收藏/我的，下载已迁入「我的」）
/// + 自绘悬浮毛玻璃 dock（还原安卓版 MobileRootShell 的
/// dockSurface/dockStroke 观感），隐藏系统 TabBar。
/// 各 Tab 内部自带 NavigationStack，互不干扰导航状态。
/// Tab 顺序/文案/图标与旧索引映射的单一事实源在 MMRootTab（RootTab.swift）。
struct RootView: View {
    /// 仅订阅根壳低频状态，不再直接订阅整个 AppStore（播放进度/下载/收藏变动零触发 RootView.body 重算）。
    /// 因此下载活跃数角标放在「我的」页入口而非 Tab 上（见 ProfileView），
    /// 避免为角标订阅 downloads 让下载进度 tick 重算根视图树。
    @ObservedObject private var shell = AppStore.shared.shell
    /// 截图验证直达：-MMTab <0-4> 新索引 / -MMTabLegacy <0-4> 旧索引
    /// （旧 3=下载 → 我的 + push 下载页），正常启动无影响。
    private static let launchRoute = MMRootTabRouting.launchRoute(
        arguments: ProcessInfo.processInfo.arguments)
    @State private var selection: Int = launchRoute?.tab.rawValue ?? MMRootTab.home.rawValue
    /// 再点首页 Tab 信号：已在首页又点首页时递增，首页
    /// 据此收起筛选面板。官方 TabBar 与自绘 dock 共用
    /// tabSelection 绑定，两条路径口径一致。
    @State private var homeReselectSignal = 0

    private var tabSelection: Binding<Int> {
        Binding(
            get: { selection },
            set: { newValue in
                if MMRootTabRouting.isHomeReselect(
                    current: selection, newValue: newValue) {
                    homeReselectSignal += 1
                }
                selection = newValue
            })
    }
    /// 「我的」导航路径：旧下载深链在此预推 .downloads，
    /// 与手动点「我的-下载」同一路径；切 Tab 不重置（与各 Tab 导航状态一致）。
    @State private var profilePath: [MMProfileRoute] =
        launchRoute?.profileRoute.map { [$0] } ?? []
    @State private var onboardingDismissed = false
    /// 供首页「历史观看 · 全部」直达收藏 Tab 的历史分段。
    @State private var favoritesSegment = 0
    /// iOS 16–25 悬浮 dock 显隐状态（二级 Push 页自动隐藏）。
    @StateObject private var legacyDock = LegacyDockState()
    /// 系统无障碍开关变化时递增，驱动直接读 UIAccessibility 的材质刷新。
    @State private var accessibilityRevision = 0

    private static let hasTabArg: Bool = MMRootTabRouting.hasTabArgument(
        arguments: ProcessInfo.processInfo.arguments)

    /// 首次启动且无源时展示引导；已有源的老用户不打扰。
    private var showOnboarding: Bool {
        if Self.hasTabArg { return false }
        return ScreenshotMode.requested == nil && !onboardingDismissed && shell.needsOnboarding
    }

    var body: some View {
        Group {
            if let mode = ScreenshotMode.requested {
                // 截图验证直达根视图（cover 呈现会下沉/与引导 cover 竞争）。
                ScreenshotModeView(mode: mode).environmentObject(AppStore.shared)
            } else if showOnboarding {
                // 首次启动直接渲染引导页，不再在底层同步构建 TabView + HomeView 双套视图树。
                OnboardingView { onboardingDismissed = true }
                    .environmentObject(AppStore.shared)
            } else if #available(iOS 26.0, *) {
                officialTabView
                    .environment(\.mmOpenHistory, openHistoryTab)
            } else {
                legacyTabView
                    .environment(\.legacyDockState, legacyDock)
                    .environment(\.mmOpenHistory, openHistoryTab)
            }
        }
        .background(MMDesign.bgCanvas.ignoresSafeArea())
        .environment(\.mmAccessibilityRevision, accessibilityRevision)
        .onReceive(NotificationCenter.default.publisher(
            for: UIAccessibility.reduceTransparencyStatusDidChangeNotification)) { _ in
            accessibilityRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIAccessibility.reduceMotionStatusDidChangeNotification)) { _ in
            accessibilityRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIAccessibility.darkerSystemColorsStatusDidChangeNotification)) { _ in
            accessibilityRevision += 1
        }
    }

    private func openHistoryTab() {
        favoritesSegment = 1
        withMMAnimation(MMDesign.Motion.spring) {
            // 收藏 Tab 新索引 3（旧 2）；走枚举防再次硬编码漂移。
            selection = MMRootTab.favorites.rawValue
        }
    }

    /// iOS 26+ 官方 Liquid Glass TabBar：系统悬浮玻璃胶囊、选中透镜
    /// 折射、手指滑动时胶囊放大扭曲（色散）均为系统渲染，自绘无法
    /// 复刻。只需标准 TabView + Tab API（iOS 18+），用 Xcode 26+ SDK
    /// 编译即自动采用新设计；tabBarMinimizeBehavior(.never) 保持
    /// Muse 式常驻不收缩。图标-only 标签对齐 Muse。
    @available(iOS 26.0, *)
    private var officialTabView: some View {
        TabView(selection: tabSelection) {
            Tab(value: MMRootTab.home.rawValue) {
                HomeView(reselectSignal: homeReselectSignal)
            } label: {
                officialTabLabel(.home)
            }
            // 短剧 Feed 无导航栈根页可挂恢复修饰符（其文件归线 B），
            // 在此 Tab 层挂 mmShowTabBar：Feed 以 fullScreenCover 打开
            // 详情，cover 内详情的 tabBar hidden 偏好会漏到下层
            // TabView，收起后靠 Feed 重新 onAppear 声明 visible 自愈。
            // 其余四 Tab 的恢复挂在各自导航栈根内容内（栈顶二级页的
            // hidden 才能正确覆盖根页 visible），不在 Tab 层重复声明。
            Tab(value: MMRootTab.shortDrama.rawValue) {
                ShortDramaView().mmShowTabBar()
            } label: {
                officialTabLabel(.shortDrama)
            }
            Tab(value: MMRootTab.search.rawValue) { SearchView() } label: {
                officialTabLabel(.search)
            }
            Tab(value: MMRootTab.favorites.rawValue) {
                FavoritesView(externalSegment: $favoritesSegment)
            } label: {
                officialTabLabel(.favorites)
            }
            Tab(value: MMRootTab.profile.rawValue) {
                ProfileView(externalPath: $profilePath)
            } label: {
                officialTabLabel(.profile)
            }
        }
        .tint(MMDesign.textPrimary)
        .tabBarMinimizeBehavior(.never)
    }

    /// 官方 TabBar 图标-only 标签：图标/文案取自 MMRootTab 单一事实源，
    /// VoiceOver 读 Tab 名 + 选中态（与 legacy dock 同口径）。
    private func officialTabLabel(_ tab: MMRootTab) -> some View {
        Image(systemName: tab.selectedIcon)
            .accessibilityLabel(tab.title)
            .accessibilityValue(selection == tab.rawValue ? "已选中" : "")
    }

    /// iOS 16–25 回退：系统 TabView 隐藏 TabBar + 自绘玻璃 dock。
    private var legacyTabView: some View {
        TabView(selection: tabSelection) {
            tabPage(MMRootTab.home.rawValue) {
                HomeView(reselectSignal: homeReselectSignal)
            }
            // 同官方路径：短剧 Feed 的 dock 自愈挂 Tab 层（cover 详情
            // 漏发的 onDisappear 会泄漏 dock token，Feed 重新出现时清空）。
            tabPage(MMRootTab.shortDrama.rawValue) { ShortDramaView().mmShowTabBar() }
            tabPage(MMRootTab.search.rawValue) { SearchView() }
            tabPage(MMRootTab.favorites.rawValue) {
                FavoritesView(externalSegment: $favoritesSegment)
            }
            tabPage(MMRootTab.profile.rawValue) {
                ProfileView(externalPath: $profilePath)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !legacyDock.isHidden {
                LegacyFloatingDockView(tabs: MMRootTab.allCases, selection: tabSelection)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .mmAnimation(MMDesign.Motion.snappy, value: legacyDock.isHidden)
    }

    @ViewBuilder
    private func tabPage<Content: View>(_ index: Int,
                                        @ViewBuilder content: () -> Content) -> some View {
        // 不做整页位移/缩放：那会连导航栏一起动，切换时肉眼抖动。
        // TabView 自身切换 + 底栏玻璃块滑动即是全部过渡。
        content()
            .tag(index)
            .toolbar(.hidden, for: .tabBar)
    }
}

/// 独立悬浮底栏（iOS 16–25）：将 120Hz 拖拽状态隔离在底栏自身，避免拖动玻璃块时重绘整棵 RootView。
private struct LegacyFloatingDockView: View {
    let tabs: [MMRootTab]
    @Binding var selection: Int
    @State private var dockDragOffset: CGFloat = 0
    @State private var dockDragging = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let itemWidth = geo.size.width / CGFloat(tabs.count)
            let barHeight: CGFloat = 58
            let capsuleHeight: CGFloat = 82
            let capsuleWidth = min(itemWidth * 1.42, 106)
            let centerX = min(max((CGFloat(selection) + 0.5) * itemWidth + dockDragOffset,
                                  itemWidth / 2),
                              geo.size.width - itemWidth / 2)
            let highlighted = dockDragging
                ? min(max(Int((centerX / itemWidth).rounded(.down)), 0), tabs.count - 1)
                : selection
            ZStack {
                Capsule()
                    .fill(Color.clear)
                    .frame(height: barHeight)
                    .mmGlass(radius: barHeight / 2)
                HStack(spacing: 0) {
                    ForEach(Array(tabs.enumerated()), id: \.offset) { index, tab in
                        Button {
                            withAnimation(reduceMotion ? MMDesign.Motion.fade
                                          : .spring(response: 0.45, dampingFraction: 0.74)) {
                                selection = index
                            }
                        } label: {
                            Image(systemName: tab.icon)
                                .font(MMDesign.Typography.scaled(size: 22, relativeTo: .title2))
                                .foregroundColor(MMDesign.textPrimary)
                                .opacity(highlighted == index ? 0 : 1)
                                .frame(width: itemWidth, height: barHeight)
                                .contentShape(Rectangle())
                                .mmDecorative()
                        }
                        .buttonStyle(MMPressStyle(scale: 0.94))
                        .accessibilityLabel(tab.title)
                        .accessibilityValue(selection == index ? "已选中" : "未选中")
                        .accessibilityHint(selection == index ? "" : "轻点两下切换到\(tab.title)")
                        .accessibilityAddTraits(selection == index ? [.isSelected] : [])
                    }
                }
                ZStack {
                    Capsule()
                        .fill(Color.clear)
                        .frame(width: capsuleWidth, height: capsuleHeight)
                        .mmGlass(radius: capsuleHeight / 2)
                        .overlay(
                            Capsule()
                                .stroke(LinearGradient(
                                    colors: [.white.opacity(0.95), .white.opacity(0.25),
                                             .black.opacity(0.10), .white.opacity(0.55)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing),
                                        lineWidth: 1)
                                .frame(width: capsuleWidth, height: capsuleHeight)
                        )
                        .shadow(color: .black.opacity(0.16), radius: 12, x: 0, y: 5)
                    Image(systemName: tabs[highlighted].selectedIcon)
                        .font(MMDesign.Typography.scaled(size: 31, weight: .semibold, relativeTo: .largeTitle))
                        .foregroundColor(MMDesign.textPrimary)
                }
                .scaleEffect(dockDragging && !reduceMotion ? 1.04 : 1.0)
                .position(x: centerX, y: barHeight / 2)
                .allowsHitTesting(false)
                .mmDecorative()
            }
            .frame(height: barHeight)
            .simultaneousGesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        var t = Transaction()
                        t.disablesAnimations = true
                        withTransaction(t) {
                            dockDragging = true
                            dockDragOffset = value.translation.width
                        }
                    }
                    .onEnded { value in
                        let predicted = value.predictedEndTranslation.width
                        let delta = Int((predicted / itemWidth).rounded())
                        let target = min(max(selection + delta, 0), tabs.count - 1)
                        withAnimation(reduceMotion ? MMDesign.Motion.fade
                                      : .spring(response: 0.45, dampingFraction: 0.72)) {
                            selection = target
                            dockDragOffset = 0
                            dockDragging = false
                        }
                    }
            )
        }
        .frame(maxWidth: MMDesign.Layout.dockMaxWidth)
        .frame(height: 58)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.bottom, 16)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("主导航")
        .accessibilityValue(tabs[selection].title)
        .accessibilityAdjustableAction { direction in
            let next: Int
            switch direction {
            case .increment:
                next = min(selection + 1, tabs.count - 1)
            case .decrement:
                next = max(selection - 1, 0)
            @unknown default:
                return
            }
            withAnimation(reduceMotion ? MMDesign.Motion.fade : MMDesign.Motion.snappy) {
                selection = next
            }
        }
    }
}
