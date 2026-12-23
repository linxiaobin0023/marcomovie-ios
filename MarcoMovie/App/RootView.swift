import SwiftUI
import UIKit

/// 根视图：五 Tab + 自绘悬浮毛玻璃 dock（还原安卓版 MobileRootShell 的
/// dockSurface/dockStroke 观感），隐藏系统 TabBar。
/// 各 Tab 内部自带 NavigationStack，互不干扰导航状态。
struct RootView: View {
    /// 仅订阅根壳低频状态，不再直接订阅整个 AppStore（播放进度/下载/收藏变动零触发 RootView.body 重算）。
    @ObservedObject private var shell = AppStore.shared.shell
    @State private var selection: Int = {
        // 截图验证：-MMTab <0-4> 直达指定 Tab，正常启动无影响。
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-MMTab"), i + 1 < args.count,
           let n = Int(args[i + 1]), (0...4).contains(n) { return n }
        return 0
    }()
    @State private var onboardingDismissed = false
    /// 供首页「历史观看 · 全部」直达收藏 Tab 的历史分段。
    @State private var favoritesSegment = 0
    /// iOS 16–25 悬浮 dock 显隐状态（二级 Push 页自动隐藏）。
    @StateObject private var legacyDock = LegacyDockState()
    /// 系统无障碍开关变化时递增，驱动直接读 UIAccessibility 的材质刷新。
    @State private var accessibilityRevision = 0

    private static let hasTabArg: Bool = ProcessInfo.processInfo.arguments.contains("-MMTab")

    /// 首次启动且无源时展示引导；已有源的老用户不打扰。
    private var showOnboarding: Bool {
        if Self.hasTabArg { return false }
        return ScreenshotMode.requested == nil && !onboardingDismissed && shell.needsOnboarding
    }

    fileprivate struct TabSpec {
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
            selection = 2
        }
    }

    /// iOS 26+ 官方 Liquid Glass TabBar：系统悬浮玻璃胶囊、选中透镜
    /// 折射、手指滑动时胶囊放大扭曲（色散）均为系统渲染，自绘无法
    /// 复刻。只需标准 TabView + Tab API（iOS 18+），用 Xcode 26+ SDK
    /// 编译即自动采用新设计；tabBarMinimizeBehavior(.never) 保持
    /// Muse 式常驻不收缩。图标-only 标签对齐 Muse。
    @available(iOS 26.0, *)
    private var officialTabView: some View {
        TabView(selection: $selection) {
            Tab(value: 0) { HomeView() } label: {
                Image(systemName: "house.fill")
                    .accessibilityLabel("首页")
                    .accessibilityValue(selection == 0 ? "已选中" : "")
            }
            Tab(value: 1) { SearchView() } label: {
                Image(systemName: "magnifyingglass")
                    .accessibilityLabel("搜索")
                    .accessibilityValue(selection == 1 ? "已选中" : "")
            }
            Tab(value: 2) { FavoritesView(externalSegment: $favoritesSegment) } label: {
                Image(systemName: "heart.fill")
                    .accessibilityLabel("收藏")
                    .accessibilityValue(selection == 2 ? "已选中" : "")
            }
            Tab(value: 3) { DownloadsView() } label: {
                Image(systemName: "arrow.down")
                    .accessibilityLabel("下载")
                    .accessibilityValue(selection == 3 ? "已选中" : "")
            }
            Tab(value: 4) { ProfileView() } label: {
                Image(systemName: "person.fill")
                    .accessibilityLabel("我的")
                    .accessibilityValue(selection == 4 ? "已选中" : "")
            }
        }
        .tint(MMDesign.textPrimary)
        .tabBarMinimizeBehavior(.never)
    }

    /// iOS 16–25 回退：系统 TabView 隐藏 TabBar + 自绘玻璃 dock。
    private var legacyTabView: some View {
        TabView(selection: $selection) {
            tabPage(0) { HomeView() }
            tabPage(1) { SearchView() }
            tabPage(2) { FavoritesView(externalSegment: $favoritesSegment) }
            tabPage(3) { DownloadsView() }
            tabPage(4) { ProfileView() }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !legacyDock.isHidden {
                LegacyFloatingDockView(tabs: tabs, selection: $selection)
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
    let tabs: [RootView.TabSpec]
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
