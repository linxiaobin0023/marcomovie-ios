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
    @State private var onboardingDismissed = false
    /// 底栏拖动中的玻璃块位移（pt），松手吸附到最近 Tab。
    @State private var dockDragOffset: CGFloat = 0
    @State private var dockDragging = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 首次启动且无源时展示引导；已有源的老用户不打扰。
    private var showOnboarding: Bool {
        // 截图验证直达 Tab 时不弹引导。
        if ProcessInfo.processInfo.arguments.contains("-MMTab") { return false }
        return !onboardingDismissed && !store.settings.hasCompletedOnboarding && store.sources.isEmpty
    }

    private struct Tab {
        let title: String
        let icon: String
        let selectedIcon: String
    }

    private let tabs: [Tab] = [
        Tab(title: "首页", icon: "house", selectedIcon: "house.fill"),
        Tab(title: "搜索", icon: "magnifyingglass", selectedIcon: "magnifyingglass"),
        Tab(title: "收藏", icon: "heart", selectedIcon: "heart.fill"),
        Tab(title: "下载", icon: "arrow.down", selectedIcon: "arrow.down"),
        Tab(title: "我的", icon: "person", selectedIcon: "person.fill"),
    ]

    var body: some View {
        // 系统 TabView 管理五 Tab 导航栏（ZStack 叠 5 个 NavigationStack
        // 会让导航栏/状态栏互相覆盖）；内容淡入位移由 tabPage 修饰，
        // 底栏玻璃块滑动与内容过渡同步 spring。
        TabView(selection: $selection) {
            tabPage(0) { HomeView() }
            tabPage(1) { SearchView() }
            tabPage(2) { FavoritesView() }
            tabPage(3) { DownloadsView() }
            tabPage(4) { ProfileView() }
        }
        .animation(reduceMotion ? MMDesign.Motion.fade : MMDesign.Motion.spring,
                   value: selection)
        .background(MMDesign.bgCanvas.ignoresSafeArea())
        .onAppear { MMDesign.configureNavigationBar() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            dock
        }
        .fullScreenCover(isPresented: .constant(ScreenshotMode.requested != nil)) {
            if let mode = ScreenshotMode.requested {
                ScreenshotModeView(mode: mode).environmentObject(store)
            }
        }
        .fullScreenCover(isPresented: Binding(
            get: { showOnboarding },
            set: { if !$0 { onboardingDismissed = true } })) {
            OnboardingView { onboardingDismissed = true }
                .environmentObject(store)
        }
    }

    @ViewBuilder
    private func tabPage<Content: View>(_ index: Int,
                                        @ViewBuilder content: () -> Content) -> some View {
        content()
            .opacity(selection == index ? 1 : 0)
            .offset(x: reduceMotion || selection == index ? 0 : CGFloat(index - selection) * 28)
            .scaleEffect(reduceMotion || selection == index ? 1 : 0.985)
            .tag(index)
            .toolbar(.hidden, for: .tabBar)
    }

    /// D4 悬浮胶囊底栏：Liquid Glass 指示块可拖动滑动（跟随手指、
    /// 松手弹性吸附最近 Tab），点击切换同样滑动过渡。左右边距 20。
    private var dock: some View {
        GeometryReader { geo in
            let itemWidth = geo.size.width / CGFloat(tabs.count)
            // 拖动中指示块跟随手指（钳制在栏内），平时停在选中项。
            let indicatorX = min(max(CGFloat(selection) * itemWidth + dockDragOffset, 0),
                                 geo.size.width - itemWidth)
            // 拖动中高亮离指示块最近的 Tab。
            let highlighted = dockDragging
                ? min(max(Int((indicatorX / itemWidth).rounded()), 0), tabs.count - 1)
                : selection
            ZStack(alignment: .leading) {
                // 玻璃指示块：内嵌实层 + 高光描边，位置由 indicatorX 驱动。
                RoundedRectangle(cornerRadius: 27)
                    .fill(LinearGradient(
                        colors: [MMDesign.bgCard.opacity(0.95), MMDesign.bgCard.opacity(0.65)],
                        startPoint: .top, endPoint: .bottom))
                    .overlay(
                        RoundedRectangle(cornerRadius: 27)
                            .stroke(MMDesign.hairline, lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.10), radius: 8, x: 0, y: 3)
                    .frame(width: itemWidth, height: 52)
                    .offset(x: indicatorX)
                    .scaleEffect(dockDragging ? 1.04 : 1.0)
                HStack(spacing: 0) {
                    ForEach(Array(tabs.enumerated()), id: \.offset) { index, tab in
                        Button {
                            withAnimation(reduceMotion ? MMDesign.Motion.fade : MMDesign.Motion.spring) {
                                selection = index
                            }
                        } label: {
                            VStack(spacing: 3) {
                                Image(systemName: highlighted == index ? tab.selectedIcon : tab.icon)
                                    .font(.system(size: 20, weight: highlighted == index ? .semibold : .regular))
                                Text(tab.title)
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundColor(highlighted == index ? MMDesign.textPrimary : MMDesign.textTertiary)
                            .frame(width: itemWidth, height: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(MMPressStyle(scale: 0.94))
                        .accessibilityLabel(tab.title)
                    }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        dockDragging = true
                        dockDragOffset = value.translation.width
                    }
                    .onEnded { value in
                        // 按位移吸附到最近 Tab（带速度预测，轻甩也能跨格）。
                        let predicted = value.predictedEndTranslation.width
                        let delta = Int((predicted / itemWidth).rounded())
                        let target = min(max(selection + delta, 0), tabs.count - 1)
                        withAnimation(reduceMotion ? MMDesign.Motion.fade : .spring(response: 0.42, dampingFraction: 0.72)) {
                            selection = target
                            dockDragOffset = 0
                            dockDragging = false
                        }
                    }
            )
        }
        .padding(5)
        .frame(height: 62)
        .mmGlass(radius: MMDesign.Radius.dock)
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.bottom, 8)
    }
}
