import SwiftUI

/// 根视图：五 Tab + 自绘悬浮毛玻璃 dock（还原安卓版 MobileRootShell 的
/// dockSurface/dockStroke 观感），隐藏系统 TabBar。
/// 各 Tab 内部自带 NavigationStack，互不干扰导航状态。
struct RootView: View {
    @EnvironmentObject private var store: AppStore
    @State private var selection = 0
    @State private var onboardingDismissed = false

    /// 首次启动且无源时展示引导；已有源的老用户不打扰。
    private var showOnboarding: Bool {
        !onboardingDismissed && !store.settings.hasCompletedOnboarding && store.sources.isEmpty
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
        TabView(selection: $selection) {
            HomeView()
                .tag(0)
                .toolbar(.hidden, for: .tabBar)
            SearchView()
                .tag(1)
                .toolbar(.hidden, for: .tabBar)
            FavoritesView()
                .tag(2)
                .toolbar(.hidden, for: .tabBar)
            DownloadsView()
                .tag(3)
                .toolbar(.hidden, for: .tabBar)
            ProfileView()
                .tag(4)
                .toolbar(.hidden, for: .tabBar)
        }
        .background(MMDesign.bgCanvas.ignoresSafeArea())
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

    /// D4 悬浮胶囊底栏：Liquid Glass，选中态玻璃内嵌实层，左右边距 20。
    private var dock: some View {
        HStack(spacing: 0) {
            ForEach(Array(tabs.enumerated()), id: \.offset) { index, tab in
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        selection = index
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: selection == index ? tab.selectedIcon : tab.icon)
                            .font(.system(size: 20, weight: selection == index ? .semibold : .regular))
                        Text(tab.title)
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundColor(selection == index ? MMDesign.textPrimary : MMDesign.textTertiary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(
                        selection == index
                            ? AnyShapeStyle(LinearGradient(
                                colors: [MMDesign.bgCard.opacity(0.95), MMDesign.bgCard.opacity(0.65)],
                                startPoint: .top, endPoint: .bottom))
                            : AnyShapeStyle(Color.clear)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 27))
                    .overlay(
                        RoundedRectangle(cornerRadius: 27)
                            .stroke(selection == index ? MMDesign.hairline : Color.clear,
                                    lineWidth: 0.5)
                    )
                }
                .buttonStyle(MMPressStyle(scale: 0.94))
                .accessibilityLabel(tab.title)
            }
        }
        .padding(5)
        .frame(height: 62)
        .mmGlass(radius: MMDesign.Radius.dock)
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.bottom, 8)
    }
}
