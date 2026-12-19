import SwiftUI

/// 根视图：五 Tab + 自绘悬浮毛玻璃 dock（还原安卓版 MobileRootShell 的
/// dockSurface/dockStroke 观感），隐藏系统 TabBar。
/// 各 Tab 内部自带 NavigationStack，互不干扰导航状态。
struct RootView: View {
    @EnvironmentObject private var store: AppStore
    @State private var selection: Int = {
        // 截图验证：-MMTab <0-4> 直达指定 Tab，正常启动无影响。
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-MMTab"), i + 1 < args.count,
           let n = Int(args[i + 1]), (0...4).contains(n) { return n }
        return 0
    }()
    /// 已激活过的 Tab 集合：冷启动仅构建当前选中 Tab（默认首页），避免 TabView 首帧同步实例化
    /// DownloadsView（拉起后台 URLSession / TorrentManager）与其余 3 个非首屏 Tab。
    @State private var activatedTabs: Set<Int> = {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-MMTab"), i + 1 < args.count,
           let n = Int(args[i + 1]), (0...4).contains(n) { return [n] }
        return [0]
    }()
    @State private var onboardingDismissed = false
    /// 底栏拖动中的玻璃块位移（pt），松手吸附到最近 Tab。
    @State private var dockDragOffset: CGFloat = 0
    @State private var dockDragging = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 首次启动且无源时展示引导；已有源的老用户不打扰。
    private var showOnboarding: Bool {
        // 截图验证直达 Tab 时不弹引导。
        if ProcessInfo.processInfo.arguments.contains("-MMTab") { return false }
        return ScreenshotMode.requested == nil && !onboardingDismissed && !store.settings.hasCompletedOnboarding && store.sources.isEmpty
    }

    private struct TabSpec {
        let title: String
        let icon: String
        let selectedIcon: String
    }

    private let tabs: [TabSpec] = [
        TabSpec(title: "首页", icon: "house", selectedIcon: "house.fill"),
        TabSpec(title: "搜索", icon: "magnifyingglass", selectedIcon: "magnifyingglass"),
        TabSpec(title: "收藏", icon: "heart", selectedIcon: "heart.fill"),
        TabSpec(title: "下载", icon: "arrow.down", selectedIcon: "arrow.down"),
        TabSpec(title: "我的", icon: "person", selectedIcon: "person.fill"),
    ]

    var body: some View {
        Group {
            if let mode = ScreenshotMode.requested {
                // 截图验证直达根视图（cover 呈现会下沉/与引导 cover 竞争）。
                ScreenshotModeView(mode: mode).environmentObject(store)
            } else if showOnboarding {
                // 首次启动直接渲染引导页，不再在底层同步构建 TabView + HomeView 双套视图树。
                OnboardingView { onboardingDismissed = true }
                    .environmentObject(store)
            } else if #available(iOS 26.0, *) {
                officialTabView
            } else {
                legacyTabView
            }
        }
        .background(MMDesign.bgCanvas.ignoresSafeArea())
    }

    /// iOS 26+ 官方 Liquid Glass TabBar：系统悬浮玻璃胶囊、选中透镜
    /// 折射、手指滑动时胶囊放大扭曲（色散）均为系统渲染，自绘无法
    /// 复刻。只需标准 TabView + Tab API（iOS 18+），用 Xcode 26+ SDK
    /// 编译即自动采用新设计；tabBarMinimizeBehavior(.never) 保持
    /// Muse 式常驻不收缩。图标-only 标签对齐 Muse。
    @available(iOS 26.0, *)
    private var officialTabView: some View {
        TabView(selection: $selection) {
            Tab(value: 0) {
                if activatedTabs.contains(0) { HomeView() } else { Color.clear }
            } label: {
                Image(systemName: "house.fill").accessibilityLabel("首页")
            }
            Tab(value: 1) {
                if activatedTabs.contains(1) { SearchView() } else { Color.clear }
            } label: {
                Image(systemName: "magnifyingglass").accessibilityLabel("搜索")
            }
            Tab(value: 2) {
                if activatedTabs.contains(2) { FavoritesView() } else { Color.clear }
            } label: {
                Image(systemName: "heart.fill").accessibilityLabel("收藏")
            }
            Tab(value: 3) {
                if activatedTabs.contains(3) { DownloadsView() } else { Color.clear }
            } label: {
                Image(systemName: "arrow.down").accessibilityLabel("下载")
            }
            Tab(value: 4) {
                if activatedTabs.contains(4) { ProfileView() } else { Color.clear }
            } label: {
                Image(systemName: "person.fill").accessibilityLabel("我的")
            }
        }
        .tint(MMDesign.textPrimary)
        .tabBarMinimizeBehavior(.never)
        .onChange(of: selection) { newTab in
            activatedTabs.insert(newTab)
        }
    }

    /// iOS 16–25 回退：系统 TabView 隐藏 TabBar + 自绘玻璃 dock。
    private var legacyTabView: some View {
        TabView(selection: $selection) {
            tabPage(0) { if activatedTabs.contains(0) { HomeView() } else { Color.clear } }
            tabPage(1) { if activatedTabs.contains(1) { SearchView() } else { Color.clear } }
            tabPage(2) { if activatedTabs.contains(2) { FavoritesView() } else { Color.clear } }
            tabPage(3) { if activatedTabs.contains(3) { DownloadsView() } else { Color.clear } }
            tabPage(4) { if activatedTabs.contains(4) { ProfileView() } else { Color.clear } }
        }
        .onChange(of: selection) { newTab in
            activatedTabs.insert(newTab)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            dock
        }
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

    /// Muse 形态底栏：选中态是大玻璃胶囊，高度超过底栏本身、
    /// 上下溢出，全圆角+折射边缘高光，图标在胶囊内放大；
    /// 拖动时整块胶囊（含图标）跟随手指，松手弹性吸附。
    /// 未选中图标普通大小、无文字（对齐 Muse）。
    private var dock: some View {
        GeometryReader { geo in
            let itemWidth = geo.size.width / CGFloat(tabs.count)
            let barHeight: CGFloat = 58
            let capsuleHeight: CGFloat = 82
            let capsuleWidth = min(itemWidth * 1.42, 106)
            // 胶囊中心：平时停在选中项中心，拖动跟随手指（钳制首尾中心，
            // 两端允许胶囊溢出底栏左右边缘，与 Muse 一致）。
            let centerX = min(max((CGFloat(selection) + 0.5) * itemWidth + dockDragOffset,
                                  itemWidth / 2),
                              geo.size.width - itemWidth / 2)
            // 拖动中高亮离胶囊中心最近的 Tab。
            let highlighted = dockDragging
                ? min(max(Int((centerX / itemWidth).rounded(.down)), 0), tabs.count - 1)
                : selection
            ZStack {
                // 底栏本体
                Capsule()
                    .fill(Color.clear)
                    .frame(height: barHeight)
                    .mmGlass(radius: barHeight / 2)
                // 未选中图标（普通大小）；高亮项隐藏，由胶囊内大图标替代。
                HStack(spacing: 0) {
                    ForEach(Array(tabs.enumerated()), id: \.offset) { index, tab in
                        Button {
                            withAnimation(reduceMotion ? MMDesign.Motion.fade
                                          : .spring(response: 0.45, dampingFraction: 0.74)) {
                                selection = index
                            }
                        } label: {
                            Image(systemName: tab.icon)
                                .font(.system(size: 22, weight: .regular))
                                .foregroundColor(MMDesign.textPrimary)
                                .opacity(highlighted == index ? 0 : 1)
                                .frame(width: itemWidth, height: barHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(MMPressStyle(scale: 0.94))
                        .accessibilityLabel(tab.title)
                    }
                }
                // 大玻璃胶囊：高过底栏、上下溢出，整块跟随 centerX。
                ZStack {
                    Capsule()
                        .fill(Color.clear)
                        .frame(width: capsuleWidth, height: capsuleHeight)
                        .mmGlass(radius: capsuleHeight / 2)
                        .overlay(
                            // 折射边缘高光：左上强光、右下弱光的渐变描边。
                            Capsule()
                                .stroke(LinearGradient(
                                    colors: [.white.opacity(0.95), .white.opacity(0.25),
                                             .black.opacity(0.10), .white.opacity(0.55)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing),
                                        lineWidth: 1)
                                .frame(width: capsuleWidth, height: capsuleHeight)
                        )
                        .overlay(
                            Capsule()
                                .stroke(.white.opacity(0.35), lineWidth: 2)
                                .blur(radius: 2)
                                .frame(width: capsuleWidth - 3, height: capsuleHeight - 3)
                        )
                        .shadow(color: .black.opacity(0.18), radius: 14, x: 0, y: 6)
                    Image(systemName: tabs[highlighted].selectedIcon)
                        .font(.system(size: 31, weight: .semibold))
                        .foregroundColor(MMDesign.textPrimary)
                }
                .scaleEffect(dockDragging ? 1.04 : 1.0)
                .position(x: centerX, y: barHeight / 2)
                .allowsHitTesting(false)
            }
            .frame(height: barHeight)
            // simultaneousGesture：普通 gesture 会被内部 Button 抢走，
            // 手指按在图标上滑动时胶囊不动。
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
                        // 按位移吸附到最近 Tab（带速度预测，轻甩也能跨格）。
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
        .frame(height: 58)
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.bottom, 16)
    }
}
